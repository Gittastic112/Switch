import AppKit
import ApplicationServices

enum PickerWindowID: Hashable {
    case native(WindowID)
    case chrome(pid_t, Int32)
}

enum PickerWindow {
    case native(SwitchWindow)
    case chrome(NSRunningApplication, Int32)

    var id: PickerWindowID {
        switch self {
        case .native(let window): return .native(window.id)
        case .chrome(let app, let id): return .chrome(app.processIdentifier, id)
        }
    }

    var owner: NSRunningApplication {
        switch self {
        case .native(let window): return window.owner
        case .chrome(let app, _): return app
        }
    }

    var appName: String { owner.localizedName ?? "Application" }
    var icon: NSImage? { owner.icon }
    var appIdentity: String { owner.bundleIdentifier ?? String(owner.processIdentifier) }
}

/// Browser scripting IDs and AX references use different namespaces. Link them
/// only when both interfaces identify the currently visible, focused window.
@MainActor
final class PickerWindowAccess {
    let native = WindowAccess()
    private var providers: [pid_t: NSRunningApplication] = [:]
    private var observed: [PickerWindowID: SwitchWindow] = [:]
    private(set) var scriptCount: Int = 0
    private var currentPermit: ChromeScriptWindows.Permit?

    private func permit(for scope: Set<pid_t>?) -> ChromeScriptWindows.Permit? {
        if let existing = currentPermit, existing.fixturePIDs == scope { return existing }
        currentPermit?.cancel()
        if let scope {
            #if SWITCH_LIVE_TESTS
            guard !scope.isEmpty else { return nil }
            currentPermit = ChromeScriptWindows.Permit(fixturePIDs: scope)
            #else
            return nil
            #endif
        } else {
            guard ChromeScriptWindows.userEnabled else { return nil }
            currentPermit = ChromeScriptWindows.Permit()
        }
        return currentPermit
    }

    func reset() {
        currentPermit?.cancel()
        currentPermit = nil
        providers.removeAll()
        observed.removeAll()
        scriptCount = 0
        native.resetChromeDiscovery()
    }

    func scripted(_ app: NSRunningApplication) -> Bool {
        providers[app.processIdentifier] == app && !app.isTerminated
    }

    func merge(_ snapshot: WindowSnapshot, allowedPIDs: Set<pid_t>?, scripting: Bool) async
        -> (windows: [PickerWindow], focused: PickerWindowID?) {
        var windows = snapshot.windows.map(PickerWindow.native)
        var focused = snapshot.focused.map(PickerWindowID.native)
        scriptCount = 0
        guard scripting, let permit = permit(for: allowedPIDs) else {
            currentPermit?.cancel()
            currentPermit = nil
            providers.removeAll()
            observed.removeAll()
            return (windows, focused)
        }
        let apps = allowedPIDs?.compactMap { NSRunningApplication(processIdentifier: $0) }
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome")
        var available: [pid_t: NSRunningApplication] = [:]
        for app in apps where app.bundleIdentifier == "com.google.Chrome" && app.activationPolicy == .regular && !app.isTerminated {
            let pid = app.processIdentifier
            guard !Task.isCancelled, permit.allows(pid) else { break }
            let ids = await Task.detached { try? ChromeScriptWindows.windowIDs(pid: pid, permit: permit).get() }.value
            guard !Task.isCancelled, !app.isTerminated, permit.allows(pid), let ids, !ids.isEmpty else { continue }
            let ordinary = Set(snapshot.windows.compactMap { row in
                row.id.pid == pid && native.isStandardChromeWindow(row.id) ? row.id : nil
            })
            // If Chrome's scripting response is incomplete, retain the richer AX list.
            guard ids.count >= ordinary.count else { continue }
            available[pid] = app
            let position = windows.firstIndex { $0.owner == app } ?? windows.endIndex
            windows.removeAll { row in
                guard case let .native(window) = row else { return false }
                return ordinary.contains(window.id)
            }
            windows.insert(contentsOf: ids.map { .chrome(app, $0) }, at: min(position, windows.endIndex))
            scriptCount += ids.count
            if NSWorkspace.shared.frontmostApplication == app,
               snapshot.focused.map({ $0.pid == pid && native.isStandardChromeWindow($0) }) ?? true {
                let key = native.focusedWindowID(of: app)
                let first = await Task.detached { try? ChromeScriptWindows.frontWindowID(pid: pid, permit: permit).get() }.value
                if !Task.isCancelled, permit.allows(pid), NSWorkspace.shared.frontmostApplication == app,
                   let first, first == ids.first, let key, native.focusedWindowID(of: app) == key,
                   native.isStandardChromeWindow(key), native.isVisibleChromeWindow(key) {
                    let id = PickerWindowID.chrome(pid, first)
                    focused = id
                    remember(id, nativeID: key, app: app)
                }
            }
        }
        guard !Task.isCancelled, AXIsProcessTrusted() else { return ([], nil) }
        providers = available
        let current = Set(windows.map(\.id))
        observed = observed.filter { current.contains($0.key) && !$0.value.owner.isTerminated }
        return (windows, focused)
    }

