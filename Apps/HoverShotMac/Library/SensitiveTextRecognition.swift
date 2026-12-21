import Foundation
import ImageIO
@preconcurrency import Vision

struct SensitiveTextRegion: Sendable, Equatable {
    enum Kind: String, Sendable, CaseIterable {
        case email = "Email"
        case phone = "Phone"
        case paymentCard = "Possible payment card"
    }

    let kind: Kind
    let bounds: CGRect

    func annotation(imageSize: CGSize) -> ShotAnnotation? {
        let imageBounds = CGRect(origin: .zero, size: imageSize)
        // Vision reports normalized coordinates from the bottom-left. Shot annotations
        // start at the top-left and are stored in the original image's point space.
        let area = CGRect(
            x: bounds.minX * imageSize.width,
            y: (1 - bounds.maxY) * imageSize.height,
            width: bounds.width * imageSize.width,
            height: bounds.height * imageSize.height
        )
        // OCR boxes can be tight around the characters.
        let padded = area.insetBy(dx: -3, dy: -3).integral.intersection(imageBounds)
        guard !padded.isEmpty, !padded.isNull else { return nil }
        return ShotAnnotation(style: .redaction, rect: ShotRect(padded))
    }
}

struct SensitiveTextRecognition {
    struct Match: Equatable {
        let range: NSRange
        let kind: SensitiveTextRegion.Kind
    }

    enum ScanError: LocalizedError {
        case imageUnavailable

        var errorDescription: String? {
            "The stored image could not be read. Locate the original image or capture it again."
        }
    }

    static func scan(_ url: URL) async throws -> [SensitiveTextRegion] {
        try await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw ScanError.imageUnavailable
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return (request.results ?? []).flatMap { observation -> [SensitiveTextRegion] in
                guard let text = observation.topCandidates(1).first else { return [] }
                return matches(in: text.string).compactMap { match in
                    guard let range = Range(match.range, in: text.string) else { return nil }
                    let box = (try? text.boundingBox(for: range))?.boundingBox ?? observation.boundingBox
                    return SensitiveTextRegion(kind: match.kind, bounds: box)
                }
            }
        }.value
    }

    static func matches(in text: String) -> [Match] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let cards = paymentCards(in: text, range: range)
        let types: NSTextCheckingResult.CheckingType = [.link, .phoneNumber]
        let detector = try? NSDataDetector(types: types.rawValue)
        let personal = detector?.matches(in: text, range: range).compactMap { result -> Match? in
            if result.url?.scheme?.lowercased() == "mailto" {
                return Match(range: result.range, kind: .email)
            }
            if result.phoneNumber != nil,
               !cards.contains(where: { NSIntersectionRange($0.range, result.range).length > 0 }) {
                return Match(range: result.range, kind: .phone)
            }
            return nil
        } ?? []
        return (cards + personal).sorted { $0.range.location < $1.range.location }
    }

    private static func paymentCards(in text: String, range: NSRange) -> [Match] {
        let pattern = #"(?<![0-9])(?:[0-9][ \u00A0\-]?){12,18}[0-9](?![0-9])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: range).compactMap { result in
            guard let match = Range(result.range, in: text) else { return nil }
            let digits = text[match].compactMap(\.wholeNumberValue)
            // A checksum match indicates a possible card number. Treat it as a suggestion.
            guard Set(digits).count > 1 else { return nil }
            let checksum = digits.reversed().enumerated().reduce(0) { total, item in
                let value = item.offset.isMultiple(of: 2) ? item.element : item.element * 2
                return total + (value > 9 ? value - 9 : value)
            }
            guard checksum.isMultiple(of: 10) else { return nil }
            return Match(range: result.range, kind: .paymentCard)
        }
    }
}
