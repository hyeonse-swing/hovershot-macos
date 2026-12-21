import AVFoundation
import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct RecordingGIFSettings: Equatable, Sendable {
    public enum Resolution: Int, CaseIterable, Sendable {
        case px320 = 320
        case px480 = 480
        case px640 = 640
        case px800 = 800
        case px960 = 960
    }

    public enum FrameRate: Int, CaseIterable, Sendable {
        case automatic = 0
        case fps4 = 4
        case fps6 = 6
        case fps8 = 8
        case fps10 = 10
        case fps12 = 12
    }

    public let resolution: Resolution
    public let frameRate: FrameRate

    public init(resolution: Resolution = .px640, frameRate: FrameRate = .automatic) {
        self.resolution = resolution
        self.frameRate = frameRate
    }
}

public enum RecordingGIFExportError: LocalizedError {
    case invalidDuration
    case recordingTooLong
    case noVideoTrack
    case failedToCreateDestination
    case failedToGenerateFrame
    case failedToFinalize

    public var errorDescription: String? {
        switch self {
        case .invalidDuration:
            return "The recording duration could not be read for GIF export."
        case .recordingTooLong:
            return "This recording exceeds the GIF duration limit. Trim a shorter clip and try again."
        case .noVideoTrack:
            return "The recording does not contain a readable video track."
        case .failedToCreateDestination:
            return "The GIF file could not be created."
        case .failedToGenerateFrame:
            return "A frame could not be generated while exporting the GIF."
        case .failedToFinalize:
            return "The GIF file could not be finalized."
        }
    }
}

struct RecordingGIFSource: Sendable {
    static let frameLimit = 90
    static let maximumDuration = Double(frameLimit) * Double(UInt16.max) / 100

    let duration: TimeInterval
    let size: CGSize

    func pixelSize(resolution: RecordingGIFSettings.Resolution) -> CGSize {
        let scale = min(1, CGFloat(resolution.rawValue) / max(size.width, size.height))
        return CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
    }

    static func load(_ asset: AVURLAsset) async throws -> Self {
        let duration = try await asset.load(.duration).seconds
        guard duration > 0, (duration * 100).isFinite else {
            throw RecordingGIFExportError.invalidDuration
        }
        guard duration <= maximumDuration else { throw RecordingGIFExportError.recordingTooLong }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecordingGIFExportError.noVideoTrack
        }
        let (naturalSize, transform) = try await track.load(.naturalSize, .preferredTransform)
        let size = CGRect(origin: .zero, size: naturalSize).applying(transform).standardized.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw RecordingGIFExportError.noVideoTrack
        }
        return Self(duration: duration, size: size)
    }
}

@MainActor
public final class RecordingGIFExportService {
    public init() {}

    public func exportInteractively(recording: RecordingItem, attachedTo window: NSWindow? = nil) async throws -> URL? {
        let source = try await RecordingGIFSource.load(AVURLAsset(url: recording.url))
        let options = RecordingGIFOptionsView(sourceURL: recording.url, source: source)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = defaultFileName(for: recording)
        panel.prompt = "Export"
        panel.accessoryView = options

        let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
            if let window, window.isVisible, window.attachedSheet == nil {
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        options.cancelEstimate()
        guard response == .OK, let destinationURL = panel.url else { return nil }

        try await exportGIF(from: recording.url, to: destinationURL, settings: options.settings)
        return destinationURL
    }

    public func exportGIF(
        from sourceURL: URL,
        to destinationURL: URL,
        settings: RecordingGIFSettings = RecordingGIFSettings()
    ) async throws {
        let output = try RecordingExportDestination(destinationURL, source: sourceURL)
        defer { output.discard() }
        let temporaryURL = output.temporaryURL

        let task = Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: sourceURL)
            let source = try await RecordingGIFSource.load(asset)
            let delays = Self.recommendedFrameDelays(for: source.duration, frameRate: settings.frameRate)
            guard let destination = CGImageDestinationCreateWithURL(
                temporaryURL as CFURL, UTType.gif.identifier as CFString, delays.count, nil
            ) else {
                throw RecordingGIFExportError.failedToCreateDestination
            }
            try await Self.writeFrames(
                Array(delays.indices), from: asset, source: source, settings: settings, delays: delays, to: destination
            )
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try output.commit()
    }

