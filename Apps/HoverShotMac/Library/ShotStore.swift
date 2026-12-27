import AppKit
import Foundation

public extension Notification.Name {
    static let shotStoreDidChange = Notification.Name("HoverShot.shotStoreDidChange")
}

public final class ShotStore {
    public enum StoreError: LocalizedError {
        case missingImageData
        case shotNotFound(UUID)
        case invalidRedactionTarget

        public var errorDescription: String? {
            switch self {
            case .missingImageData: "The source image could not be read or encoded."
            case .shotNotFound: "The shot could not be found."
            case .invalidRedactionTarget: "The shot needs a valid mask and a regular library image file."
            }
        }
    }

    private let fileManager: FileManager
    private let baseDirectoryURL: URL
    private let metadataURL: URL
    private let assetsDirectoryURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let notificationCenter: NotificationCenter

    public init(
        fileManager: FileManager = .default,
        baseDirectoryURL: URL? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        self.fileManager = fileManager
        self.baseDirectoryURL = baseDirectoryURL ?? Self.defaultBaseDirectoryURL(fileManager: fileManager)
        self.metadataURL = self.baseDirectoryURL.appendingPathComponent("shots.json")
        self.assetsDirectoryURL = self.baseDirectoryURL.appendingPathComponent("Assets", isDirectory: true)
        self.notificationCenter = notificationCenter

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        try? prepareStorage()
    }

    public func loadShots() throws -> [Shot] {
        try prepareStorage()

        guard fileManager.fileExists(atPath: metadataURL.path) else {
            return []
        }

        let data = try Data(contentsOf: metadataURL)
        let stored = try decoder.decode([Shot].self, from: data)
        let shots = stored.map(Self.privacyProtected)
        if shots != stored {
            // Older builds kept OCR under redactions. Never display it again,
            // even if a read-only store prevents writing the migration.
            try? writeMetadata(shots: shots)
        }
        return shots.sorted { $0.createdAt < $1.createdAt }
    }

    public func loadShot(withID shotID: UUID) throws -> Shot {
        let shots = try loadShots()
        guard let shot = shots.first(where: { $0.id == shotID }) else {
            throw StoreError.shotNotFound(shotID)
        }

        return shot
    }

    public func upsert(_ shot: Shot) throws {
        var shots = try loadShots()

        if let index = shots.firstIndex(where: { $0.id == shot.id }) {
            shots[index] = shot
        } else {
            shots.append(shot)
        }

        try save(shots: shots)
    }

    public func save(shots: [Shot]) throws {
        try writeMetadata(shots: shots)
        postStoreDidChangeNotification()
    }

    private func writeMetadata(shots: [Shot]) throws {
        try prepareStorage()
        let protected = shots.map(Self.privacyProtected)
        let data = try encoder.encode(protected.sorted { $0.createdAt < $1.createdAt })
        try data.write(to: metadataURL, options: .atomic)
    }

    private static func privacyProtected(_ shot: Shot) -> Shot {
        var shot = shot
        if shot.discardsRecognizedText || shot.hasCommittedRedactions || shot.annotations.contains(where: { $0.style == .redaction }) {
            shot.discardsRecognizedText = true
            shot.recognizedText = nil
        }
        return shot
    }

    public func assetURL(for shot: Shot) -> URL {
        assetsDirectoryURL.appendingPathComponent(shot.assetFileName)
    }

    public func loadImage(for shot: Shot) -> NSImage? {
        let url = assetURL(for: shot)
        return NSImage(contentsOf: url)
    }

    public func loadRenderedImage(for shot: Shot) -> NSImage? {
        guard let image = loadImage(for: shot) else {
            return nil
        }

        return ShotRenderer.renderedImage(for: shot, using: image)
    }

    @discardableResult
    public func persist(image: NSImage, for shotID: UUID) throws -> String {
        try prepareStorage()

        guard let data = pngData(from: image) else {
            throw StoreError.missingImageData
        }

        let fileName = "\(shotID.uuidString.lowercased()).png"
        let destinationURL = assetsDirectoryURL.appendingPathComponent(fileName)
        try data.write(to: destinationURL, options: .atomic)
        return fileName
    }

    public func createDemoShot(index: Int) throws -> Shot {
        let title = "Demo Shot \(index)"
        let image = DemoShotFactory.makeImage(
            title: title,
            subtitle: "Phase 0 foundation for HoverShot on macOS"
        )
        return try createShot(image: image, title: title)
    }

