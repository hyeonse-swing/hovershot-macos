import AppKit
import Library

@MainActor
public final class FloatingWindowCoordinator {
    private enum PresentationError: LocalizedError {
        case missingImage
        case unavailableShots(Int)

        var errorDescription: String? {
            switch self {
            case .missingImage:
                return "The original PNG is missing or unreadable. Restore the file or remove its entry in Shots Browser."
            case let .unavailableShots(count):
                let noun = count == 1 ? "shot" : "shots"
                return "\(count) saved \(noun) could not be opened. Restore the original PNG files or remove the unavailable entries in Shots Browser."
            }
        }
    }

    private let shotStore: ShotStore
    private var controllers: [UUID: FloatingShotWindowController] = [:]
    private var pendingStates: [UUID: FloatingShotState] = [:]
    private var pendingSaveTask: Task<Void, Never>?

    public var presentedShotIDs: Set<UUID> {
        Set(controllers.keys)
    }

    public var onAnnotateRequested: ((UUID) -> Void)?
    public var onCopyImageRequested: ((UUID) -> Void)?
    public var onExportRequested: ((UUID) -> Void)?
    public var onRevealInFinderRequested: ((UUID) -> Void)?
    public var onDragFileURLRequested: ((UUID) -> URL?)?

    public init(shotStore: ShotStore) {
        self.shotStore = shotStore
    }

    public func restoreVisibleShots() throws {
        try restoreShots(includeHidden: false)
    }

    public func restoreAllShots() throws {
        try restoreShots(includeHidden: true)
    }

    private func restoreShots(includeHidden: Bool) throws {
        let shots = try shotStore.loadShots()
        var changes: [UUID: FloatingShotState] = [:]
        var ready: [(shot: Shot, image: NSImage)] = []
        var unavailableCount = 0

        for var shot in shots {
            shot.floatingState = latestState(for: shot)
            guard includeHidden || shot.floatingState.isVisible else { continue }

            guard let image = shotStore.loadRenderedImage(for: shot) else {
                unavailableCount += 1
                if shot.floatingState.isVisible && controllers[shot.id] == nil {
                    shot.floatingState.isVisible = false
                    changes[shot.id] = shot.floatingState
                }
                continue
            }

            if !shot.floatingState.isVisible {
                shot.floatingState.isVisible = true
                changes[shot.id] = shot.floatingState
            }
            ready.append((shot, image))
        }

        if !changes.isEmpty {
            // Already-visible shots can still be restored if updating the
            // library's visibility fails, e.g. when the folder is read-only.
            do {
                try savePendingStates(adding: changes)
            } catch {
                for entry in ready where changes[entry.shot.id] == nil {
                    reveal(entry.shot, image: entry.image)
                }
                throw error
            }
        }
        for entry in ready {
            reveal(entry.shot, image: entry.image)
        }
        if unavailableCount > 0 { throw PresentationError.unavailableShots(unavailableCount) }
    }

    public func present(_ selection: Shot) throws {
        // A browser row can still hold outdated metadata or refer to a
        // recently deleted shot. Opening must never create a new record.
        var shot = try shotStore.loadShot(withID: selection.id)
        shot.floatingState = latestState(for: shot)
        guard let image = shotStore.loadRenderedImage(for: shot) else {
            if shot.floatingState.isVisible && controllers[shot.id] == nil {
                shot.floatingState.isVisible = false
                try savePendingStates(adding: [shot.id: shot.floatingState])
            }
            throw PresentationError.missingImage
        }

        if !shot.floatingState.isVisible {
            shot.floatingState.isVisible = true
            try savePendingStates(adding: [shot.id: shot.floatingState])
        }
        reveal(shot, image: image)
    }

