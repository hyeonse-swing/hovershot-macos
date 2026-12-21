import AppKit
import Foundation
@preconcurrency import Vision

public final class TextRecognitionService {
    public init() {}

    @MainActor
    public func recognizeText(in image: NSImage) async throws -> String? {
        // Keep AppKit access on the main actor and send only the immutable snapshot to Vision.
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        return try await Task.detached(priority: .userInitiated) { () throws -> String? in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])

            let normalized = (request.results ?? [])
                .compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return normalized.isEmpty ? nil : normalized
        }.value
    }
}