    nonisolated static func estimateByteCount(
        from sourceURL: URL,
        source: RecordingGIFSource,
        settings: RecordingGIFSettings
    ) async throws -> Int64 {
        let delays = recommendedFrameDelays(for: source.duration, frameRate: settings.frameRate)
        let samples = min(3, delays.count)
        let indices = (0..<samples).map { $0 * delays.count / samples }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.gif.identifier as CFString, samples, nil
        ) else {
            throw RecordingGIFExportError.failedToCreateDestination
        }

        try await writeFrames(
            indices, from: AVURLAsset(url: sourceURL), source: source, settings: settings, delays: delays, to: destination
        )
        return Int64(data.length) * Int64(delays.count) / Int64(samples)
    }

    private nonisolated static func writeFrames(
        _ indices: [Int],
        from asset: AVURLAsset,
        source: RecordingGIFSource,
        settings: RecordingGIFSettings,
        delays: [TimeInterval],
        to destination: CGImageDestination
    ) async throws {
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true
        imageGenerator.maximumSize = source.pixelSize(resolution: settings.resolution)
        imageGenerator.requestedTimeToleranceBefore = .zero
        imageGenerator.requestedTimeToleranceAfter = .zero

        let fileProperties = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ] as CFDictionary
        CGImageDestinationSetProperties(destination, fileProperties)

        let frameCount = Double(delays.count)
        let epsilon = min(source.duration / frameCount * 0.5, 0.03)
        for index in indices {
            try Task.checkCancellation()
            let seconds = min(Double(index) * source.duration / frameCount, max(source.duration - epsilon, 0))
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            let image: CGImage
            do {
                image = try await imageGenerator.image(at: time).image
            } catch {
                try Task.checkCancellation()
                throw RecordingGIFExportError.failedToGenerateFrame
            }

            let delay = delays[index]
            let frameProperties = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: delay,
                    kCGImagePropertyGIFUnclampedDelayTime: delay
                ]
            ] as CFDictionary
            CGImageDestinationAddImage(destination, image, frameProperties)
        }

        try Task.checkCancellation()
        guard CGImageDestinationFinalize(destination) else {
            throw RecordingGIFExportError.failedToFinalize
        }
    }

    private func defaultFileName(for recording: RecordingItem) -> String {
        let sanitized = recording.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = sanitized.isEmpty ? "Recording" : sanitized
        return "\(base).gif"
    }

    nonisolated static func recommendedFrameDelays(
        for durationSeconds: TimeInterval,
        frameRate: RecordingGIFSettings.FrameRate = .automatic
    ) -> [TimeInterval] {
        let centiseconds = (durationSeconds * 100).rounded()
        guard durationSeconds > 0, durationSeconds <= RecordingGIFSource.maximumDuration,
              centiseconds.isFinite else { return [] }

        let automaticFPS = durationSeconds <= 4 ? 8.0 : 6.0
        let fps = frameRate == .automatic ? automaticFPS : Double(frameRate.rawValue)
        let targetFrames = min((durationSeconds * fps).rounded(.up), Double(RecordingGIFSource.frameLimit))
        let shortClipFrames = frameRate == .automatic ? min((durationSeconds / 0.08).rounded(.down), 12) : 1
        let roundedDuration = max(1, centiseconds)
        let frameCount = Int(min(max(targetFrames, shortClipFrames), roundedDuration))
        return (0..<frameCount).map { index in
            let start = (Double(index) * roundedDuration / Double(frameCount)).rounded()
            let end = (Double(index + 1) * roundedDuration / Double(frameCount)).rounded()
            return (end - start) / 100
        }
    }
}
