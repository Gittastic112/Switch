import AppKit
import ApplicationServices

@MainActor
final class PickerController {
    private final class Gesture {
        enum Ending { case held, released, cancelled }
        var ending = Ending.held
        var steps: [Bool] = []
        var prepared = false
        let started = ContinuousClock.now
        let scope: Set<pid_t>?
        init(scope: Set<pid_t>?) { self.scope = scope }
    }

    private let access = PickerWindowAccess()
    private var scripting: Bool {
        if let trial { return trial.usesChromeScripting && trial.eligiblePIDs != nil }
        return ChromeScriptWindows.userEnabled
    }
    private var observationTask: Task<Void, Never>?
    private let panel = SwitcherPanel()
    private let preview = WindowPreviewPresenter<PickerWindowID>()
    private let titles = WindowTitleLoader<PickerWindowID>()
    private var showingPreviews = false
    private let trial: LiveTrial?
    private let shortcut: GlobalShortcut
    private let report: (String?) -> Void
    private var session = SwitcherSession<PickerWindowID>()
    private var queue: [Gesture] = []
    private var held: Gesture?
    private var drainTask: Task<Void, Never>?
    private var generation: UInt = 0
    private var displayTask: Task<Void, Never>?
    private var observer: FocusObserver?
    private var windows: [PickerWindow] = []
    private var byID: [PickerWindowID: PickerWindow] = [:]
    private var windowNumbers: [PickerWindowID: Int] = [:]
    private var retryAfter: [PickerWindowID: ContinuousClock.Instant] = [:]
    private var refreshAfter = ContinuousClock.now
    private var spaceNeedsRefresh = false
    private var lastScope: Set<pid_t>?

    init(shortcut: GlobalShortcut, trial: LiveTrial?, report: @escaping (String?) -> Void) {
        self.shortcut = shortcut
        self.trial = trial
        self.report = report
    }

    var observation: (visible: Bool, selectedIndex: Int?, itemCount: Int) {
        (panel.isVisible, panel.highlightedIndex, panel.visibleItemCount)
    }

    var trialHighlightedWindow: WindowID? {
        guard case .native(let id) = highlightedID else { return nil }
        return id
    }

    var trialHighlightedChromeScriptID: Int32? {
        guard case .chrome(_, let id) = highlightedID else { return nil }
        return id
    }

    private var highlightedID: PickerWindowID? {
        guard trial != nil, panel.isVisible, let index = panel.highlightedIndex,
              session.ordered.indices.contains(index) else { return nil }
        return session.ordered[index]
    }

    func start() {
        guard observer == nil, AXIsProcessTrusted() else { return }
        observer = FocusObserver { [weak self] change in
            guard let self else { return }
            if change == .space { spaceNeedsRefresh = true }
            observeFocus()
        }
        observeFocus()
    }

    private func observeFocus() {
        guard queue.isEmpty else { return }
        let scope = trial?.eligiblePIDs
        let front = access.native.eligibleFrontmost(allowedPIDs: scope)
        observer?.watch(app: front)
        observationTask?.cancel()
        guard scope == lastScope, let front else { return }
        let key = access.native.focusedWindowID(of: front)
        if scripting && front.bundleIdentifier == "com.google.Chrome" {
            observationTask = Task { [weak self] in
                guard let self, let id = await access.noteChromeFocus(front, nativeID: key, allowedPIDs: scope),
                      !Task.isCancelled, queue.isEmpty, trial?.eligiblePIDs == scope, hasWindowAccess() else { return }
                session.noteFocus(id)
            }
        } else if let key { session.noteFocus(.native(key)) }
    }

    func receive(_ event: ShortcutEvent) {
        switch event {
        case .step(let reverse):
            let gesture: Gesture
            if let held { gesture = held }
            else {
                observationTask?.cancel()
                gesture = Gesture(scope: trial?.eligiblePIDs)
                held = gesture
                queue.append(gesture)
            }
            if queue.first === gesture, session.isActive {
                session.step(backward: reverse)
                if panel.isVisible, let index = session.selectedIndex { updateHighlight(index) }
                return
            }
            gesture.steps.append(reverse)
        case .commit, .cancel:
            guard let gesture = held else { return }
            held = nil
            gesture.ending = event == .commit ? .released : .cancelled
            if queue.first === gesture { dismissPanel() }
        }
        if drainTask == nil {
            let token = generation
            drainTask = Task { await drain(startedIn: token) }
        }
    }

