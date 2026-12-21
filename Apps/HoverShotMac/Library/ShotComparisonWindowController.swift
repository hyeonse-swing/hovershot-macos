import AppKit
import CoreImage

enum ShotPixelComparison {
    static func difference(_ first: CGImage, _ second: CGImage) -> CGImage? {
        guard first.width == second.width, first.height == second.height else { return nil }
        let a = CIImage(cgImage: first)
        let background = CIImage(color: .white).cropped(to: a.extent)
        let output = a.composited(over: background).applyingFilter(
            "CIDifferenceBlendMode",
            parameters: [kCIInputBackgroundImageKey: CIImage(cgImage: second).composited(over: background)]
        )
        return CIContext().createCGImage(output, from: a.extent)
    }
}

@MainActor
final class ShotComparisonWindowController: NSWindowController, NSWindowDelegate {
    let shotIDs: Set<UUID>
    var onClose: (() -> Void)?

    private let sources: (CGImage, CGImage)?
    private let sideBySide: NSStackView
    private let differenceView = NSImageView()
    private let mode = NSSegmentedControl(labels: ["Side by Side", "Difference"], trackingMode: .selectOne, target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private var differenceImage: NSImage?
    private var computesDifference = false

    init(first: Shot, image firstImage: NSImage, second: Shot, image secondImage: NSImage) {
        shotIDs = [first.id, second.id]
        let firstPixels = firstImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let secondPixels = secondImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        if let firstPixels, let secondPixels,
           firstPixels.width == secondPixels.width, firstPixels.height == secondPixels.height {
            sources = (firstPixels, secondPixels)
        } else {
            sources = nil
        }
        sideBySide = NSStackView(views: [
            Self.pane(for: first, image: firstImage, pixels: firstPixels),
            Self.pane(for: second, image: secondImage, pixels: secondPixels),
        ])
        sideBySide.orientation = .horizontal
        sideBySide.alignment = .top
        sideBySide.distribution = .fillEqually
        sideBySide.spacing = 18

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 530),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Compare Shots"
        window.identifier = NSUserInterfaceItemIdentifier("compare-shots")
        window.minSize = NSSize(width: 540, height: 360)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        configureContents(in: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    private func configureContents(in window: NSWindow) {
        let content = NSView()
        window.contentView = content
        mode.selectedSegment = 0
        mode.setEnabled(sources != nil, forSegment: 1)
        mode.setAccessibilityLabel("Shot comparison mode")
        mode.target = self
        mode.action = #selector(handleComparisonModeChange)
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 12)
        differenceView.imageScaling = .scaleProportionallyUpOrDown
        differenceView.imageAlignment = .alignCenter
        differenceView.setAccessibilityLabel("Pixel difference between the selected captures")
        for view in [mode, status, sideBySide, differenceView] {
            content.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            mode.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            mode.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            status.topAnchor.constraint(equalTo: mode.bottomAnchor, constant: 9),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
        ])
        for view in [sideBySide, differenceView] {
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 12),
                view.leadingAnchor.constraint(equalTo: status.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: status.trailingAnchor),
                view.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            ])
        }
        for pane in sideBySide.arrangedSubviews {
            pane.heightAnchor.constraint(equalTo: sideBySide.heightAnchor).isActive = true
        }
        handleComparisonModeChange()
    }

    private static func pane(for shot: Shot, image: NSImage, pixels: CGImage?) -> NSView {
        let title = NSTextField(labelWithString: shot.title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let dimensions = pixels.map { "\($0.width) × \($0.height) px" } ?? ""
        let detail = NSTextField(labelWithString: dimensions)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        let preview = NSImageView()
        preview.image = image
        preview.imageAlignment = .alignCenter
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        preview.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        preview.setAccessibilityLabel(shot.title)
        let container = NSView()
        for view in [title, detail, preview] {
            container.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: container.topAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 3),
            preview.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 8),
            preview.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ] + [title, detail, preview].flatMap {
            [
                $0.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                $0.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ]
        })
        return container
    }

    @objc private func handleComparisonModeChange() {
        let showsDifference = mode.selectedSegment == 1
        sideBySide.isHidden = showsDifference
        differenceView.isHidden = !showsDifference
        guard showsDifference, let sources else {
            status.stringValue = sources == nil ? "Pixel difference requires captures of the same pixel dimensions." : ""
            return
        }
        if let differenceImage {
            differenceView.image = differenceImage
            status.stringValue = "Black pixels match. Brighter pixels show changes."
        } else if !computesDifference {
            computesDifference = true
            status.stringValue = "Comparing pixels…"
            Task { [weak self] in
                let pixels = await Task.detached(priority: .userInitiated) {
                    ShotPixelComparison.difference(sources.0, sources.1)
                }.value
                guard let self else { return }
                self.computesDifference = false
                self.differenceImage = pixels.map { NSImage(cgImage: $0, size: .zero) }
                guard self.mode.selectedSegment == 1 else { return }
                if let differenceImage = self.differenceImage {
                    self.differenceView.image = differenceImage
                    self.status.stringValue = "Black pixels match. Brighter pixels show changes."
                } else {
                    self.status.stringValue = "Could not create the difference image. Use Side by Side to compare these captures."
                }
            }
        }
    }
}
