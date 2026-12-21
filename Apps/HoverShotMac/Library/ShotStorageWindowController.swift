import AppKit

@MainActor
final class ShotStorageWindowController: NSWindowController {
    private static let automaticKey = "HoverShot.automaticShotCleanup"
    private static let retentionKey = "HoverShot.shotRetentionDays"

    static func cleanupEnabled(_ defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: automaticKey)
    }

    static func retention(_ defaults: UserDefaults) -> ShotRetentionPeriod {
        ShotRetentionPeriod(rawValue: defaults.integer(forKey: retentionKey)) ?? .sixty
    }

    var protectedIDs: () -> Set<UUID> = { [] }

    private let store: ShotStore
    private let defaults: UserDefaults
    private let usage = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let retentionPicker = NSPopUpButton()
    private let automatic = NSButton(checkboxWithTitle: "Automatically move eligible shots to Trash", target: nil, action: nil)
    private let apply = NSButton(title: "Save Schedule", target: nil, action: nil)
    private let clean = NSButton(title: "Review Cleanup…", target: nil, action: nil)
    private let restore = NSButton(title: "Restore Cleanup Folder…", target: nil, action: nil)

    init(store: ShotStore, defaults: UserDefaults) {
        self.store = store
        self.defaults = defaults
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 374),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Shot Storage"
        window.identifier = NSUserInterfaceItemIdentifier("shot-storage")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildWindow(window)
        loadSchedule()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func present() {
        loadSchedule()
        showWindow(nil)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    private func loadSchedule() {
        retentionPicker.selectItem(withTag: Self.retention(defaults).rawValue)
        automatic.state = Self.cleanupEnabled(defaults) ? .on : .off
        refreshSummary()
    }

    private var chosenRetention: ShotRetentionPeriod {
        ShotRetentionPeriod(rawValue: retentionPicker.selectedTag()) ?? .sixty
    }

    private func buildWindow(_ window: NSWindow) {
        let content = NSView()
        window.contentView = content
        usage.font = .monospacedDigitSystemFont(ofSize: 28, weight: .semibold)
        countLabel.textColor = .secondaryLabelColor
        status.textColor = .secondaryLabelColor
        status.setAccessibilityLabel("Cleanup status")
        for period in ShotRetentionPeriod.allCases {
            retentionPicker.addItem(withTitle: "\(period.rawValue) days")
            retentionPicker.lastItem?.tag = period.rawValue
        }
        retentionPicker.setAccessibilityLabel("Keep recent shots for")
        retentionPicker.target = self
        retentionPicker.action = #selector(refreshSummary)
        automatic.target = self
        automatic.action = #selector(refreshSummary)
        apply.target = self
        apply.action = #selector(saveSchedule)
        clean.target = self
        clean.action = #selector(reviewCleanup)
        restore.target = self
        restore.action = #selector(restoreCleanup)
        for button in [apply, clean, restore] {
            button.bezelStyle = .rounded
        }

        let explanation = NSTextField(wrappingLabelWithString: "Only old, hidden shots are eligible. Favorites, in-use and restored shots, newly renamed shots, and shots with notes, tags, or annotations are kept. Earlier title-only edits may still appear in the preview.")
        explanation.textColor = .secondaryLabelColor
        let restoreInfo = NSTextField(wrappingLabelWithString: "Trash still uses disk space. To recover shots, move their HoverShot Cleanup folder out of Trash and select it here.")
        restoreInfo.textColor = .secondaryLabelColor

        let rows: [NSView] = [
            usage,
            countLabel,
            NSBox.separator(),
            Self.horizontal([NSTextField(labelWithString: "Keep shots for"), retentionPicker, clean]),
            explanation,
            Self.horizontal([automatic, apply]),
            status,
            NSBox.separator(),
            Self.horizontal([restore]),
            restoreInfo,
        ]
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -18),
        ] + [status, explanation, restoreInfo].map {
            $0.widthAnchor.constraint(equalTo: stack.widthAnchor)
        })
        for separator in rows.compactMap({ $0 as? NSBox }) {
            separator.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private static func horizontal(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    @objc private func refreshSummary() {
        let wantsAutomatic = automatic.state == .on
        apply.isEnabled = wantsAutomatic != Self.cleanupEnabled(defaults) ||
            (wantsAutomatic && chosenRetention != Self.retention(defaults))
        do {
            let summary = try store.storageInfo(retention: chosenRetention, excluding: protectedIDs())
            let needsRecovery = try store.hasInterruptedCleanup()
            usage.stringValue = Self.size(summary.imageBytes)
            countLabel.stringValue = "\(summary.shotCount) stored shots · Size of files in the image library"
            status.stringValue = needsRecovery
                ? "Recover the interrupted cleanup before moving more shots."
                : "\(summary.candidates.count) eligible · \(Self.size(summary.eligibleBytes))"
            clean.title = needsRecovery ? "Retry Recovery" : "Review Cleanup…"
            clean.isEnabled = needsRecovery || !summary.candidates.isEmpty
        } catch {
            usage.stringValue = "Storage unavailable"
            countLabel.stringValue = ""
            status.stringValue = error.localizedDescription
            clean.isEnabled = false
        }
    }

    @objc private func saveSchedule() {
        let period = chosenRetention
        if automatic.state == .off {
            defaults.set(false, forKey: Self.automaticKey)
            refreshSummary()
            status.stringValue = "Automatic cleanup is off."
            return
        }

        guard let window else { return }
        do {
            let summary = try store.storageInfo(retention: period, excluding: protectedIDs())
            let alert = NSAlert()
            alert.messageText = "Turn on automatic cleanup?"
            alert.informativeText = "Eligible hidden shots at least \(period.rawValue) days old will move to Trash when HoverShot starts and while it runs. \(summary.candidates.count) currently qualify (\(Self.size(summary.eligibleBytes))). Older shots with only a title edit could qualify."
            alert.addButton(withTitle: "Save Schedule")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                guard response == .alertFirstButtonReturn else {
                    self.loadSchedule()
                    return
                }
                self.defaults.set(period.rawValue, forKey: Self.retentionKey)
                self.defaults.set(true, forKey: Self.automaticKey)
                self.refreshSummary()
                self.status.stringValue = "Automatic cleanup is on."
            }
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func reviewCleanup() {
        let period = chosenRetention
        guard let window else { return }
        do {
            if try store.hasInterruptedCleanup() {
                let count = try store.recoverInterruptedCleanups()
                refreshSummary()
                status.stringValue = "\(count) shots recovered from an interrupted cleanup."
                return
            }
            let summary = try store.storageInfo(retention: period, excluding: protectedIDs())
            guard !summary.candidates.isEmpty else {
                refreshSummary()
                return
            }
            let alert = NSAlert()
            alert.messageText = "Move \(summary.candidates.count) eligible shots to Trash?"
            alert.informativeText = "This moves \(Self.size(summary.eligibleBytes)) of images at least \(period.rawValue) days old into a recoverable folder."
            let list = NSTextView(frame: NSRect(x: 0, y: 0, width: 340, height: 124))
            list.string = summary.candidates.map(\.title).joined(separator: "\n")
            list.isEditable = false
            list.setAccessibilityLabel("Shots included in cleanup")
            list.isVerticallyResizable = true
            let scroll = NSScrollView(frame: list.frame)
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            scroll.documentView = list
            alert.accessoryView = scroll
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
            let approved = Set(summary.candidates.map(\.id))
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertSecondButtonReturn, let self else { return }
                do {
                    let count = try self.store.moveOldShotsToTrash(
                        retention: period, excluding: self.protectedIDs(), approvedIDs: approved
                    )
                    self.refreshSummary()
                    self.status.stringValue = count == 0 ? "The selected shots are now protected." : "\(count) shots moved to Trash."
                } catch {
                    self.status.stringValue = error.localizedDescription
                }
            }
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func restoreCleanup() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.title = "Restore a HoverShot Cleanup Folder"
        panel.prompt = "Restore"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do {
                let count = try self.store.restoreCleanupFolder(url)
                self.refreshSummary()
                self.status.stringValue = count == 0 ? "These shots are already in the library." : "\(count) shots restored."
            } catch {
                self.status.stringValue = error.localizedDescription
            }
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private extension NSBox {
    static func separator() -> NSBox {
        let separator = NSBox()
        separator.boxType = .separator
        return separator
    }
}
