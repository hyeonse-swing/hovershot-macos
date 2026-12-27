import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

@MainActor
public enum ShotAssetRecovery {
    public enum Failure: LocalizedError, Equatable {
        case shotRemoved
        case invalidAssetName
        case unsafeLocation
        case originalAlreadyExists
        case unreadablePNG
        case pixelSizeMismatch
        case redactionOutsideImage
        case committedRedactions

        public var errorDescription: String? {
            switch self {
            case .shotRemoved:
                return "This shot was removed from the library."
            case .invalidAssetName:
                return "This entry has an invalid original filename and cannot be restored."
            case .unsafeLocation:
                return "Choose a regular PNG file. Symbolic links and redirected library folders cannot be used for recovery."
            case .originalAlreadyExists:
                return "An original file already exists for this shot. Use Show Original to find it."
            case .unreadablePNG:
                return "The selected file is not a readable PNG screenshot."
            case .pixelSizeMismatch:
                return "The PNG does not have the expected pixel dimensions. Choose the original image."
            case .redactionOutsideImage:
                return "A saved redaction does not fit inside this PNG. Choose the original image with the same crop and size."
            case .committedRedactions:
                return "This shot had permanent redactions. Import a separately verified redacted copy as a new shot."
            }
        }
    }

    public static func hasOriginal(for shot: Shot, in store: ShotStore) throws -> Bool {
        let filename = shot.assetFileName
        guard !filename.isEmpty, filename != ".", filename != "..",
              !filename.contains("/"), !filename.utf8.contains(0) else {
            throw Failure.invalidAssetName
        }
        let directory = try openAssetsDirectory(at: store.assetURL(for: shot).deletingLastPathComponent())
        defer { close(directory) }
        return try originalExists(filename, in: directory)
    }

    public static func makeOpenPanel(for shot: Shot) throws -> NSOpenPanel {
        let filename = try canonicalFilename(for: shot)
        let panel = NSOpenPanel()
        panel.title = "Locate Original PNG"
        panel.prompt = "Restore"
        panel.message = "Choose the original \(filename) for “\(shot.title)”. Saved redactions use the original crop and size. Review them before sharing."
        panel.allowedContentTypes = [.png]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        return panel
    }

    @discardableResult
    public static func restore(
        from source: URL,
        for shotID: UUID,
        in store: ShotStore,
        expectedPixelSize: CGSize? = nil
    ) throws -> Shot {
        let shot = try currentShot(withID: shotID, in: store)
        let filename = try canonicalFilename(for: shot)
        let directoryURL = store.assetURL(for: shot).deletingLastPathComponent()
        let directory = try openAssetsDirectory(at: directoryURL)
        defer { close(directory) }
        guard try !originalExists(filename, in: directory) else { throw Failure.originalAlreadyExists }

        let candidate = try loadPNG(from: source)
        if let expectedPixelSize, expectedPixelSize != candidate.pixelSize {
            throw Failure.pixelSizeMismatch
        }

        let stagedName = ".recovery-\(UUID().uuidString)"
        let descriptor = openat(
            directory, stagedName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)
        )
        guard descriptor >= 0 else { throw fileError() }
        defer { _ = unlinkat(directory, stagedName, 0) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: candidate.data)
        try file.synchronize()
        try file.close()

        // Recheck the target after staging. Existing files remain untouched,
        // including files created since the picker appeared.
        var currentShots = try store.loadShots()
        guard let index = currentShots.firstIndex(where: { $0.id == shotID }) else { throw Failure.shotRemoved }
        let latest = currentShots[index]
        _ = try canonicalFilename(for: latest)
        try checkRedactions(in: latest, fitWithin: candidate.logicalSize)
        let currentDirectory = try openAssetsDirectory(at: directoryURL)
        defer { close(currentDirectory) }
        guard try isSameDirectory(directory, currentDirectory) else { throw Failure.unsafeLocation }
        guard try !originalExists(filename, in: directory) else { throw Failure.originalAlreadyExists }

        if !latest.isProtectedFromCleanup {
            currentShots[index].isProtectedFromCleanup = true
            try store.save(shots: currentShots)
        }
        guard renameatx_np(directory, stagedName, directory, filename, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw Failure.originalAlreadyExists }
            throw fileError()
        }
        return currentShots[index]
    }

    private static func currentShot(withID id: UUID, in store: ShotStore) throws -> Shot {
        do {
            return try store.loadShot(withID: id)
        } catch ShotStore.StoreError.shotNotFound {
            throw Failure.shotRemoved
        }
    }

    private static func canonicalFilename(for shot: Shot) throws -> String {
        guard !shot.hasCommittedRedactions else { throw Failure.committedRedactions }
        let expected = "\(shot.id.uuidString.lowercased()).png"
        guard shot.assetFileName == expected else { throw Failure.invalidAssetName }
        return expected
    }

    private static func openAssetsDirectory(at directoryURL: URL) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(directoryURL.deletingLastPathComponent().path, flags)
        guard parent >= 0 else { throw openError() }
        defer { close(parent) }

        let directory = openat(parent, directoryURL.lastPathComponent, flags)
        guard directory >= 0 else { throw openError() }
        return directory
    }

    private static func isSameDirectory(_ first: Int32, _ second: Int32) throws -> Bool {
        var lhs = stat()
        var rhs = stat()
        guard fstat(first, &lhs) == 0, fstat(second, &rhs) == 0 else { throw fileError() }
        return lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static func originalExists(_ filename: String, in directory: Int32) throws -> Bool {
        var metadata = stat()
        guard fstatat(directory, filename, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw fileError()
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw Failure.unsafeLocation }
        return true
    }

    private static func loadPNG(from url: URL) throws -> (data: Data, pixelSize: CGSize, logicalSize: CGSize) {
        guard url.isFileURL else { throw Failure.unsafeLocation }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw openError() }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { throw fileError() }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw Failure.unsafeLocation }

        let signature = Data([137, 80, 78, 71, 13, 10, 26, 10])
        guard try file.read(upToCount: signature.count) == signature else { throw Failure.unreadablePNG }
        try file.seek(toOffset: 0)
        guard let data = try file.readToEnd(),
              let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(imageSource) as String? == UTType.png.identifier,
              CGImageSourceGetCount(imageSource) == 1,
              CGImageSourceGetStatus(imageSource) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil),
              CGImageSourceGetStatusAtIndex(imageSource, 0) == .statusComplete,
              let logicalSize = NSImage(data: data)?.size,
              logicalSize.width > 0, logicalSize.height > 0 else {
            throw Failure.unreadablePNG
        }

        return (data, CGSize(width: image.width, height: image.height), logicalSize)
    }

    private static func checkRedactions(in shot: Shot, fitWithin size: CGSize) throws {
        // Legacy entries have no image dimensions. A redaction outside the
        // replacement canvas still proves that the selected crop cannot match.
        let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5)
        for mask in shot.annotations where mask.style == .redaction {
            if !bounds.contains(mask.rect.cgRect.standardized) {
                throw Failure.redactionOutsideImage
            }
        }
    }

    private static func openError() -> Error {
        if errno == ELOOP || errno == ENOTDIR { return Failure.unsafeLocation }
        return fileError()
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
