import AppKit
import XCTest
@testable import FloatingShots
@testable import Library

final class FloatingWindowCoordinatorTests: XCTestCase {
    @MainActor
    func testOpeningAMissingImageKeepsTheShotHidden() throws {
        let (store, directory) = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let shot = Shot(
            title: "Missing image",
            assetFileName: "missing.png",
            floatingState: FloatingShotState(isVisible: false)
        )
        try store.upsert(shot)
        let coordinator = FloatingWindowCoordinator(shotStore: store)

        XCTAssertThrowsError(try coordinator.present(shot))
        XCTAssertFalse(try store.loadShot(withID: shot.id).floatingState.isVisible)
        XCTAssertTrue(coordinator.presentedShotIDs.isEmpty)
    }

    @MainActor
    func testRestoreReportsMissingImagesAndStillReopensAvailableShots() throws {
        _ = NSApplication.shared
        let (store, directory) = makeStore()
        let coordinator = FloatingWindowCoordinator(shotStore: store)
        defer {
            for id in coordinator.presentedShotIDs { coordinator.closeShot(withID: id) }
            try? FileManager.default.removeItem(at: directory)
        }
        let missing = Shot(title: "Missing image", assetFileName: "missing.png")
        try store.upsert(missing)
        let available = try store.createShot(image: image(), title: "Available image")

        XCTAssertThrowsError(try coordinator.restoreVisibleShots()) { error in
            XCTAssertTrue(error.localizedDescription.contains("could not be opened"))
        }
        XCTAssertEqual(coordinator.presentedShotIDs, [available.id])
        XCTAssertFalse(try store.loadShot(withID: missing.id).floatingState.isVisible)
    }

    @MainActor
    func testRestoringAnUnchangedWindowDoesNotRewriteTheLibrary() async throws {
        _ = NSApplication.shared
        let (store, directory) = makeStore()
        let coordinator = FloatingWindowCoordinator(shotStore: store)
        defer {
            for id in coordinator.presentedShotIDs { coordinator.closeShot(withID: id) }
            try? FileManager.default.removeItem(at: directory)
        }
        let visibleFrame = try XCTUnwrap(NSScreen.screens.first?.visibleFrame)
        let source = image()
        let frame = FloatingShotPlacement.defaultInitialFrame(for: source.size, visibleFrame: visibleFrame)
        let shot = try store.createShot(
            image: source,
            title: "Already visible",
            floatingState: FloatingShotState(frame: ShotRect(frame))
        )
        let metadataURL = directory.appendingPathComponent("shots.json")
        let timestamp = Date(timeIntervalSinceNow: -60)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: metadataURL.path)
        func modificationDate() throws -> Date {
            let attributes = try FileManager.default.attributesOfItem(atPath: metadataURL.path)
            return try XCTUnwrap(attributes[.modificationDate] as? Date)
        }
        let before = try modificationDate()

        try coordinator.restoreVisibleShots()
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertEqual(coordinator.presentedShotIDs, [shot.id])
        XCTAssertEqual(try modificationDate(), before)
    }

    @MainActor
    func testWindowMovesStayInMemoryUntilFlushAndCloseSavesTheLastState() throws {
        let application = NSApplication.shared
        let priorWindows = Set(application.windows.map(ObjectIdentifier.init))
        let (store, directory) = makeStore()
        let coordinator = FloatingWindowCoordinator(shotStore: store)
        defer {
            for id in coordinator.presentedShotIDs { coordinator.closeShot(withID: id) }
            try? FileManager.default.removeItem(at: directory)
        }
        let shot = try store.createShot(image: image(), title: "Floating test")
        try coordinator.present(shot)
        let window = try XCTUnwrap(application.windows.first {
            $0 is FloatingShotPanel && !priorWindows.contains(ObjectIdentifier($0))
        })
        let origin = window.frame.origin
        for offset in 1...20 {
            move(window, to: CGPoint(x: origin.x + Double(offset), y: origin.y))
        }
        XCTAssertNil(try store.loadShot(withID: shot.id).floatingState.frame)
        try coordinator.flushPendingChanges()
        XCTAssertEqual(try store.loadShot(withID: shot.id).floatingState.frame, ShotRect(window.frame))

        move(window, to: CGPoint(x: origin.x + 35, y: origin.y))
        let lastFrame = window.frame
        window.close()
        let closed = try store.loadShot(withID: shot.id).floatingState
        XCTAssertEqual(closed.frame, ShotRect(lastFrame))
        XCTAssertFalse(closed.isVisible)
        XCTAssertTrue(coordinator.presentedShotIDs.isEmpty)
    }

    @MainActor
    func testClosingADeletedShotDiscardsItsQueuedWindowState() throws {
        let application = NSApplication.shared
        let priorWindows = Set(application.windows.map(ObjectIdentifier.init))
        let (store, directory) = makeStore()
        let coordinator = FloatingWindowCoordinator(shotStore: store)
        defer {
            for id in coordinator.presentedShotIDs { coordinator.closeShot(withID: id) }
            try? FileManager.default.removeItem(at: directory)
        }
        let shot = try store.createShot(image: image(), title: "Delete while floating")
        try coordinator.present(shot)
        let window = try XCTUnwrap(application.windows.first {
            $0 is FloatingShotPanel && !priorWindows.contains(ObjectIdentifier($0))
        })
        move(window, to: CGPoint(x: window.frame.minX + 40, y: window.frame.minY))

        try store.deleteShot(withID: shot.id)
        coordinator.closeShot(withID: shot.id)
        try coordinator.flushPendingChanges()

        XCTAssertThrowsError(try coordinator.present(shot))
        XCTAssertTrue(coordinator.presentedShotIDs.isEmpty)
        XCTAssertTrue(try store.loadShots().isEmpty)
    }

    private func makeStore() -> (ShotStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (ShotStore(baseDirectoryURL: directory, notificationCenter: NotificationCenter()), directory)
    }

    @MainActor
    private func image() -> NSImage {
        let image = NSImage(size: NSSize(width: 320, height: 200))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()
        return image
    }

    @MainActor
    private func move(_ window: NSWindow, to origin: CGPoint) {
        window.setFrameOrigin(origin)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: window)
    }
}