    // Snapshotting and raising can yield to the run loop. Buffer whole gestures
    // so a quick release commits its own choice even if a second tap has arrived.
    private func drain(startedIn currentGeneration: UInt) async {
        defer { if currentGeneration == generation { drainTask = nil } }
        while !Task.isCancelled, let gesture = queue.first {
            if gesture.ending != .cancelled && !gesture.prepared { await prepare(gesture) }
            guard queue.first === gesture else { continue }
            if gesture.ending != .cancelled {
                for reverse in gesture.steps { session.step(backward: reverse) }
                gesture.steps.removeAll(keepingCapacity: true)
            }
            if gesture.ending == .held, session.isActive {
                if panel.isVisible, let index = session.selectedIndex { updateHighlight(index) }
                return
            }
            dismissPanel()
            if gesture.ending == .released, let id = session.finish(), let target = byID[id],
               AXIsProcessTrusted(), inScope(gesture) {
                let accepted = await access.focus(target, allowedPIDs: gesture.scope, scripting: scripting)
                guard !Task.isCancelled, queue.first === gesture, hasWindowAccess() else { return }
                trial?.recordAttempt(windowCount: windows.count, outcome: accepted ? "accepted" : "refused")
                if accepted { session.noteFocus(id); report(nil) }
                else {
                    // Refresh closed windows, but keep an open Chrome window
                    // available for a second attempt at the same numbered tile.
                    if target.appIdentity != "com.google.Chrome" { retryAfter[id] = .now + .seconds(2) }
                    refreshAfter = .now
                    let label = windowNumbers[id].map { "Window \($0)" } ?? "window"
                    report("Couldn’t bring \(target.appName) \(label) forward")
                }
            } else { session.cancel() }
            if queue.first === gesture { queue.removeFirst() }
            if held === gesture { held = nil; shortcut.endGesture() }
        }
        observeFocus()
    }

    private func inScope(_ gesture: Gesture) -> Bool {
        guard let scope = gesture.scope else { return trial?.eligiblePIDs == nil }
        guard scope == trial?.eligiblePIDs, let front = NSWorkspace.shared.frontmostApplication else { return false }
        return scope.contains(front.processIdentifier)
    }

    private func hasWindowAccess() -> Bool {
        if AXIsProcessTrusted() { return true }
        observer?.watch(app: nil)
        reset()
        return false
    }