    func noteChromeFocus(_ app: NSRunningApplication, nativeID: WindowID?, allowedPIDs: Set<pid_t>?) async -> PickerWindowID? {
        guard app.bundleIdentifier == "com.google.Chrome", !app.isTerminated,
              nativeID.map(native.isStandardChromeWindow) ?? true else { return nativeID.map(PickerWindowID.native) }
        let pid = app.processIdentifier
        guard let permit = permit(for: allowedPIDs), permit.allows(pid) else { return nativeID.map(PickerWindowID.native) }
        let value = await Task.detached { try? ChromeScriptWindows.frontWindowID(pid: pid, permit: permit).get() }.value
        guard !Task.isCancelled, permit.allows(pid), NSWorkspace.shared.frontmostApplication == app else { return nil }
        guard let value else { return nativeID.map(PickerWindowID.native) }
        let id = PickerWindowID.chrome(pid, value)
        if let key = nativeID, native.focusedWindowID(of: app) == key, native.isVisibleChromeWindow(key) {
            remember(id, nativeID: key, app: app)
        }
        return id
    }

    private func remember(_ id: PickerWindowID, nativeID: WindowID, app: NSRunningApplication) {
        observed = observed.filter { $0.key == id || $0.value.id != nativeID }
        observed[id] = SwitchWindow(id: nativeID, appName: app.localizedName ?? "Google Chrome", owner: app)
    }

    func display(for id: PickerWindowID) -> NSScreen? {
        if case .native(let key) = id { return native.display(for: key) }
        return observed[id].flatMap { native.display(for: $0.id) } ?? NSScreen.main
    }

    func pickerTitle(for window: PickerWindow) async -> String? {
        guard !Task.isCancelled, WindowTitleConsent.enabled, AXIsProcessTrusted() else { return nil }
        switch window {
        case .native(let row): return await native.pickerTitle(for: row)
        case .chrome(let app, let id):
            guard scripted(app), let permit = currentPermit, permit.allows(app.processIdentifier) else { return nil }
            let lookup = Task.detached { ChromeScriptWindows.pickerTitle(id: id, owner: app, permit: permit) }
            let title = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
            guard !Task.isCancelled, WindowTitleConsent.enabled, scripted(app), permit.allows(app.processIdentifier) else { return nil }
            return title
        }
    }

    func previewIdentity(for window: PickerWindow) async -> (title: String, frame: CGRect)? {
        guard !Task.isCancelled, WindowPreviewConsent.allowsCapture else { return nil }
        switch window {
        case .native(let row): return await native.previewIdentity(for: row)
        case .chrome(let app, let id):
            guard scripted(app), let permit = currentPermit, permit.allows(app.processIdentifier) else { return nil }
            let lookup = Task.detached { ChromeScriptWindows.previewIdentity(id: id, owner: app, permit: permit) }
            let identity = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
            guard !Task.isCancelled, WindowPreviewConsent.allowsCapture, scripted(app),
                  permit.allows(app.processIdentifier) else { return nil }
            return identity
        }
    }