    private func reveal(_ shot: Shot, image: NSImage) {
        if let controller = controllers[shot.id] {
            controller.update(shot: shot, image: image)
            controller.reveal()
            return
        }

        let controller = FloatingShotWindowController(shot: shot, image: image)
        controller.onStateChange = { [weak self] shotID, state in
            self?.recordFloatingState(for: shotID, state: state)
        }
        controller.onAnnotateRequested = { [weak self] shotID in
            self?.onAnnotateRequested?(shotID)
        }
        controller.onCopyImageRequested = { [weak self] shotID in
            self?.onCopyImageRequested?(shotID)
        }
        controller.onExportRequested = { [weak self] shotID in
            self?.onExportRequested?(shotID)
        }
        controller.onRevealInFinderRequested = { [weak self] shotID in
            self?.onRevealInFinderRequested?(shotID)
        }
        controller.onDragFileURLRequested = { [weak self] shotID in
            self?.onDragFileURLRequested?(shotID)
        }
        controllers[shot.id] = controller
        controller.reveal()
    }

    public func toggleClickThrough(for shotID: UUID) throws {
        let stored = try shotStore.loadShot(withID: shotID)
        var state = latestState(for: stored)
        state.ignoresMouseEvents.toggle()
        try savePendingStates(adding: [shotID: state])
        controllers[shotID]?.setClickThrough(state.ignoresMouseEvents)
    }

    public func disableClickThroughForAllShots() {
        // Always let the user regain control of open windows, even when the
        // store is unavailable. The pending states can be saved on a retry.
        for (id, controller) in controllers where controller.floatingState.ignoresMouseEvents {
            controller.setClickThrough(false)
            pendingStates[id] = controller.floatingState
        }

        do {
            for shot in try shotStore.loadShots() where controllers[shot.id] == nil {
                var state = latestState(for: shot)
                guard state.ignoresMouseEvents else { continue }
                state.ignoresMouseEvents = false
                pendingStates[shot.id] = state
            }
            try flushPendingChanges()
        } catch {
            NSLog("Could not save floating shot interaction modes: %@", error.localizedDescription)
        }
    }

    /// Used after a shot has been removed from the library.
    public func closeShot(withID shotID: UUID) {
        pendingStates[shotID] = nil
        guard let controller = controllers.removeValue(forKey: shotID) else { return }
        controller.invalidate()
        controller.window?.close()
    }

    public func refreshShotIfPresented(withID shotID: UUID) {
        guard
            let controller = controllers[shotID],
            let shot = try? shotStore.loadShot(withID: shotID),
            let image = shotStore.loadRenderedImage(for: shot)
        else { return }

        controller.update(shot: shot, image: image)
    }

    /// Save the most recent state before allowing the app to quit.
    public func flushPendingChanges() throws {
        try savePendingStates(adding: [:])
    }

    private func latestState(for shot: Shot) -> FloatingShotState {
        controllers[shot.id]?.floatingState ?? pendingStates[shot.id] ?? shot.floatingState
    }

    private func recordFloatingState(for shotID: UUID, state: FloatingShotState) {
        guard controllers[shotID] != nil else { return }
        pendingStates[shotID] = state

        if !state.isVisible {
            controllers[shotID] = nil
            saveIfPossible()
        } else {
            pendingSaveTask?.cancel()
            pendingSaveTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                self?.pendingSaveTask = nil
                self?.saveIfPossible()
            }
        }
    }

    private func saveIfPossible() {
        do {
            try flushPendingChanges()
        } catch {
            NSLog("Could not save floating shot state: %@", error.localizedDescription)
        }
    }

    private func savePendingStates(adding changes: [UUID: FloatingShotState]) throws {
        var statesToSave = pendingStates
        // Capture the final frame even if the last AppKit notification hasn't
        // arrived yet. Explicit state transitions take precedence.
        for id in pendingStates.keys {
            if let controller = controllers[id] {
                statesToSave[id] = controller.floatingState
            }
        }
        statesToSave.merge(changes, uniquingKeysWith: { _, latest in latest })
        guard !statesToSave.isEmpty else { return }

        try shotStore.updateFloatingStates(statesToSave)
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        pendingStates.removeAll()
    }
}
