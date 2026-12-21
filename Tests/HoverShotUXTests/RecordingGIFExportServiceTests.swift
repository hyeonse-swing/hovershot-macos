import AVFoundation
import CoreVideo
import ImageIO
import XCTest
@testable import Capture

final class RecordingGIFExportServiceTests: XCTestCase {
    func testShortRecordingKeepsItsPlaybackDuration() {
        let delays = RecordingGIFExportService.recommendedFrameDelays(for: 0.4)

        XCTAssertEqual(delays.count, 5)
        XCTAssertEqual(delays.reduce(0, +), 0.4, accuracy: 0.001)

        let singleFrame = RecordingGIFExportService.recommendedFrameDelays(for: 0.04)
        XCTAssertEqual(singleFrame.count, 1)
        XCTAssertEqual(singleFrame[0], 0.04, accuracy: 0.001)
    }

    func testLongerRecordingsKeepExistingFrameCount() {
        XCTAssertEqual(RecordingGIFExportService.recommendedFrameDelays(for: 1).count, 12)
        XCTAssertEqual(RecordingGIFExportService.recommendedFrameDelays(for: 4).count, 32)
        XCTAssertEqual(RecordingGIFExportService.recommendedFrameDelays(for: 10).count, 60)
        XCTAssertEqual(RecordingGIFExportService.recommendedFrameDelays(for: 20).count, 90)
    }

    func testFixedRateRespectsFrameLimitAndPreservesDuration() {
        let delays = RecordingGIFExportService.recommendedFrameDelays(for: 30, frameRate: .fps12)
        XCTAssertEqual(delays.count, 90)
        XCTAssertEqual(delays.reduce(0, +), 30, accuracy: 0.001)
        XCTAssertTrue(delays.allSatisfy { $0 >= 0.08 })
    }

    @MainActor
    func testShortSyntheticRecordingExportsAtOriginalDuration() async throws {
        try await assertSyntheticGIFDuration(sourceDuration: 0.4, sourceFrameCount: 4, expectedGIFFrames: 5)
    }

    @MainActor
    func testUnevenSyntheticRecordingExportsAtOriginalDuration() async throws {
        try await assertSyntheticGIFDuration(sourceDuration: 0.84, sourceFrameCount: 8, expectedGIFFrames: 10)
    }

    @MainActor
    func testSelectedResolutionAndFrameRateReachTheExportedGIF() async throws {
        try await assertSyntheticGIFDuration(
            sourceDuration: 2,
            sourceFrameCount: 20,
            expectedGIFFrames: 8,
            sourceSize: CGSize(width: 640, height: 320),
            settings: RecordingGIFSettings(resolution: .px320, frameRate: .fps4),
            expectedGIFSize: CGSize(width: 320, height: 160),
            estimatesFileSize: true
        )
    }

    @MainActor
    private func assertSyntheticGIFDuration(
        sourceDuration: Double,
        sourceFrameCount: Int,
        expectedGIFFrames: Int,
        sourceSize: CGSize = CGSize(width: 64, height: 64),
        settings: RecordingGIFSettings = RecordingGIFSettings(),
        expectedGIFSize: CGSize = CGSize(width: 64, height: 64),
        estimatesFileSize: Bool = false
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("short.mov")
        let destination = directory.appendingPathComponent("short.gif")
        let width = Int(sourceSize.width)
        let height = Int(sourceSize.height)
        let writer = try AVAssetWriter(outputURL: source, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        for index in 0..<sourceFrameCount {
            for _ in 0..<100 where !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            var buffer: CVPixelBuffer?
            let attributes = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ] as CFDictionary
            XCTAssertEqual(
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32ARGB, attributes, &buffer),
                kCVReturnSuccess
            )
            let frame = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(frame, [])
            if let bytes = CVPixelBufferGetBaseAddress(frame) {
                memset(bytes, Int32(index * 13 % 256), CVPixelBufferGetBytesPerRow(frame) * height)
            }
            CVPixelBufferUnlockBaseAddress(frame, [])
            let time = CMTime(value: CMTimeValue(index), timescale: 10)
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: time))
        }
        writer.endSession(atSourceTime: CMTime(seconds: sourceDuration, preferredTimescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)

        if estimatesFileSize {
            let info = try await RecordingGIFSource.load(AVURLAsset(url: source))
            let bytes = try await RecordingGIFExportService.estimateByteCount(
                from: source, source: info, settings: settings
            )
            XCTAssertGreaterThan(bytes, 0)
        }

        try await RecordingGIFExportService().exportGIF(from: source, to: destination, settings: settings)
        let gif = try XCTUnwrap(CGImageSourceCreateWithURL(destination as CFURL, nil))
        let count = CGImageSourceGetCount(gif)
        XCTAssertEqual(count, expectedGIFFrames)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(gif, 0, nil))
        XCTAssertEqual(CGSize(width: image.width, height: image.height), expectedGIFSize)
        let duration = (0..<count).reduce(0.0) { total, index in
            let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [CFString: Any]
            let gifProperties = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = gifProperties?[kCGImagePropertyGIFDelayTime] as? Double ?? 0
            return total + delay
        }
        XCTAssertEqual(duration, sourceDuration, accuracy: 0.01)
    }
}