    public func createShot(
        image: NSImage,
        title: String,
        recognizedText: String? = nil,
        floatingState: FloatingShotState = FloatingShotState()
    ) throws -> Shot {
        let shotID = UUID()
        let assetFileName = try persist(image: image, for: shotID)
        let shot = Shot(
            id: shotID,
            title: title,
            assetFileName: assetFileName,
            recognizedText: recognizedText,
            floatingState: floatingState
        )

        try upsert(shot)
        return shot
    }

    public func createTextShot(
        text: String,
        title: String,
        floatingState: FloatingShotState = FloatingShotState()
    ) throws -> Shot {
        let image = TextShotFactory.makeImage(text: text, title: title)
        return try createShot(
            image: image,
            title: title,
            recognizedText: text,
            floatingState: floatingState
        )
    }

    public func updateFloatingState(for shotID: UUID, to state: FloatingShotState) throws {
        var shots = try loadShots()
        guard let index = shots.firstIndex(where: { $0.id == shotID }) else {
            throw StoreError.shotNotFound(shotID)
        }

        shots[index].floatingState = state
        try save(shots: shots)
    }

    public func updateFloatingStates(_ states: [UUID: FloatingShotState]) throws {
        guard !states.isEmpty else { return }
        var shots = try loadShots()
        var changed = false
        var needsBrowserRefresh = false
        for index in shots.indices {
            let previous = shots[index].floatingState
            guard let next = states[shots[index].id], next != previous else { continue }
            shots[index].floatingState = next
            changed = true
            if previous.isVisible != next.isVisible ||
                previous.ignoresMouseEvents != next.ignoresMouseEvents ||
                previous.visibilityMode != next.visibilityMode {
                needsBrowserRefresh = true
            }
        }
        guard changed else { return }
        try writeMetadata(shots: shots)
        if needsBrowserRefresh {
            postStoreDidChangeNotification()
        }
    }

    public func updateRecognizedText(for shotID: UUID, to recognizedText: String?) throws {
        var shots = try loadShots()
        guard let index = shots.firstIndex(where: { $0.id == shotID }) else {
            throw StoreError.shotNotFound(shotID)
        }

        shots[index].recognizedText = recognizedText
        try save(shots: shots)
    }

    public func removeRecognizedText(for shotID: UUID) throws {
        var shot = try loadShot(withID: shotID)
        shot.discardsRecognizedText = true
        try upsert(shot)
    }

    public func commitRedactions(for shotID: UUID) throws {
        var shot = try loadShot(withID: shotID)
        let target = assetURL(for: shot)
        guard shot.assetFileName == "\(shot.id.uuidString.lowercased()).png" else {
            throw StoreError.invalidRedactionTarget
        }
        let values = try target.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values.isSymbolicLink == false, values.isRegularFile == true else {
            throw StoreError.invalidRedactionTarget
        }
        guard let original = loadImage(for: shot) else { throw StoreError.missingImageData }

        var masked = shot
        masked.annotations = shot.annotations.filter { $0.style == .redaction }
        let bounds = CGRect(origin: .zero, size: original.size)
        guard !masked.annotations.isEmpty, masked.annotations.allSatisfy({ annotation in
            let rect = annotation.rect
            return [rect.x, rect.y, rect.width, rect.height].allSatisfy(\.isFinite)
                && !rect.cgRect.intersection(bounds).isNull
                && !rect.cgRect.intersection(bounds).isEmpty
        }) else { throw StoreError.invalidRedactionTarget }
        let rendered = ShotRenderer.renderedImage(for: masked, using: original)
        guard let png = pngData(from: rendered) else { throw StoreError.missingImageData }

        // Suppress OCR before replacing the asset. A failed asset write leaves
        // the original, editable masks, and the option to try again.
        try removeRecognizedText(for: shotID)
        try png.write(to: target, options: .atomic)
        shot.discardsRecognizedText = true
        shot.hasCommittedRedactions = true
        try upsert(shot)
    }

    public func updateAnnotations(for shotID: UUID, to annotations: [ShotAnnotation]) throws {
        var shots = try loadShots()
        guard let index = shots.firstIndex(where: { $0.id == shotID }) else {
            throw StoreError.shotNotFound(shotID)
        }

        shots[index].annotations = annotations
        try save(shots: shots)
    }

