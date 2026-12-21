import Foundation

enum ShotRetentionPeriod: Int, CaseIterable {
    case thirty = 30
    case sixty = 60
    case ninety = 90
}

struct ShotLibraryStorageInfo {
    let shotCount: Int
    let imageBytes: Int64
    let candidates: [Shot]
    let eligibleBytes: Int64
}

struct ShotLibraryStorage {
    static let packagePrefix = "HoverShot Cleanup "

    enum RecoveryError: LocalizedError {
        case invalidPackage
        case filenameConflict
        case interrupted(URL)

        var errorDescription: String? {
            switch self {
            case .invalidPackage:
                "Choose a complete HoverShot Cleanup folder with its manifest and images."
            case .filenameConflict:
                "An image with the same file name is already in the library. No existing image was replaced."
            case let .interrupted(directory):
                "Cleanup was interrupted. Keep the recovery folder at \(directory.path) until its shots are restored."
            }
        }
    }

    private struct Manifest: Codable {
        let version: Int
        let shots: [Shot]
    }

    let fileManager: FileManager
    let library: URL
    let assets: URL
    let encoder: JSONEncoder
    let decoder: JSONDecoder

    private var pendingDirectory: URL {
        library.appendingPathComponent(".cleanup-pending", isDirectory: true)
    }

    func pendingPackages() throws -> [URL] {
        guard fileManager.fileExists(atPath: pendingDirectory.path) else { return [] }
        guard isDirectory(pendingDirectory) else { throw RecoveryError.invalidPackage }
        return try fileManager.contentsOfDirectory(at: pendingDirectory, includingPropertiesForKeys: nil)
            .filter { package in
                guard package.lastPathComponent.hasPrefix(Self.packagePrefix) else { return false }
                if fileManager.fileExists(atPath: manifestFile(in: package).path) { return true }
                let packageAssets = images(in: package)
                guard fileManager.fileExists(atPath: packageAssets.path) else { return false }
                return try !fileManager.contentsOfDirectory(atPath: packageAssets.path).isEmpty
            }
    }

    func summary(
        for shots: [Shot],
        retention: ShotRetentionPeriod,
        excluding protectedIDs: Set<UUID>,
        now: Date
    ) throws -> ShotLibraryStorageInfo {
        let cutoff = now.addingTimeInterval(-Double(retention.rawValue) * 86_400)
        let directoryContents = try fileManager.contentsOfDirectory(
            at: assets,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )
        var sizes: [String: Int64] = [:]
        for url in directoryContents {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize else { continue }
            sizes[url.lastPathComponent] = Int64(size)
        }
        let references = Dictionary(grouping: shots, by: { $0.assetFileName.lowercased() })
        let candidates = shots.filter { shot in
            shot.createdAt <= cutoff &&
            !shot.floatingState.isVisible &&
            !shot.isFavorite &&
            !shot.isProtectedFromCleanup &&
            shot.annotations.isEmpty &&
            shot.tags.isEmpty &&
            (shot.notes?.isEmpty ?? true) &&
            !protectedIDs.contains(shot.id) &&
            hasCanonicalAsset(shot) &&
            references[shot.assetFileName.lowercased()]?.count == 1 &&
            sizes[shot.assetFileName] != nil
        }
        return ShotLibraryStorageInfo(
            shotCount: shots.count,
            imageBytes: sizes.values.reduce(0, +),
            candidates: candidates,
            eligibleBytes: candidates.reduce(0) { $0 + (sizes[$1.assetFileName] ?? 0) }
        )
    }

    func sendToTrash(
        _ candidates: [Shot],
        load: () throws -> [Shot],
        write: ([Shot]) throws -> Void,
        trash: (URL) throws -> Void
    ) throws -> Int {
        if let pending = try pendingPackages().first {
            throw RecoveryError.interrupted(pending)
        }
        guard !candidates.isEmpty else { return 0 }
        let now = Date.now.formatted(.iso8601.year().month().day())
        let package = pendingDirectory.appendingPathComponent(
            Self.packagePrefix + now + " " + UUID().uuidString,
            isDirectory: true
        )
        let originals = try load()
        let candidateIDs = Set(candidates.map(\.id))
        let packageAssets = images(in: package)
        try fileManager.createDirectory(at: packageAssets, withIntermediateDirectories: true)
        do {
            try encoder.encode(Manifest(version: 1, shots: candidates))
                .write(to: manifestFile(in: package), options: .atomic)
        } catch {
            // The package contains no original image at this point.
            try? fileManager.removeItem(at: package)
            throw error
        }

        do {
            for shot in candidates {
                let source = assets.appendingPathComponent(shot.assetFileName)
                guard isRegularFile(source) else { throw RecoveryError.invalidPackage }
                try fileManager.moveItem(at: source, to: packageAssets.appendingPathComponent(shot.assetFileName))
            }
            try write(originals.filter { !candidateIDs.contains($0.id) })
            try trash(package)
            return candidates.count
        } catch {
            let cleanupError = error
            do {
                _ = try recoverPendingPackage(package, load: load, write: write)
            } catch {
                throw RecoveryError.interrupted(package)
            }
            throw cleanupError
        }
    }