    private func prepare(_ gesture: Gesture) async {
        gesture.prepared = true
        if lastScope != gesture.scope {
            lastScope = gesture.scope
            session = SwitcherSession()
            windowNumbers.removeAll()
            retryAfter.removeAll()
            refreshAfter = .now
        }
        guard hasWindowAccess(), inScope(gesture) else { gesture.ending = .cancelled; return }
        let focused: PickerWindowID?
        // Chrome can add or close an off-Space window while its AX list is identical.
        if scripting || spaceNeedsRefresh || ContinuousClock.now >= refreshAfter || access.native.chromeWindowListChanged() {
            // A Space change during discovery must still refresh the next gesture.
            spaceNeedsRefresh = false
            let axSnapshot = await access.native.snapshot(allowedPIDs: gesture.scope)
            guard queue.first === gesture, gesture.ending != .cancelled, hasWindowAccess(), inScope(gesture) else {
                gesture.ending = .cancelled
                return
            }
            let snapshot = await access.merge(axSnapshot, allowedPIDs: gesture.scope, scripting: scripting)
            guard queue.first === gesture, gesture.ending != .cancelled, hasWindowAccess(), inScope(gesture) else {
                gesture.ending = .cancelled
                return
            }
            if gesture.scope != nil {
                var details = access.native.trialDiagnostics
                if scripting {
                    details["nativeWindowCount"] = axSnapshot.windows.count
                    details["scriptWindowCount"] = access.scriptCount
                    details["windowCount"] = snapshot.windows.count
                }
                trial?.recordDiscovery(details)
            }
            windows = snapshot.windows
            byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
            updateNumbers()
            focused = snapshot.focused
            refreshAfter = .now + .milliseconds(500)
        } else { focused = access.native.focusedWindowID(allowedPIDs: gesture.scope).map(PickerWindowID.native) }
        guard inScope(gesture) else { gesture.ending = .cancelled; return }
        retryAfter = retryAfter.filter { $0.value > .now }
        let ids = windows.map(\.id).filter { retryAfter[$0] == nil || $0 == focused }
        guard !ids.isEmpty, !gesture.steps.isEmpty else {
            gesture.ending = .cancelled
            report("No available windows")
            return
        }
        let firstReverse = gesture.steps.removeFirst()
        session.begin(available: ids, focused: focused, backward: firstReverse)
        if gesture.ending == .held {
            displayTask = Task { [weak self, weak gesture] in
                guard let gesture else { return }
                try? await Task.sleep(until: gesture.started + .milliseconds(100), clock: .continuous)
                guard !Task.isCancelled, let self, self.held === gesture, self.queue.first === gesture,
                      self.hasWindowAccess(), self.inScope(gesture),
                      let index = self.session.selectedIndex else { return }
                var icons: [String: NSImage] = [:]
                let items = self.session.ordered.compactMap { id -> SwitcherPanel.Item? in
                    guard let window = self.byID[id] else { return nil }
                    let key = window.appIdentity
                    if icons[key] == nil { icons[key] = window.icon }
                    return SwitcherPanel.Item(appName: window.appName, icon: icons[key],
                                              windowNumber: self.windowNumbers[id] ?? 1)
                }
                self.showingPreviews = self.trial == nil && WindowPreviewConsent.allowsCapture
                let showTitles = self.trial == nil && WindowTitleConsent.enabled
                self.panel.show(items: items, selectedIndex: index, screen: focused.flatMap(self.access.display),
                                withPreview: self.showingPreviews, withTitles: showTitles)
                self.updatePreview(index)
                if showTitles { self.loadTitles(startingAt: index) }
            }
        }
    }

    private func loadTitles(startingAt index: Int) {
        titles.show(session.ordered, startingAt: index, allowed: { [weak self] in
            self?.panel.isVisible == true && WindowTitleConsent.enabled && AXIsProcessTrusted()
        }, read: { [weak self] id in
            guard let self, let window = self.byID[id] else { return nil }
            return await self.access.pickerTitle(for: window)
        }, display: { [weak panel] row, title in
            panel?.setWindowTitle(title, at: row)
        })
    }

    private func updateNumbers() {
        windowNumbers = windowNumbers.filter { byID[$0.key] != nil }
        var used: [String: Set<Int>] = [:]
        for window in windows {
            if let number = windowNumbers[window.id] {
                used[window.appIdentity, default: []].insert(number)
            }
        }
        for window in windows where windowNumbers[window.id] == nil {
            var number = 1
            while used[window.appIdentity, default: []].contains(number) { number += 1 }
            windowNumbers[window.id] = number
            used[window.appIdentity, default: []].insert(number)
        }
    }

    private func updateHighlight(_ index: Int) {
        panel.update(selectedIndex: index)
        updatePreview(index)
    }

    private func updatePreview(_ index: Int) {
        guard showingPreviews, panel.isVisible, session.ordered.indices.contains(index),
              let target = byID[session.ordered[index]] else { return }
        preview.select(target.id, allowed: { WindowPreviewConsent.allowsCapture && !target.owner.isTerminated },
                       capture: { [access] in await WindowPreview.image(for: target, using: access) },
                       display: { [weak panel] image, status in panel?.setPreview(image, status: status) })
    }

    private func dismissPanel() {
        titles.clear()
        showingPreviews = false
        preview.clear()
        displayTask?.cancel()
        displayTask = nil
        panel.hide()
    }

    func reset() {
        generation &+= 1
        drainTask?.cancel()
        drainTask = nil
        shortcut.endGesture()
        held = nil
        queue.removeAll()
        dismissPanel()
        session = SwitcherSession()
        observationTask?.cancel()
        observationTask = nil
        access.reset()
        windows.removeAll()
        byID.removeAll()
        refreshAfter = .now
        windowNumbers.removeAll()
        retryAfter.removeAll()
    }

    func stop() {
        reset()
        observer?.stop()
        observer = nil
    }
}
