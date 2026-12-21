import Analysis
import AppKit
import XCTest
@testable import Library

final class ShotLibraryToolsTests: XCTestCase {
    private func library() -> (ShotStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (ShotStore(baseDirectoryURL: directory, notificationCenter: NotificationCenter()), directory)
    }

    private func shot(in store: ShotStore, title: String, date: Date, visible: Bool = false) throws -> Shot {
        let id = UUID()
        let shot = Shot(
            id: id,
            title: title,
            createdAt: date,
            assetFileName: id.uuidString.lowercased() + ".png",
            recognizedText: "Fixture OCR",
            floatingState: FloatingShotState(isVisible: visible)
        )
        try Data(title.utf8).write(to: store.assetURL(for: shot))
        return shot
    }

    func testSummaryAndTrashProtectCurrentAndEditedShots() throws {
        let (store, directory) = library()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-90 * 86_400)
        let eligible = try shot(in: store, title: "Eligible", date: old)
        let approved = try shot(in: store, title: "Approved", date: old)
        let selected = try shot(in: store, title: "Selected", date: old)
        let visible = try shot(in: store, title: "Visible", date: old, visible: true)
        let recent = try shot(in: store, title: "Recent", date: now)
        var favorite = try shot(in: store, title: "Favorite", date: old)
        favorite.isFavorite = true
        var edited = try shot(in: store, title: "Edited", date: old)
        edited.annotations = [ShotAnnotation(style: .redaction, rect: ShotRect(x: 0, y: 0, width: 3, height: 3))]
        var noted = try shot(in: store, title: "Noted", date: old)
        noted.notes = "Keep this"
        var tagged = try shot(in: store, title: "Tagged", date: old)
        tagged.tags = ["bookmarked"]
        let symbolic = try shot(in: store, title: "linked", date: old)
        try FileManager.default.removeItem(at: store.assetURL(for: symbolic))
        try FileManager.default.createSymbolicLink(at: store.assetURL(for: symbolic), withDestinationURL: store.assetURL(for: visible))
        try store.save(shots: [eligible, approved, selected, visible, recent, favorite, edited, noted, tagged, symbolic])

        let summary = try store.storageInfo(retention: .sixty, excluding: [selected.id], now: now)
        XCTAssertEqual(Set(summary.candidates.map(\.id)), [eligible.id, approved.id])
        XCTAssertEqual(summary.eligibleBytes, Int64(eligible.title.utf8.count + approved.title.utf8.count))
        XCTAssertGreaterThan(summary.imageBytes, summary.eligibleBytes)