    public func updateMetadata(
        for shotID: UUID,
        title: String,
        notes: String?,
        tags: [String],
        isFavorite: Bool
    ) throws {
        var shots = try loadShots()
        guard let index = shots.firstIndex(where: { $0.id == shotID }) else {
            throw StoreError.shotNotFound(shotID)
        }

        let currentTitle = shots[index].title
        let nextTitle = normalizedTitle(title, fallback: currentTitle)
        if nextTitle != currentTitle {
            shots[index].title = nextTitle
            shots[index].isProtectedFromCleanup = true
        }
        shots[index].notes = normalizedNotes(notes)
        shots[index].tags = normalizedTags(tags)
        shots[index].isFavorite = isFavorite
        try save(shots: shots)
    }

    @discardableResult
    public func deleteShot(withID shotID: UUID) throws -> Shot {
        var shots = try loadShots()
        guard let index = shots.firstIndex(where: { $0.id == shotID }) else {
            throw StoreError.shotNotFound(shotID)
        }

        let originalShots = shots
        let shot = shots.remove(at: index)
        let assetURL = assetURL(for: shot)

        // Commit metadata before destroying the image, so a failed write cannot lose it.
        try writeMetadata(shots: shots)
        do {
            if fileManager.fileExists(atPath: assetURL.path) {
                try fileManager.removeItem(at: assetURL)
            }
        } catch {
            try writeMetadata(shots: originalShots)
            throw error
        }

        postStoreDidChangeNotification()
        return shot
    }

    private var libraryStorage: ShotLibraryStorage {
        ShotLibraryStorage(
            fileManager: fileManager,
            library: baseDirectoryURL,
            assets: assetsDirectoryURL,
            encoder: encoder,
            decoder: decoder
        )
    }

    func storageInfo(
        retention: ShotRetentionPeriod,
        excluding protectedIDs: Set<UUID>,
        now: Date = .now
    ) throws -> ShotLibraryStorageInfo {
        try libraryStorage.summary(for: loadShots(), retention: retention, excluding: protectedIDs, now: now)
    }

    func moveOldShotsToTrash(
        retention: ShotRetentionPeriod,
        excluding protectedIDs: Set<UUID>,
        approvedIDs: Set<UUID>? = nil,
        now: Date = .now,
        trash: ((URL) throws -> Void)? = nil
    ) throws -> Int {
        let candidates = try storageInfo(retention: retention, excluding: protectedIDs, now: now).candidates
            .filter { approvedIDs?.contains($0.id) ?? true }
        let count = try libraryStorage.sendToTrash(candidates, load: loadShots, write: writeMetadata) { url in
            if let trash {
                try trash(url)
            } else {
                try fileManager.trashItem(at: url, resultingItemURL: nil)
            }
        }
        if count > 0 {
            postStoreDidChangeNotification()
        }
        return count
    }

    func restoreCleanupFolder(_ directory: URL) throws -> Int {
        let count = try libraryStorage.restore(directory, current: loadShots(), write: writeMetadata)
        if count > 0 {
            postStoreDidChangeNotification()
        }
        return count
    }

    func hasInterruptedCleanup() throws -> Bool {
        try !libraryStorage.pendingPackages().isEmpty
    }

    @discardableResult
    func recoverInterruptedCleanups() throws -> Int {
        let count = try libraryStorage.recoverPendingPackages(load: loadShots, write: writeMetadata)
        if count > 0 {
            postStoreDidChangeNotification()
        }
        return count
    }

    private func prepareStorage() throws {
        try fileManager.createDirectory(
            at: baseDirectoryURL,
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: assetsDirectoryURL,
            withIntermediateDirectories: true
        )
    }

    private func pngData(from image: NSImage) -> Data? {
        guard
            let tiffData = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiffData)
        else {
            return nil
        }

        return bitmap.representation(using: .png, properties: [:])
    }

    private static func defaultBaseDirectoryURL(fileManager: FileManager) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)

        return appSupport
            .appendingPathComponent("HoverShot", isDirectory: true)
    }

    private func postStoreDidChangeNotification() {
        notificationCenter.post(name: .shotStoreDidChange, object: self)
    }

    private func normalizedNotes(_ notes: String?) -> String? {
        guard let notes else {
            return nil
        }

        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func normalizedTitle(_ title: String, fallback: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    private func normalizedTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        var normalized: [String] = []

        for tag in tags {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.isEmpty == false else {
                continue
            }

            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else {
                continue
            }

            normalized.append(trimmed)
        }

        return normalized
    }
}