    func focus(_ window: PickerWindow, allowedPIDs: Set<pid_t>?, scripting: Bool) async -> Bool {
        let owner = window.owner, pid = owner.processIdentifier
        guard !Task.isCancelled, !owner.isTerminated, allowedPIDs?.contains(pid) != false else { return false }
        switch window {
        case .native(let row): return await native.focus(row)
        case .chrome(_, let destination):
            guard scripting, scripted(owner), let origin = NSWorkspace.shared.frontmostApplication,
                  let permit = permit(for: allowedPIDs), permit.allows(pid) else { return false }
            let sameGestureForeground = {
                WindowAccess.permitsFocus(from: origin, to: owner, frontmost: NSWorkspace.shared.frontmostApplication)
            }
            let mayFocusNative = {
                guard permit.allows(pid), sameGestureForeground(), !owner.isTerminated,
                      case .success = ChromeScriptWindows.checkPermission(pid: pid, prompt: false) else { return false }
                return true
            }
            // Chrome sometimes replaces the AX handle on entering full screen.
            // A stale handle must not veto independent confirmation of its new one.
            let known = observed[window.id].flatMap { native.isStandardChromeWindow($0.id) ? $0 : nil }
            // Known windows keep the native raise path, which switches Spaces and
            // restores minimized windows. Verify the scripting identity as well.
            if let known, known.owner == owner, await native.focus(known, whileAuthorized: mayFocusNative) {
                let selected = await Task.detached { ChromeScriptWindows.frontWindowID(pid: pid, permit: permit) }.value
                guard !Task.isCancelled, sameGestureForeground(), permit.allows(pid) else { return false }
                switch selected {
                case .success(destination): return NSWorkspace.shared.frontmostApplication == owner
                case .failure(.permission): return false
                default: break
                }
            }
            guard !Task.isCancelled, sameGestureForeground(), !owner.isTerminated, permit.allows(pid) else { return false }
            let previous = native.focusedWindowID(of: owner)
            let previousID = await Task.detached { try? ChromeScriptWindows.frontWindowID(pid: pid, permit: permit).get() }.value
            guard !Task.isCancelled, sameGestureForeground(), !owner.isTerminated, permit.allows(pid) else { return false }
            let result = await Task.detached {
                ChromeScriptWindows.raise(id: destination, pid: pid, permit: permit, whileFocusIsCurrent: sameGestureForeground)
            }.value
            guard !Task.isCancelled, sameGestureForeground(), !owner.isTerminated, permit.allows(pid),
                  case .success = result else { return false }
            if NSWorkspace.shared.frontmostApplication != owner {
                guard mayFocusNative(), sameGestureForeground(), owner.activate(options: []) else { return false }
            }
            let deadline = ContinuousClock.now + .seconds(3)
            var matchingSince: ContinuousClock.Instant?
            var matchedKey: WindowID?
            repeat {
                guard !Task.isCancelled, sameGestureForeground(), !owner.isTerminated, permit.allows(pid) else { return false }
                let currentID = await Task.detached { try? ChromeScriptWindows.frontWindowID(pid: pid, permit: permit).get() }.value
                if NSWorkspace.shared.frontmostApplication == owner, currentID == destination,
                   let key = native.focusedWindowID(of: owner), native.isStandardChromeWindow(key),
                   (known == nil || known?.id == key), (previousID == destination || previous == nil || previous != key),
                   native.isVisibleChromeWindow(key) {
                    if matchedKey != key { matchedKey = key; matchingSince = .now }
                    if let since = matchingSince, since.duration(to: .now) >= .milliseconds(125) {
                        remember(window.id, nativeID: key, app: owner)
                        return true
                    }
                } else { matchingSince = nil; matchedKey = nil }
                try? await Task.sleep(for: .milliseconds(60))
            } while ContinuousClock.now < deadline
            return false
        }
    }
}