        let trash = directory.appendingPathComponent("Fixture Trash")
        let moved = try store.moveOldShotsToTrash(
            retention: .sixty,
            excluding: [selected.id],
            approvedIDs: [approved.id],
            now: now,
            trash: { try FileManager.default.moveItem(at: $0, to: trash) }
        )
        XCTAssertEqual(moved, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.assetURL(for: approved).path))
        XCTAssertEqual(try Data(contentsOf: trash.appendingPathComponent("Assets/\(approved.assetFileName)")), Data(approved.title.utf8))
        XCTAssertEqual(try store.loadShots().count, 9)

        XCTAssertEqual(try store.restoreCleanupFolder(trash), 1)
        let restored = try store.loadShot(withID: approved.id)
        XCTAssertEqual(restored.recognizedText, approved.recognizedText)
        XCTAssertTrue(restored.isProtectedFromCleanup)
        XCTAssertEqual(try Data(contentsOf: store.assetURL(for: approved)), Data(approved.title.utf8))
        let next = try store.storageInfo(retention: .sixty, excluding: [selected.id], now: now)
        XCTAssertEqual(next.candidates.map(\.id), [eligible.id])
        XCTAssertEqual(try store.restoreCleanupFolder(trash), 0)
    }

    func testUnavailableTrashRollsBackImageAndLibrary() throws {
        let (store, directory) = library()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = Date(timeIntervalSince1970: 100_000)
        let first = try shot(in: store, title: "Original A", date: old)
        let second = try shot(in: store, title: "Original B", date: old)
        try store.save(shots: [first, second])
        XCTAssertThrowsError(try store.moveOldShotsToTrash(retention: .sixty, excluding: [], trash: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        XCTAssertEqual(Set(try store.loadShots().map(\.id)), [first.id, second.id])
        XCTAssertEqual(try Data(contentsOf: store.assetURL(for: first)), Data(first.title.utf8))
        XCTAssertEqual(try Data(contentsOf: store.assetURL(for: second)), Data(second.title.utf8))
        XCTAssertEqual(try store.recoverInterruptedCleanups(), 0)
    }

    func testRestoreKeepsConflictingOriginalAndInterruptedMoveCanBeRecovered() throws {
        let files = FileManager.default
        let (store, directory) = library()
        defer { try? files.removeItem(at: directory) }
        let item = try shot(in: store, title: "Original", date: Date(timeIntervalSince1970: 100_000))
        try store.upsert(item)
        let trash = directory.appendingPathComponent("Fixture Trash")
        var pendingPackage: URL?
        _ = try store.moveOldShotsToTrash(retention: .sixty, excluding: [], trash: { url in
            pendingPackage = url
            try files.moveItem(at: url, to: trash)
        })
        let asset = store.assetURL(for: item)
        let replacement = Data("conflicting file".utf8)
        try replacement.write(to: asset)
        XCTAssertThrowsError(try store.restoreCleanupFolder(trash))
        XCTAssertEqual(try Data(contentsOf: asset), replacement)
        XCTAssertTrue(try store.loadShots().isEmpty)

        // The image from an interrupted restore is already in Assets.
        try Data(item.title.utf8).write(to: asset)
        XCTAssertEqual(try store.restoreCleanupFolder(trash), 1)
        XCTAssertTrue(try store.loadShot(withID: item.id).isProtectedFromCleanup)
        _ = try store.deleteShot(withID: item.id)

        // Simulate an interruption after the metadata commit and just before
        // the prepared package reached Trash.
        try files.moveItem(at: trash, to: XCTUnwrap(pendingPackage))
        try replacement.write(to: asset)
        XCTAssertThrowsError(try store.recoverInterruptedCleanups())
        XCTAssertTrue(try store.hasInterruptedCleanup())
        XCTAssertThrowsError(try store.moveOldShotsToTrash(retention: .sixty, excluding: [], trash: { _ in
            XCTFail("An interrupted cleanup should block new cleanup.")
        }))
        XCTAssertEqual(try Data(contentsOf: asset), replacement)
        try files.removeItem(at: asset)
        XCTAssertEqual(try store.recoverInterruptedCleanups(), 1)
        XCTAssertEqual(try Data(contentsOf: asset), Data(item.title.utf8))
        XCTAssertEqual(try store.loadShot(withID: item.id), item)
    }

    func testOnlyAnActualTitleChangeProtectsAShotFromCleanup() throws {
        let (store, directory) = library()
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = try shot(in: store, title: "Original", date: Date(timeIntervalSince1970: 100_000))
        try store.upsert(item)
        try store.updateMetadata(for: item.id, title: " Original ", notes: nil, tags: [], isFavorite: false)
        XCTAssertFalse(try store.loadShot(withID: item.id).isProtectedFromCleanup)
        XCTAssertEqual(try store.storageInfo(retention: .sixty, excluding: []).candidates.map(\.id), [item.id])

        try store.updateMetadata(for: item.id, title: "  Kept Reference ", notes: nil, tags: [], isFavorite: false)
        let updated = try store.loadShot(withID: item.id)
        XCTAssertEqual(updated.title, "Kept Reference")
        XCTAssertTrue(updated.isProtectedFromCleanup)
        XCTAssertTrue(try store.storageInfo(retention: .sixty, excluding: []).candidates.isEmpty)
    }

    func testFloatingGeometryCanSaveWithoutRefreshingLibrary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let notifications = NotificationCenter()
        let store = ShotStore(baseDirectoryURL: directory, notificationCenter: notifications)
        let item = try shot(in: store, title: "Floating", date: .now, visible: true)
        try store.upsert(item)
        let count = NotificationCount()
        let token = notifications.addObserver(forName: .shotStoreDidChange, object: store, queue: nil) { _ in
            count.increment()
        }
        defer { notifications.removeObserver(token) }

        var moved = item.floatingState
        moved.frame = ShotRect(x: 3, y: 4, width: 200, height: 120)
        moved.opacity = 0.8
        try store.updateFloatingStates([item.id: moved])
        XCTAssertEqual(count.value, 0)
        XCTAssertEqual(try store.loadShot(withID: item.id).floatingState, moved)

        moved.isVisible = false
        try store.updateFloatingStates([item.id: moved])
        XCTAssertEqual(count.value, 1)
        try store.updateFloatingStates([item.id: moved, UUID(): moved])
        XCTAssertEqual(count.value, 1)
    }

    func testSensitiveTextMatchesOnlySupportedKinds() {
        let text = "Email reviewer@example.com | +1 (415) 555-2671 | 4111 1111 1111 1111 | https://example.com"
        let kinds = SensitiveTextRecognition.matches(in: text).map(\.kind)
        XCTAssertEqual(kinds, [.email, .phone, .paymentCard])
        XCTAssertFalse(SensitiveTextRecognition.matches(in: "4111 1111 1111 1112").contains { $0.kind == .paymentCard })
    }

    func testRedactionBoundsAreFlippedPaddedAndClipped() throws {
        let suggestion = SensitiveTextRegion(kind: .phone, bounds: CGRect(x: 0, y: 0.75, width: 0.25, height: 0.25))
        let annotation = try XCTUnwrap(suggestion.annotation(imageSize: CGSize(width: 400, height: 200)))
        XCTAssertEqual(annotation.style, .redaction)
        XCTAssertEqual(annotation.rect, ShotRect(x: 0, y: 0, width: 103, height: 53))
    }

    @MainActor
    func testVisionRecognizesEmailInTemporaryPNG() async throws {
        _ = NSApplication.shared
        let (store, directory) = library()
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = NSImage(size: NSSize(width: 880, height: 160))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        ("reviewer@example.com" as NSString).draw(
            at: NSPoint(x: 54, y: 60),
            withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 44, weight: .regular), .foregroundColor: NSColor.black]
        )
        image.unlockFocus()
        let shot = try store.createShot(image: image, title: "Synthetic OCR")
        let url = store.assetURL(for: shot)
        let original = try Data(contentsOf: url)
        let searchableText = try await TextRecognitionService().recognizeText(in: image)
        XCTAssertTrue(try XCTUnwrap(searchableText).lowercased().contains("example.com"))
        let suggestions = try await SensitiveTextRecognition.scan(url)
        let email = try XCTUnwrap(suggestions.first { $0.kind == .email })
        let redaction = try XCTUnwrap(email.annotation(imageSize: image.size))
        XCTAssertGreaterThan(redaction.rect.width, 100)
        XCTAssertGreaterThan(redaction.rect.height, 10)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(try store.loadShot(withID: shot.id).annotations.isEmpty)
    }

    func testPixelDifferenceShowsOnlyChangedPixels() throws {
        let reference = try pixelImage([0, 0])
        let updated = try pixelImage([0, 255])
        let comparison = try XCTUnwrap(ShotPixelComparison.difference(reference, updated))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(comparison, in: CGRect(x: 0, y: 0, width: 2, height: 1))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual(bytes[0], 0)
        XCTAssertEqual(bytes[4], 255)
        XCTAssertNil(ShotPixelComparison.difference(reference, try pixelImage([0])))
    }

    private func pixelImage(_ values: [UInt8]) throws -> CGImage {
        let data = Data(values.flatMap { [$0, $0, $0, 255] })
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        return try XCTUnwrap(CGImage(
            width: values.count, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: values.count * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    @MainActor
    func testBrowserEnablesComparisonOnlyWithTwoShotsAndCleanupStartsOff() throws {
        _ = NSApplication.shared
        let (store, directory) = library()
        let suite = "ShotLibraryToolsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try store.save(shots: (1...3).map { try shot(in: store, title: "Shot \($0)", date: .now) })
        let controller = ShotsBrowserWindowController(shotStore: store, defaults: defaults)
        controller.reloadShots(preservingSelection: false)
        let content = try XCTUnwrap(controller.window?.contentView)
        let views = descendants(of: content)
        let buttons = views.compactMap { $0 as? NSButton }
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        let scan = try XCTUnwrap(buttons.first { $0.title == "Find Sensitive Text…" })
        XCTAssertFalse(buttons.contains { $0.title == "Compare Shots…" })
        XCTAssertTrue(scan.isEnabled)
        XCTAssertTrue(buttons.contains { $0.title == "Storage…" && $0.isEnabled })
        let menu = try XCTUnwrap(buttons.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "More shot actions" })
        XCTAssertTrue(menu.itemArray.contains { $0.title == "Show Original" && $0.toolTip?.contains("original") == true })
        let window = try XCTUnwrap(controller.window)
        for width in [600.0, 920.0] {
            window.setContentSize(NSSize(width: width, height: 520))
            content.layoutSubtreeIfNeeded()
            NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
            content.layoutSubtreeIfNeeded()
            XCTAssertEqual(content.bounds.width, width, accuracy: 1)
            let primary = descendants(of: content).compactMap { $0 as? NSButton }.filter {
                ["Float Shot", "Annotate", "Copy", "Export", "Find Sensitive Text…"].contains($0.title) || $0 === menu
            }
            let frames = primary.map { $0.convert($0.bounds, to: content) }
            XCTAssertEqual(frames.count, 6)
            XCTAssertTrue(frames.allSatisfy { $0.minX >= 0 && $0.maxX <= content.bounds.maxX + 1 })
            if width == 920 {
                XCTAssertLessThanOrEqual(Set(frames.map { Int($0.midY.rounded()) }).count, 2)
            }
            let title = try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSTextField }.first {
                $0.accessibilityLabel() == "Shot title"
            })
            XCTAssertTrue(content.bounds.contains(title.convert(title.bounds, to: content)))
        }
        table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
        let compare = try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Compare Shots…"
        })
        XCTAssertTrue(compare.isEnabled)
        XCTAssertFalse(scan.isEnabled)
        table.selectRowIndexes(IndexSet(integersIn: 0..<3), byExtendingSelection: false)
        XCTAssertFalse(compare.isEnabled)
        XCTAssertFalse(ShotStorageWindowController.cleanupEnabled(defaults))
    }

    @MainActor
    func testWidePreviewDoesNotIncreaseMinimumBrowserWidth() throws {
        _ = NSApplication.shared
        let (store, directory) = library()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = NSImage(size: NSSize(width: 900, height: 460))
        fixture.lockFocus()
        NSColor.systemTeal.setFill()
        NSRect(origin: .zero, size: fixture.size).fill()
        fixture.unlockFocus()
        _ = try store.createShot(image: fixture, title: "Wide screenshot")
        let controller = ShotsBrowserWindowController(shotStore: store)
        controller.reloadShots(preservingSelection: false)
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        window.setContentSize(NSSize(width: 600, height: 520))
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(content.bounds.width, 600, accuracy: 1)
        let preview = try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSImageView }.first {
            $0.accessibilityLabel() == "Shot preview"
        })
        XCTAssertNotNil(preview.image)
        XCTAssertLessThan(preview.bounds.width, 500)
    }

    @MainActor
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants(of:))
    }
}

private final class NotificationCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
