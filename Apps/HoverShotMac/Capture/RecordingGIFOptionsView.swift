import AppKit

@MainActor
final class RecordingGIFOptionsView: NSView {
    private let sourceURL: URL
    private let source: RecordingGIFSource
    private let sizePicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let frameRatePicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let outputDetails = NSTextField(labelWithString: "")
    private let estimatedSize = NSTextField(labelWithString: "")
    private var estimateTask: Task<Void, Never>?

    var settings: RecordingGIFSettings {
        RecordingGIFSettings(
            resolution: RecordingGIFSettings.Resolution(rawValue: sizePicker.selectedTag()) ?? .px640,
            frameRate: RecordingGIFSettings.FrameRate(rawValue: frameRatePicker.selectedTag()) ?? .automatic
        )
    }

    init(sourceURL: URL, source: RecordingGIFSource) {
        self.sourceURL = sourceURL
        self.source = source
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 136))

        for resolution in RecordingGIFSettings.Resolution.allCases {
            sizePicker.addItem(withTitle: "\(resolution.rawValue) px maximum")
            sizePicker.lastItem?.tag = resolution.rawValue
        }
        sizePicker.selectItem(withTag: RecordingGIFSettings.Resolution.px640.rawValue)
        for rate in RecordingGIFSettings.FrameRate.allCases {
            frameRatePicker.addItem(withTitle: rate == .automatic ? "Automatic" : "\(rate.rawValue) FPS")
            frameRatePicker.lastItem?.tag = rate.rawValue
        }
        frameRatePicker.selectItem(withTag: RecordingGIFSettings.FrameRate.automatic.rawValue)
        sizePicker.setAccessibilityLabel("Maximum GIF dimension")
        frameRatePicker.setAccessibilityLabel("Target frames per second")
        frameRatePicker.toolTip = "Longer recordings use fewer frames per second to stay within 90 frames."

        for picker in [sizePicker, frameRatePicker] {
            picker.target = self
            picker.action = #selector(updateEstimate)
        }
        outputDetails.textColor = .secondaryLabelColor
        estimatedSize.textColor = .secondaryLabelColor
        estimatedSize.toolTip = "The estimate uses up to three frames. The final size depends on the recording."

        let controls = NSGridView(views: [
            [NSTextField(labelWithString: "Size"), sizePicker],
            [NSTextField(labelWithString: "Frame rate"), frameRatePicker]
        ])
        controls.columnSpacing = 12
        controls.rowSpacing = 6
        controls.column(at: 0).xPlacement = .trailing
        controls.column(at: 1).xPlacement = .leading

        let content = NSStackView(views: [controls, outputDetails, estimatedSize])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            content.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8)
        ])
        updateEstimate()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func cancelEstimate() {
        estimateTask?.cancel()
        estimateTask = nil
    }

    @objc private func updateEstimate() {
        cancelEstimate()
        let currentSettings = settings
        let source = self.source
        let sourceURL = self.sourceURL
        let size = source.pixelSize(resolution: currentSettings.resolution)
        let frames = RecordingGIFExportService.recommendedFrameDelays(
            for: source.duration, frameRate: currentSettings.frameRate
        ).count
        let effectiveRate = Double(frames) / source.duration
        let roundedRate = effectiveRate.formatted(.number.precision(.fractionLength(0...1)))
        let frameCount = frames == RecordingGIFSource.frameLimit ? "\(frames) frames (limit)" : "\(frames) frames"
        outputDetails.stringValue = "\(Int(size.width)) × \(Int(size.height)) px · \(frameCount) · \(roundedRate) FPS"
        estimatedSize.stringValue = "Estimating file size…"

        estimateTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(160))
                let estimate = Task.detached(priority: .utility) {
                    try await RecordingGIFExportService.estimateByteCount(
                        from: sourceURL, source: source, settings: currentSettings
                    )
                }
                let bytes = try await withTaskCancellationHandler {
                    try await estimate.value
                } onCancel: {
                    estimate.cancel()
                }
                try Task.checkCancellation()
                let formatted = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                self?.estimatedSize.stringValue = "Estimated file size · \(formatted)"
            } catch {
                guard !Task.isCancelled else { return }
                self?.estimatedSize.stringValue = "File size estimate unavailable"
            }
        }
    }
}
