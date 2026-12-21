import Darwin
import Foundation

/// Stage the movie or GIF alongside the chosen file. An interrupted export must
/// never truncate the previous copy, or replace a newly created sibling file.
struct RecordingExportDestination {
    enum Failure: LocalizedError {
        case sourceSelected, destinationChanged, notRegularFile

        var errorDescription: String? {
            switch self {
            case .sourceSelected: "Choose a different name to keep the original recording."
            case .destinationChanged: "The destination changed during export. Choose the file again."
            case .notRegularFile: "Choose a regular file, outside any alias or symbolic link."
            }
        }
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    let temporaryURL: URL
    private let destination: URL
    private let original: Identity?

    init(_ url: URL, source: URL) throws {
        guard url.isFileURL, source.isFileURL, !url.hasDirectoryPath else {
            throw Failure.notRegularFile
        }
        let target = url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent)
        let sourceURL = source.resolvingSymlinksInPath()
        guard target.standardizedFileURL != sourceURL.standardizedFileURL else {
            throw Failure.sourceSelected
        }
        let prior = try Self.identity(of: target)
        if let prior, let input = try Self.identity(of: sourceURL),
           input.device == prior.device && input.inode == prior.inode {
            throw Failure.sourceSelected
        }
        destination = target
        original = prior
        temporaryURL = target.deletingLastPathComponent()
            .appendingPathComponent(".hovershot-\(UUID().uuidString)")
            .appendingPathExtension(target.pathExtension)
    }

    private static func identity(of url: URL) throws -> Identity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw Failure.notRegularFile }
        return Identity(info)
    }

    func commit() throws {
        try Task.checkCancellation()
        guard try Self.identity(of: destination) == original else { throw Failure.destinationChanged }
        guard let staged = try Self.identity(of: temporaryURL), staged.size > 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let flags = original == nil ? UInt32(RENAME_EXCL) : 0
        guard renamex_np(temporaryURL.path, destination.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func discard() {
        // Never remove a directory recursively, even if the temp path changed.
        _ = unlink(temporaryURL.path)
    }
}
