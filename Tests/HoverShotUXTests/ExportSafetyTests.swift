import AVFoundation
import AppKit
import XCTest
import Export
import Library
@testable import Capture

final class ExportSafetyTests: XCTestCase {
    @MainActor
    func testCommittedMasksReplaceStoredPixelsAndClearSearchableText() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ShotStore(baseDirectoryURL: directory, notificationCenter: NotificationCenter())
        let image = NSImage(size: NSSize(width: 32, height: 16))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()
        let shot = try store.createShot(image: image, title: "Fixture", recognizedText: "synthetic OCR marker")
        let asset = store.assetURL(for: shot)
        let original = try Data(contentsOf: asset)
        let mask = ShotAnnotation(style: .redaction, rect: ShotRect(x: 0, y: 0, width: 16, height: 16))

        try store.updateAnnotations(for: shot.id, to: [mask])
        XCTAssertNil(try store.loadShot(withID: shot.id).recognizedText)
        XCTAssertEqual(try Data(contentsOf: asset), original)
        try store.commitRedactions(for: shot.id)
        try store.updateAnnotations(for: shot.id, to: [])
        try store.updateRecognizedText(for: shot.id, to: "late OCR result")

        let stored = try store.loadShot(withID: shot.id)
        XCTAssertTrue(stored.hasCommittedRedactions)
        XCTAssertTrue(stored.discardsRecognizedText)
        XCTAssertNil(stored.recognizedText)
        XCTAssertTrue(stored.annotations.isEmpty)
        XCTAssertNotEqual(try Data(contentsOf: asset), original)
        let rawImage = try XCTUnwrap(NSImage(contentsOf: asset))
        let bitmap = try XCTUnwrap(rawImage.representations.first as? NSBitmapImageRep)
        XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 1, y: 1)?.redComponent), 0.01)
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide - 1, y: 1)?.redComponent), 0.98)

        let metadataURL = directory.appendingPathComponent("shots.json")
        XCTAssertFalse(try String(contentsOf: metadataURL, encoding: .utf8).contains("OCR"))
        let recoveryCopy = directory.appendingPathComponent("old.png")
        try original.write(to: recoveryCopy)
        try FileManager.default.removeItem(at: asset)
        XCTAssertThrowsError(try ShotAssetRecovery.restore(from: recoveryCopy, for: shot.id, in: store)) {
            XCTAssertEqual($0 as? ShotAssetRecovery.Failure, .committedRedactions)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: asset.path))
    }

    @MainActor
    func testReadMigratesOCRKeptByAnOlderBuildUnderAMask() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ShotStore(baseDirectoryURL: directory, notificationCenter: NotificationCenter())
        let old = Shot(
            title: "Legacy", assetFileName: "legacy.png", recognizedText: "synthetic OCR marker",
            annotations: [ShotAnnotation(style: .redaction, rect: ShotRect(x: 0, y: 0, width: 2, height: 2))]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let metadataURL = directory.appendingPathComponent("shots.json")
        try encoder.encode([old]).write(to: metadataURL)

        let loaded = try store.loadShot(withID: old.id)
        XCTAssertTrue(loaded.discardsRecognizedText)
        XCTAssertNil(loaded.recognizedText)
        XCTAssertFalse(try String(contentsOf: metadataURL, encoding: .utf8).contains("synthetic OCR marker"))

        try store.updateAnnotations(for: old.id, to: [])
        try store.updateRecognizedText(for: old.id, to: "late result")
        XCTAssertNil(try store.loadShot(withID: old.id).recognizedText)
    }

    @MainActor
    func testDragPNGRedactionCoversEdgesAndHasNoSourceContrast() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ShotStore(baseDirectoryURL: folder, notificationCenter: NotificationCenter())
        let image = NSImage(size: NSSize(width: 160, height: 100))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 160, height: 100).fill()
        NSColor.black.setFill()
        NSRect(x: 0, y: 0, width: 80, height: 100).fill()
        image.unlockFocus()
        let id = UUID()
        let file = try store.persist(image: image, for: id)
        let mask = ShotAnnotation(style: .redaction, rect: ShotRect(x: 0, y: 0, width: 160, height: 100))
        let shot = Shot(id: id, title: "Private", assetFileName: file, annotations: [mask])
        let original = try Data(contentsOf: store.assetURL(for: shot))
        let url = try ExportService(shotStore: store).dragFileURL(for: shot)
        defer { try? FileManager.default.removeItem(at: url) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
        for y in [0, height / 2, height - 1] {
            for x in [0, width / 4, 3 * width / 4, width - 1] {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                XCTAssertEqual(color.alphaComponent, 1)
                XCTAssertLessThanOrEqual(max(color.redComponent, color.greenComponent, color.blueComponent), 0.01)
            }
        }
        XCTAssertEqual(try Data(contentsOf: store.assetURL(for: shot)), original)
    }

    @MainActor
    func testMaskUsesTopLeftCoordinatesAndSourcePixelsAtBothScales() throws {
        for scale in [1, 2] {
            let size = NSSize(width: 64, height: 48)
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 64 * scale, height: 48 * scale, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 64 * scale, height: 48 * scale))
            let original = NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: size)
            let mask = ShotAnnotation(style: .redaction, rect: ShotRect(x: 0.15, y: 0.15, width: 15.85, height: 11.85))
            let shot = Shot(title: "top", assetFileName: "test.png", annotations: [mask])
            let rendered = ShotRenderer.renderedImage(for: shot, using: original)
            let bitmap = try XCTUnwrap(rendered.representations.first as? NSBitmapImageRep)
            XCTAssertEqual(bitmap.pixelsWide, 64 * scale)
            XCTAssertEqual(bitmap.pixelsHigh, 48 * scale)
            for (x, y) in [(0, 0), (16 * scale - 1, 12 * scale - 1)] {
                XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.redComponent), 0.01)
            }
            XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: 0, y: 47 * scale)?.redComponent), 0.98)
        }
    }

    func testChangesAndAliasesCannotClobberSourceOrAnotherExport() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let source = dir.appendingPathComponent("original.mov")
        let sibling = dir.appendingPathComponent("copy.mov")
        let original = Data("keep".utf8)
        try original.write(to: source)
        XCTAssertThrowsError(try RecordingExportDestination(source, source: source))
        try fm.linkItem(at: source, to: sibling)
        XCTAssertThrowsError(try RecordingExportDestination(sibling, source: source))
        try fm.removeItem(at: sibling)
        try fm.createSymbolicLink(at: sibling, withDestinationURL: source)
        XCTAssertThrowsError(try RecordingExportDestination(sibling, source: source))
        try fm.removeItem(at: sibling)
        for _ in 0..<2 {
            let export = try RecordingExportDestination(sibling, source: source)
            try Data("partial".utf8).write(to: export.temporaryURL)
            try original.write(to: sibling, options: .atomic)
            XCTAssertThrowsError(try export.commit())
            export.discard()
            XCTAssertFalse(fm.fileExists(atPath: export.temporaryURL.path))
            XCTAssertEqual(try Data(contentsOf: sibling), original)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
        let success = try RecordingExportDestination(sibling, source: source)
        try Data("done".utf8).write(to: success.temporaryURL)
        try success.commit()
        XCTAssertEqual(try Data(contentsOf: sibling), Data("done".utf8))
    }

    @MainActor
    func testCancelledAndFailedExportsKeepPreviousFileBytes() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let source = dir.appendingPathComponent("invalid.mov")
        let target = dir.appendingPathComponent("existing.mp4")
        let gif = dir.appendingPathComponent("existing.gif")
        let marker = Data("previous export".utf8)
        try Data("invalid video".utf8).write(to: source)
        try marker.write(to: target)
        try marker.write(to: gif)

        let pending = try RecordingExportDestination(target, source: source)
        try Data("encoded".utf8).write(to: pending.temporaryURL)
        let cancelled = Task { @MainActor in
            defer { pending.discard() }
            try pending.commit()
        }
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("Cancelled export replaced an existing video")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: target), marker)

        do {
            _ = try await RecordingTrimExportService().exportTrim(
                from: source, to: target, startTime: 0, endTime: 1
            )
            XCTFail("An unreadable recording cannot be trimmed")
        } catch { XCTAssertFalse(error is CancellationError) }
        do {
            try await RecordingGIFExportService().exportGIF(from: source, to: gif)
            XCTFail("An unreadable recording cannot produce a GIF")
        } catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertEqual(try Data(contentsOf: target), marker)
        XCTAssertEqual(try Data(contentsOf: gif), marker)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).sorted(), ["existing.gif", "existing.mp4", "invalid.mov"])
    }

    @MainActor
    func testTrimRespectsChosenFormatAndKeepsSibling() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.mov")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<8 {
            for _ in 0..<100 where !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(10))
            }
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32ARGB, nil, &buffer), kCVReturnSuccess)
            XCTAssertTrue(try adaptor.append(XCTUnwrap(buffer), withPresentationTime: CMTime(value: Int64(frame), timescale: 10)))
        }
        writer.endSession(atSourceTime: CMTime(value: 84, timescale: 100))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        let service = RecordingTrimExportService()
        for ext in ["mov", "mp4"] {
            let target = dir.appendingPathComponent("keep.\(ext)")
            let other = dir.appendingPathComponent(ext == "mov" ? "keep.mp4" : "keep.mov")
            let marker = Data("preserve me".utf8)
            try marker.write(to: other)
            let url = try await service.exportTrim(from: source, to: target, startTime: 0.1, endTime: 0.6)
            XCTAssertEqual(url, target)
            XCTAssertEqual(try Data(contentsOf: other), marker)
            let duration = try await AVURLAsset(url: target).load(.duration)
            XCTAssertEqual(duration.seconds, 0.5, accuracy: 0.05)
            let brand = try Data(contentsOf: target)[8..<12]
            XCTAssertEqual(brand == Data("qt  ".utf8), ext == "mov")
        }
    }
}