    func recoverPendingPackages(load: () throws -> [Shot], write: ([Shot]) throws -> Void) throws -> Int {
        var recovered = 0
        for package in try pendingPackages() {
            do {
                recovered += try recoverPendingPackage(package, load: load, write: write)
            } catch {
                throw RecoveryError.interrupted(package)
            }
        }
        return recovered
    }

    func restore(_ package: URL, current: [Shot], write: ([Shot]) throws -> Void) throws -> Int {
        let manifest = try readManifest(in: package)
        let existing = Set(current.map(\.id))
        let missing = manifest.shots.filter { !existing.contains($0.id) }.map { shot in
            var restored = shot
            restored.isProtectedFromCleanup = true
            return restored
        }
        guard !missing.isEmpty else { return 0 }
        var copied: [URL] = []
        do {
            for shot in missing {
                let source = images(in: package).appendingPathComponent(shot.assetFileName)
                let destination = assets.appendingPathComponent(shot.assetFileName)
                guard isRegularFile(source) else { throw RecoveryError.invalidPackage }
                if fileManager.fileExists(atPath: destination.path) {
                    // An interrupted restore may have copied this image without indexing it.
                    guard isRegularFile(destination),
                          fileManager.contentsEqual(atPath: source.path, andPath: destination.path) else {
                        throw RecoveryError.filenameConflict
                    }
                } else {
                    let temporary = assets.appendingPathComponent(".restore-\(UUID().uuidString).png")
                    defer { try? fileManager.removeItem(at: temporary) }
                    try fileManager.copyItem(at: source, to: temporary)
                    // The canonical asset appears only after a complete copy.
                    try fileManager.moveItem(at: temporary, to: destination)
                    copied.append(destination)
                }
            }
            try write(current + missing)
        } catch {
            for file in copied {
                try? fileManager.removeItem(at: file)
            }
            throw error
        }
        return missing.count
    }

    private func recoverPendingPackage(
        _ package: URL,
        load: () throws -> [Shot],
        write: ([Shot]) throws -> Void
    ) throws -> Int {
        let manifest = try readManifest(in: package)
        // Recover originals before updating the index. If recovery is interrupted, the
        // manifest can be read again and a previous move is recognized in Assets.
        for shot in manifest.shots {
            let staged = images(in: package).appendingPathComponent(shot.assetFileName)
            let destination = assets.appendingPathComponent(shot.assetFileName)
            if isRegularFile(staged) {
                guard !fileManager.fileExists(atPath: destination.path) else {
                    throw RecoveryError.filenameConflict
                }
                try fileManager.moveItem(at: staged, to: destination)
            } else if !isRegularFile(destination) {
                throw RecoveryError.invalidPackage
            }
        }
        let current = try load()
        let existing = Set(current.map(\.id))
        let missing = manifest.shots.filter { !existing.contains($0.id) }
        if !missing.isEmpty {
            try write(current + missing)
        }
        // All images were moved back into Assets before removing the recovery journal.
        try? fileManager.removeItem(at: package)
        return manifest.shots.count
    }

    private func readManifest(in package: URL) throws -> Manifest {
        guard isDirectory(package), isDirectory(images(in: package)),
              isRegularFile(manifestFile(in: package)) else { throw RecoveryError.invalidPackage }
        let manifest = try decoder.decode(Manifest.self, from: Data(contentsOf: manifestFile(in: package)))
        guard manifest.version == 1,
              Set(manifest.shots.map(\.id)).count == manifest.shots.count,
              manifest.shots.allSatisfy(hasCanonicalAsset) else { throw RecoveryError.invalidPackage }
        return manifest
    }

    private func hasCanonicalAsset(_ shot: Shot) -> Bool {
        shot.assetFileName == "\(shot.id.uuidString.lowercased()).png"
    }

    private func images(in package: URL) -> URL {
        package.appendingPathComponent("Assets", isDirectory: true)
    }

    private func manifestFile(in package: URL) -> URL {
        package.appendingPathComponent("shots.json")
    }

    private func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}
