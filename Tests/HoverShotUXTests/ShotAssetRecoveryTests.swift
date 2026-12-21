import AppKit
import XCTest
@testable import Library

final class ShotAssetRecoveryTests: XCTestCase {
    @MainActor
    func testRestoresExactPNGBytesAndProtectsTheShotFromCleanup() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        var expected = try fixture.store.loadShot(withID: fixture.shot.id)
        XCTAssertFalse(expected.isProtectedFromCleanup)
        expected.isProtectedFromCleanup = true
        let source = try fixture.writePNG(width: 20, height: 10)
        XCTAssertFalse(try ShotAssetRecovery.hasOriginal(for: fixture.shot, in: fixture.store))

        let restored = try ShotAssetRecovery.restore(
            from: source, for: fixture.shot.id, in: fixture.store,
            expectedPixelSize: CGSize(width: 20, height: 10)
        )

        XCTAssertEqual(restored, expected)
        XCTAssertTrue(try ShotAssetRecovery.hasOriginal(for: fixture.shot, in: fixture.store))
        XCTAssertEqual(try Data(contentsOf: fixture.original), try Data(contentsOf: source))
        XCTAssertEqual(try fixture.store.loadShot(withID: fixture.shot.id), expected)
        XCTAssertNotNil(fixture.store.loadRenderedImage(for: restored))
    }

    @MainActor
    func testExistingOriginalIsNeverReplaced() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let source = try fixture.writePNG()
        let existing = Data("already restored from an independent backup".utf8)
        try existing.write(to: fixture.original)

        try assertFailure(.originalAlreadyExists, recovering: source, fixture: fixture)
        XCTAssertEqual(try Data(contentsOf: fixture.original), existing)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: fixture.original.deletingLastPathComponent().path),
            [fixture.shot.assetFileName]
        )
    }

    @MainActor
    func testRemovedShotCannotBeRecreatedWithAStaleSelection() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let source = try fixture.writePNG()
        try fixture.store.deleteShot(withID: fixture.shot.id)

        try assertFailure(.shotRemoved, recovering: source, fixture: fixture)
        XCTAssertTrue(try fixture.store.loadShots().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.original.path))
    }

    @MainActor
    func testRejectsNoncanonicalLibraryFilename() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let source = try fixture.writePNG()
        var modified = fixture.shot
        modified.assetFileName = "../outside.png"
        try fixture.store.upsert(modified)

        try assertFailure(.invalidAssetName, recovering: source, fixture: fixture)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.library.appendingPathComponent("outside.png").path))
    }

    @MainActor
    func testRejectsWrongImageFormatAndTruncatedPNG() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let wrongType = fixture.root.appendingPathComponent("misleading.png")
        let jpeg = try Self.imageData(width: 20, height: 10, fileType: .jpeg)
        try jpeg.write(to: wrongType)
        try assertFailure(.unreadablePNG, recovering: wrongType, fixture: fixture)

        let truncatedPNG = fixture.root.appendingPathComponent("truncated.png")
        let png = try Self.imageData(width: 20, height: 10, fileType: .png)
        try Data(png.prefix(24)).write(to: truncatedPNG)
        try assertFailure(.unreadablePNG, recovering: truncatedPNG, fixture: fixture)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.original.path))
    }

    @MainActor
    func testRejectsMismatchedPixelSizeAndOutOfBoundsRedaction() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let source = try fixture.writePNG(width: 20, height: 10)

        try assertFailure(
            .pixelSizeMismatch, recovering: source, fixture: fixture,
            expectedPixelSize: CGSize(width: 21, height: 10)
        )
        var modified = fixture.shot
        modified.annotations = [
            ShotAnnotation(style: .redaction, rect: ShotRect(x: 18, y: 2, width: 4, height: 5))
        ]
        try fixture.store.upsert(modified)
        try assertFailure(.redactionOutsideImage, recovering: source, fixture: fixture)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:
            fixture.original.deletingLastPathComponent().path
        ).isEmpty)
    }

    @MainActor
    func testDoesNotFollowSourceOrDestinationSymlinks() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let source = try fixture.writePNG()
        let linkedSource = fixture.root.appendingPathComponent("linked.png")
        try FileManager.default.createSymbolicLink(at: linkedSource, withDestinationURL: source)

        try assertFailure(.unsafeLocation, recovering: linkedSource, fixture: fixture)
        let missingExternal = fixture.root.appendingPathComponent("should-stay-missing.png")
        try FileManager.default.createSymbolicLink(at: fixture.original, withDestinationURL: missingExternal)

        try assertFailure(.unsafeLocation, recovering: source, fixture: fixture)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingExternal.path))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: fixture.original.path),
            missingExternal.path
        )
    }

    @MainActor
    func testDoesNotWriteThroughARedirectedAssetsFolder() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let source = try fixture.writePNG()
        let outside = fixture.root.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let assets = fixture.original.deletingLastPathComponent()
        try FileManager.default.removeItem(at: assets)
        try FileManager.default.createSymbolicLink(at: assets, withDestinationURL: outside)

        XCTAssertThrowsError(try ShotAssetRecovery.restore(from: source, for: fixture.shot.id, in: fixture.store))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @MainActor
    func testPickerNamesTheOriginalAndCallsOutSavedRedactions() throws {
        _ = NSApplication.shared
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let panel = try ShotAssetRecovery.makeOpenPanel(for: fixture.shot)

        XCTAssertEqual(panel.title, "Locate Original PNG")
        XCTAssertEqual(panel.prompt, "Restore")
        XCTAssertEqual(panel.allowedContentTypes.map(\.identifier), ["public.png"])
        XCTAssertTrue(panel.message.contains(fixture.shot.assetFileName))
        XCTAssertTrue(panel.message.contains("redactions"))
        XCTAssertFalse(panel.resolvesAliases)
    }

    @MainActor
    private func assertFailure(
        _ expected: ShotAssetRecovery.Failure,
        recovering source: URL,
        fixture: Fixture,
        expectedPixelSize: CGSize? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertThrowsError(
            try ShotAssetRecovery.restore(
                from: source, for: fixture.shot.id, in: fixture.store,
                expectedPixelSize: expectedPixelSize
            ),
            file: file, line: line
        ) { error in
            XCTAssertEqual(error as? ShotAssetRecovery.Failure, expected, file: file, line: line)
        }
    }

    private struct Fixture {
        let root: URL
        let library: URL
        let store: ShotStore
        let shot: Shot

        var original: URL { store.assetURL(for: shot) }

        func writePNG(width: Int = 20, height: Int = 10) throws -> URL {
            let url = root.appendingPathComponent("backup.png")
            try ShotAssetRecoveryTests.imageData(width: width, height: height, fileType: .png).write(to: url)
            return url
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = root.appendingPathComponent("HoverShot", isDirectory: true)
        let store = ShotStore(baseDirectoryURL: library, notificationCenter: NotificationCenter())
        let id = UUID()
        let shot = Shot(
            id: id, title: "Original screenshot",
            assetFileName: "\(id.uuidString.lowercased()).png",
            annotations: [.init(style: .redaction, rect: .init(x: 1, y: 2, width: 4, height: 5))],
            floatingState: FloatingShotState(isVisible: false)
        )
        try store.upsert(shot)
        return Fixture(root: root, library: library, store: store, shot: shot)
    }

    private static func imageData(
        width: Int,
        height: Int,
        fileType: NSBitmapImageRep.FileType
    ) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        if let bytes = bitmap.bitmapData {
            memset(bytes, 127, bitmap.bytesPerRow * height)
        }
        return try XCTUnwrap(bitmap.representation(using: fileType, properties: [:]))
    }
}
