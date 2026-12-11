import AppKit
import ApplicationServices

// AX can vend a fresh reference to the same window on each query. CFEqual and
// CFHash identify the window independently of the Swift reference's address.
struct WindowID: Hashable {
    let pid: pid_t
    let element: AXUIElement

    init?(pid: pid_t, element: AXUIElement) {
        guard Self.isOwned(element, by: pid) else { return nil }
        self.pid = pid
        self.element = element
    }

    static func isOwned(_ element: AXUIElement, by pid: pid_t) -> Bool {
        var actualPID: pid_t = 0
        return pid > 0 && AXUIElementGetPid(element, &actualPID) == .success && actualPID == pid
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && CFEqual(lhs.element, rhs.element)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(pid)
        hasher.combine(CFHash(element))
    }
}

struct SwitchWindow {
    let id: WindowID
    let appName: String
    let owner: NSRunningApplication

    var icon: NSImage? { owner.icon }
    var appIdentity: String { owner.bundleIdentifier ?? String(owner.processIdentifier) }
}

struct WindowSnapshot {
    let windows: [SwitchWindow]
    let focused: WindowID?
}

@MainActor
final class WindowAccess {
    private let workspace = NSWorkspace.shared
    private let systemWide = AXUIElementCreateSystemWide()
    private let windowAttributes = [kAXRoleAttribute, kAXSubroleAttribute] as CFArray
    private let supportedSubroles: Set<String> = [kAXStandardWindowSubrole, kAXDialogSubrole, kAXUnknownSubrole]
    private var timeoutStatus: AXError?
    private var diagnosticPIDs: Set<pid_t> = []
    private(set) var trialDiagnostics: [String: Any] = [:]
    private let chromeBundle = "com.google.Chrome"
    private var snapshotScope: Set<pid_t>?
    private var chromeWindows: [pid_t: Set<WindowID>] = [:]
    private var chromeListsCacheable = true
    private final class ChromeOwner {
        let app: NSRunningApplication
        var history = ChromeWindowHistory<WindowID>()
        init(_ app: NSRunningApplication) { self.app = app }
    }
    private var chromeOwners: [pid_t: ChromeOwner] = [:]

    func resetChromeDiscovery() {
        chromeOwners.removeAll()
        chromeWindows.removeAll()
        chromeListsCacheable = false
    }

    private func chromeOwner(for app: NSRunningApplication) -> ChromeOwner {
        let pid = app.processIdentifier
        if let owner = chromeOwners[pid], !owner.app.isTerminated, owner.app == app { return owner }
        let owner = ChromeOwner(app)
        chromeOwners[pid] = owner
        return owner
    }

    // Skip these applications before asking AX for any windows.
    private let excludedBundles: Set<String> = [
        "com.apple.passwords", "com.apple.keychainaccess", "com.apple.securityagent",
        "com.1password.1password", "com.agilebits.onepassword7",
        "com.bitwarden.desktop", "org.keepassxc.keepassxc"
    ]

    private func canQueryWindows() -> Bool {
        guard AXIsProcessTrusted() else {
            timeoutStatus = nil
            return false
        }
        if timeoutStatus == nil {
            timeoutStatus = AXUIElementSetMessagingTimeout(systemWide, 0.35)
        }
        return true
    }

    private func isEligible(_ app: NSRunningApplication) -> Bool {
        app.activationPolicy == .regular && !app.isTerminated &&
            app.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
            !excludedBundles.contains(app.bundleIdentifier?.lowercased() ?? "")
    }

    func eligibleFrontmost(allowedPIDs: Set<pid_t>?) -> NSRunningApplication? {
        guard canQueryWindows(), let app = workspace.frontmostApplication,
              allowedPIDs?.contains(app.processIdentifier) != false, isEligible(app) else { return nil }
        return app
    }

    func focusedWindowID(allowedPIDs: Set<pid_t>? = nil) -> WindowID? {
        eligibleFrontmost(allowedPIDs: allowedPIDs).flatMap(focusedWindowID(of:))
    }

    func focusedWindowID(of app: NSRunningApplication) -> WindowID? {
        guard canQueryWindows(), isEligible(app) else { return nil }
        let pid = app.processIdentifier
        let owner = AXUIElementCreateApplication(pid)
        let focused = axElement(attribute(owner, kAXFocusedWindowAttribute))
        guard app.bundleIdentifier == chromeBundle else {
            return focused.flatMap { WindowID(pid: pid, element: $0) }
        }
        guard let reported = chromeKeyWindow(focused, owner: owner, pid: pid) else { return nil }
        if snapshotScope?.contains(pid) != false, chromeOwner(for: app).history.remember(reported) {
            // A manual visit to another Space can reveal a window without any
            // change in AXWindows. Include it on the next picker gesture.
            chromeListsCacheable = false
        }
        return visibleChromeWindow(over: reported, owner: owner) ?? reported
    }

    // An omnibox popup can have focus while its browser window remains main.
    // Use the same window policy for the gesture origin, tiles and commit check.
    private func chromeKeyWindow(_ focused: AXUIElement?, owner: AXUIElement, pid: pid_t) -> WindowID? {
        func candidate(_ element: AXUIElement?) -> WindowID? {
            guard let element, let id = WindowID(pid: pid, element: element), isChromeSwitchable(element) else { return nil }
            return id
        }
        if let focused = candidate(focused) { return focused }
        if let main = candidate(axElement(attribute(owner, kAXMainWindowAttribute))) { return main }
        // Some Chrome transitions expose only the focused control's window.
        // Read the relationship without asking for any of the control's data.
        guard let control = axElement(attribute(owner, kAXFocusedUIElementAttribute)),
              WindowID.isOwned(control, by: pid) else { return nil }
        return candidate(axElement(attribute(control, kAXWindowAttribute)))
    }

    private func isChromeSwitchable(_ window: AXUIElement) -> Bool {
        var report: [String: Any]?
        return windowKind(window, isChrome: true, report: &report).eligible
    }

    func isStandardChromeWindow(_ id: WindowID) -> Bool {
        attribute(id.element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
    }

    func isVisibleChromeWindow(_ id: WindowID) -> Bool {
        let owner = AXUIElementCreateApplication(id.pid)
        let probe = chromeCommitProbe(for: id, owner: owner)
        let hits = probe.points.map { chromeHitWindow(at: $0, owner: owner, pid: id.pid, known: probe.known) }
        return ChromeWindowOrder.commitVisibility(target: id, siblings: probe.siblings, hits: hits) == .selected
    }

    static func isChromeWindowSubrole(_ subrole: String?) -> Bool {
        subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole
    }

    // An invalid handle or a positive role change ends its lifetime. A timeout,
    // temporarily absent attribute or minimized state does not establish closure.
    private func stillOpenChromeWindow(_ id: WindowID) -> Bool {
        let role = readAttribute(id.element, kAXRoleAttribute)
        if role.status != .success { return role.status != .invalidUIElement }
        guard role.value as? String == kAXWindowRole else { return false }
        let subrole = readAttribute(id.element, kAXSubroleAttribute)
        if subrole.status != .success { return subrole.status != .invalidUIElement }
        return Self.isChromeWindowSubrole(subrole.value as? String)
    }

    private func frame(of window: AXUIElement) -> CGRect? {
        func geometry(_ name: String, type: AXValueType, into pointer: UnsafeMutableRawPointer) -> Bool {
            guard let value = attribute(window, name), CFGetTypeID(value) == AXValueGetTypeID() else { return false }
            return AXValueGetValue(value as! AXValue, type, pointer)
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard geometry(kAXPositionAttribute, type: .cgPoint, into: &origin),
              geometry(kAXSizeAttribute, type: .cgSize, into: &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func mayReadPreview(_ row: SwitchWindow) -> Bool {
        !Task.isCancelled && WindowPreviewConsent.allowsCapture && isEligible(row.owner) &&
            row.owner.processIdentifier == row.id.pid && WindowID.isOwned(row.id.element, by: row.id.pid)
    }

    // Parse a file URL without opening, resolving, or testing the path. Decode
    // only the last component, after checking the scheme and authority.
    nonisolated static func localDocumentName(_ value: Any?) -> String? {
        let text = (value as? URL)?.absoluteString ?? value as? String
        guard let text, let url = URLComponents(string: text),
              url.scheme?.lowercased() == "file", url.user == nil, url.password == nil, url.port == nil,
              url.host.map({ $0.isEmpty || $0.lowercased() == "localhost" }) ?? true,
              url.query == nil, url.fragment == nil, url.percentEncodedPath.hasPrefix("/"),
              !url.percentEncodedPath.hasPrefix("//"),
              !url.percentEncodedPath.hasSuffix("/"),
              let last = url.percentEncodedPath.split(separator: "/").last?.removingPercentEncoding,
              isFileName(last) else { return nil }
        return last
    }

    nonisolated private static func isFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") &&
            name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    nonisolated static func documentCaption(_ title: String) -> String? {
        if title.lowercased().hasPrefix("file:") { return localDocumentName(title) }
        if title.hasPrefix("/") {
            guard !title.hasSuffix("/"), let component = title.split(separator: "/").last else { return nil }
            let name = String(component)
            return isFileName(name) ? name : nil
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : title
    }

    func pickerTitle(for row: SwitchWindow) async -> String? {
        let id = row.id, owner = row.owner
        guard !Task.isCancelled, WindowTitleConsent.enabled, canQueryWindows(), isEligible(owner),
              owner.processIdentifier == id.pid, WindowID.isOwned(id.element, by: id.pid) else { return nil }
        let chrome = owner.bundleIdentifier == chromeBundle
        // AX reads can block when another app is busy. Keep key-up and the
        // picker dismissal on the main run loop while the lookup is in flight.
        let lookup = Task.detached { () -> String? in
            func read(_ attribute: String) -> CFTypeRef? {
                guard !Task.isCancelled, WindowTitleConsent.enabled, AXIsProcessTrusted(),
                      !owner.isTerminated, NSRunningApplication(processIdentifier: id.pid) == owner,
                      WindowID.isOwned(id.element, by: id.pid) else { return nil }
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(id.element, attribute as CFString, &value) == .success else { return nil }
                return value
            }
            guard read(kAXRoleAttribute) as? String == kAXWindowRole else { return nil }
            if !chrome, let file = Self.localDocumentName(read(kAXDocumentAttribute)) { return file }
            guard let title = read(kAXTitleAttribute) as? String else { return nil }
            return chrome ? title : Self.documentCaption(title)
        }
        let title = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
        guard !Task.isCancelled, WindowTitleConsent.enabled, AXIsProcessTrusted(), isEligible(owner) else { return nil }
        return title
    }

    func previewIdentity(for row: SwitchWindow) async -> (title: String, frame: CGRect)? {
        guard mayReadPreview(row) else { return nil }
        let pid = row.id.pid
        let owner = AXUIElementCreateApplication(pid)
        func ownedWindows() -> Set<WindowID>? {
            guard let elements = attribute(owner, kAXWindowsAttribute) as? [AnyObject] else { return nil }
            let ids = windowIDs(elements, pid: pid)
            return ids.count == elements.count && ids.contains(row.id) ? ids : nil
        }
        guard let windows = ownedWindows(), let title = attribute(row.id.element, kAXTitleAttribute) as? String,
              !title.isEmpty else { return nil }
        for other in windows where other != row.id {
            await Task.yield()
            guard mayReadPreview(row), let name = attribute(other.element, kAXTitleAttribute) as? String,
                  name != title else { return nil }
        }
        guard mayReadPreview(row), ownedWindows() == windows,
              attribute(row.id.element, kAXTitleAttribute) as? String == title,
              let bounds = frame(of: row.id.element), bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
              mayReadPreview(row) else { return nil }
        return (title, bounds)
    }

    // The application-scoped hit test follows window z-order. Read only
    // the containing window, never the hit control's title, role or value.
    private func chromeHitWindow(at point: CGPoint, owner: AXUIElement, pid: pid_t,
                                 known: Set<WindowID>) -> WindowID? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(owner, Float(point.x), Float(point.y), &hit) == .success,
              let hit, let direct = WindowID(pid: pid, element: hit) else { return nil }
        if known.contains(direct) { return direct }
        guard let window = axElement(attribute(hit, kAXWindowAttribute)),
              let containing = WindowID(pid: pid, element: window) else { return nil }
        return known.contains(containing) ? containing : nil
    }

    private struct ChromeCommitProbe {
        let known: Set<WindowID>
        let siblings: Set<WindowID>
        let points: [CGPoint]
    }

    private func chromeCommitProbe(for target: WindowID, owner: AXUIElement) -> ChromeCommitProbe {
        var siblings = Set<WindowID>()
        var frames: [CGRect] = []
        let list = attribute(owner, kAXWindowsAttribute) as? [AnyObject]
        let listed = list.map { windowIDs($0, pid: target.pid) } ?? chromeWindows[target.pid] ?? []
        let known = listed.union(chromeOwners[target.pid]?.history.ids ?? [])
        for sibling in known where sibling != target {
            guard attribute(sibling.element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  attribute(sibling.element, kAXMinimizedAttribute) as? Bool != true else { continue }
            siblings.insert(sibling)
            if let bounds = frame(of: sibling.element) { frames.append(bounds) }
        }
        let screens = NSScreen.screens
        let primaryTop = screens.first?.frame.maxY ?? 0
        let screensInAX = screens.map {
            CGRect(x: $0.frame.minX, y: primaryTop - $0.frame.maxY,
                   width: $0.frame.width, height: $0.frame.height)
        }
        let points = frame(of: target.element).map {
            ChromeWindowOrder.commitPoints(in: $0, siblings: frames, screens: screensInAX)
        } ?? []
        return ChromeCommitProbe(known: known.union([target]), siblings: siblings, points: points)
    }

    // A browser can report a key window underneath another ordinary window
    // during ordering or restoration. Only replace its report when the other
    // window visibly covers it. Side-by-side windows retain their actual key focus.
    private func visibleChromeWindow(over reported: WindowID, owner: AXUIElement) -> WindowID? {
        let listed: Set<WindowID>
        if let cached = chromeWindows[reported.pid], cached.contains(reported) {
            listed = cached
        } else if let list = attribute(owner, kAXWindowsAttribute) as? [AnyObject] {
            listed = windowIDs(list, pid: reported.pid)
        } else { listed = [] }
        let known = listed.union(chromeOwners[reported.pid]?.history.ids ?? [])
        guard known.count > 1, known.contains(reported),
              attribute(reported.element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              attribute(reported.element, kAXMinimizedAttribute) as? Bool != true,
              let bounds = frame(of: reported.element) else { return nil }
        let screens = NSScreen.screens
        guard let primary = screens.first else { return nil }
        let points = ChromeWindowOrder.probePoints(in: bounds).filter { point in
            let appKitPoint = CGPoint(x: point.x, y: primary.frame.maxY - point.y)
            return screens.contains { $0.frame.contains(appKitPoint) }
        }
        guard points.count >= 2 else { return nil }
        var hits: [WindowID?] = []
        for point in points {
            guard let id = chromeHitWindow(at: point, owner: owner, pid: reported.pid, known: known)
            else { return nil }
            hits.append(id)
        }
        if hits.allSatisfy({ $0 == reported }) { return reported }
        return ChromeWindowOrder.coveringWindow(reported: reported, frame: bounds, hits: hits) { sibling in
            guard self.attribute(sibling.element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  self.attribute(sibling.element, kAXMinimizedAttribute) as? Bool != true else { return nil }
            return self.frame(of: sibling.element)
        }
    }

    func display(for id: WindowID) -> NSScreen? {
        let screens = NSScreen.screens
        guard screens.count > 1, let primary = screens.first else { return screens.first }
        guard let bounds = frame(of: id.element) else { return nil }
        let frame = CGRect(x: bounds.minX, y: primary.frame.maxY - bounds.maxY,
                           width: bounds.width, height: bounds.height)
        func overlap(_ screen: NSScreen) -> CGFloat {
            let intersection = screen.frame.intersection(frame)
            return intersection.isEmpty ? 0 : intersection.width * intersection.height
        }
        return screens.filter { overlap($0) > 0 }.max { overlap($0) < overlap($1) }
    }

    // Detect a second window opening or closing even during a burst of shortcuts.
    // Comparing the AX window sets is cheap and ignores changes in front-to-back order.
    func chromeWindowListChanged() -> Bool {
        guard chromeListsCacheable else { return true }
        let candidates = snapshotScope?.compactMap { NSRunningApplication(processIdentifier: $0) }
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: chromeBundle)
        let pids = Set(candidates.filter { $0.bundleIdentifier == chromeBundle && isEligible($0) }.map(\.processIdentifier))
        guard pids == Set(chromeWindows.keys) else { return true }
        for pid in pids {
            let owner = AXUIElementCreateApplication(pid)
            guard let list = attribute(owner, kAXWindowsAttribute) as? [AnyObject],
                  windowIDs(list, pid: pid) == chromeWindows[pid] else { return true }
        }
        return false
    }

    private func windowIDs(_ list: [AnyObject], pid: pid_t) -> Set<WindowID> {
        Set(list.compactMap(axElement).compactMap { WindowID(pid: pid, element: $0) })
    }

    func snapshot(allowedPIDs: Set<pid_t>? = nil) async -> WindowSnapshot {
        let start = ProcessInfo.processInfo.systemUptime
        trialDiagnostics = [:]
        diagnosticPIDs.removeAll()
        if snapshotScope != allowedPIDs { resetChromeDiscovery() }
        snapshotScope = allowedPIDs
        chromeWindows.removeAll()
        chromeListsCacheable = true
        let trusted = canQueryWindows()
        let candidates: [NSRunningApplication]
        var workspaceMatches = Set<pid_t>()
        if let allowedPIDs {
            // The trial has already verified these PIDs and their executable bundles.
            // NSWorkspace's aggregate list is updated only on a common-mode run-loop turn.
            candidates = allowedPIDs.compactMap { NSRunningApplication(processIdentifier: $0) }
            workspaceMatches = Set(workspace.runningApplications.map(\.processIdentifier)).intersection(allowedPIDs)
            let fixtures = ["local.macproductivity.SwitchFixtureA", "local.macproductivity.SwitchFixtureB", "com.google.Chrome"]
            diagnosticPIDs = Set(candidates.filter { fixtures.contains($0.bundleIdentifier ?? "") }.map(\.processIdentifier))
            trialDiagnostics = ["trusted": trusted, "requestedPIDs": allowedPIDs.count,
                                "directCandidates": candidates.count, "workspaceMatches": workspaceMatches.count]
            if let timeoutStatus { trialDiagnostics["timeoutStatus"] = timeoutStatus.rawValue }
        } else {
            candidates = trusted ? workspace.runningApplications : []
        }
        guard trusted else {
            resetChromeDiscovery()
            return WindowSnapshot(windows: [], focused: nil)
        }
        let apps = candidates.filter(isEligible).sorted { lhs, rhs in
            let order = (lhs.localizedName ?? "").localizedStandardCompare(rhs.localizedName ?? "")
            return order == .orderedSame ? lhs.processIdentifier < rhs.processIdentifier : order == .orderedAscending
        }
        chromeOwners = chromeOwners.filter { pid, owner in
            !owner.app.isTerminated && allowedPIDs?.contains(pid) != false
        }
        var fixtureReports: [String: [String: Any]] = [:]
        for app in candidates where diagnosticPIDs.contains(app.processIdentifier) {
            fixtureReports[String(app.processIdentifier)] = [
                "policy": app.activationPolicy.rawValue, "regular": app.activationPolicy == .regular,
                "eligible": isEligible(app), "terminated": app.isTerminated,
                "inWorkspace": workspaceMatches.contains(app.processIdentifier)]
        }
        var windows: [SwitchWindow] = []
        var seen = Set<WindowID>()
        for app in apps {
            await Task.yield()
            if Task.isCancelled || !canQueryWindows() { return WindowSnapshot(windows: [], focused: nil) }
            let pid = app.processIdentifier
            let owner = AXUIElementCreateApplication(pid)
            let ownerStart = ProcessInfo.processInfo.systemUptime
            let before = windows.count
            let reportKey = String(pid)
            var report = fixtureReports[reportKey]
            var details: [[String: Any]] = []
            defer {
                if report != nil {
                    report?["admitted"] = windows.count - before
                    report?["elapsedMS"] = milliseconds(since: ownerStart)
                    report?["roleChecks"] = details
                    fixtureReports[reportKey] = report
                }
            }
            var result = readAttribute(owner, kAXWindowsAttribute)
            var list = result.value as? [AnyObject]
            report?["firstWindowsStatus"] = result.status.rawValue
            report?["firstListCount"] = list?.count ?? -1
            // Some owners need time to initialize AX when the first request arrives.
            // Known visible fixtures can also return an empty list while starting up.
            if result.status == .cannotComplete || (report != nil && result.status == .success && list?.isEmpty == true) {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if Task.isCancelled || !canQueryWindows() { return WindowSnapshot(windows: [], focused: nil) }
                let retryTimeout = AXUIElementSetMessagingTimeout(owner, 0.85)
                report?["retryTimeoutStatus"] = retryTimeout.rawValue
                result = readAttribute(owner, kAXWindowsAttribute)
                list = result.value as? [AnyObject]
            }
            report?["windowsStatus"] = result.status.rawValue
            report?["listCount"] = list?.count ?? -1
            let useAlternatives = (list?.isEmpty != false) &&
                [.success, .attributeUnsupported, .noValue, .notImplemented].contains(result.status)
            if app.bundleIdentifier == chromeBundle {
                if let list { chromeWindows[pid] = windowIDs(list, pid: pid) }
                if list == nil { chromeListsCacheable = false }
            }
            if useAlternatives {
                // Only inspect immediate children. A menu bar and other non-window
                // elements will fail the same role check used for AXWindows.
                let children = readAttribute(owner, kAXChildrenAttribute)
                list = children.value as? [AnyObject]
                report?["childrenStatus"] = children.status.rawValue
                report?["childrenCount"] = list?.count ?? -1
            }
            func consider(_ window: AXUIElement, source: String) -> Bool {
                guard let id = WindowID(pid: pid, element: window), !seen.contains(id) else { return false }
                var roleReport: [String: Any]? = report != nil && details.count < 8 ? ["source": source] : nil
                let metadata = windowKind(window, isChrome: app.bundleIdentifier == chromeBundle, report: &roleReport)
                if let roleReport { details.append(roleReport) }
                if metadata.eligible {
                    if seen.insert(id).inserted {
                        windows.append(SwitchWindow(id: id, appName: app.localizedName ?? "Application", owner: app))
                    }
                }
                return metadata.unresponsive
            }

            var consecutiveTimeouts = 0
            for (index, item) in (list ?? []).enumerated() {
                if index.isMultiple(of: 4) {
                    await Task.yield()
                    if Task.isCancelled || !canQueryWindows() { return WindowSnapshot(windows: [], focused: nil) }
                }
                guard let window = axElement(item) else {
                    if report != nil && details.count < 8 { details.append(["element": false]) }
                    continue
                }
                let timedOut = consider(window, source: useAlternatives ? "children" : "windows")
                consecutiveTimeouts = timedOut ? consecutiveTimeouts + 1 : 0
                if consecutiveTimeouts == 2 { break }
            }
            if app.bundleIdentifier == chromeBundle {
                // A successful list may contain only this Space's windows.
                // Public root relationships can expose additional window handles.
                if result.status != .cannotComplete {
                    if !useAlternatives, let children = attribute(owner, kAXChildrenAttribute) as? [AnyObject] {
                        for child in children {
                            if let element = axElement(child) { _ = consider(element, source: "children") }
                        }
                    }
                    let focused = axElement(attribute(owner, kAXFocusedWindowAttribute))
                    if let focused { _ = consider(focused, source: "focused") }
                    let main = axElement(attribute(owner, kAXMainWindowAttribute))
                    if let main { _ = consider(main, source: "main") }
                    let keyWindows = [focused, main].compactMap { $0 }.compactMap { WindowID(pid: pid, element: $0) }
                    if !keyWindows.contains(where: seen.contains),
                       let control = axElement(attribute(owner, kAXFocusedUIElementAttribute)),
                       WindowID.isOwned(control, by: pid),
                       let window = axElement(attribute(control, kAXWindowAttribute)) {
                        _ = consider(window, source: "focusedControlWindow")
                    }
                }
                let current = windows[before...].map(\.id)
                let retained = chromeOwner(for: app).history.retained(alongside: current) {
                    result.status == .cannotComplete || self.stillOpenChromeWindow($0)
                }
                for id in retained {
                    seen.insert(id)
                    windows.append(SwitchWindow(id: id, appName: app.localizedName ?? "Application", owner: app))
                }
                if !retained.isEmpty || !Set(current).isSubset(of: chromeWindows[pid] ?? []) {
                    // The raw AXWindows set can't reveal closure of an entry
                    // that was found through another relationship or Space.
                    chromeListsCacheable = false
                }
            } else if useAlternatives && windows.count == before {
                let focused = readAttribute(owner, kAXFocusedWindowAttribute)
                report?["fallbackFocusStatus"] = focused.status.rawValue
                if let window = axElement(focused.value) { _ = consider(window, source: "focused") }
            }
            if app.bundleIdentifier == chromeBundle && useAlternatives && windows.count > before {
                // AXWindows alone cannot detect changes for an owner that only
                // exposes its windows through AXChildren or AXFocusedWindow.
                chromeListsCacheable = false
            }
        }
        if allowedPIDs != nil {
            trialDiagnostics["eligibleOwners"] = apps.count
            trialDiagnostics["fixtures"] = fixtureReports
            trialDiagnostics["windowCount"] = windows.count
            trialDiagnostics["elapsedMS"] = milliseconds(since: start)
        }
        return WindowSnapshot(windows: windows, focused: focusedWindowID(allowedPIDs: allowedPIDs))
    }

    private func milliseconds(since start: TimeInterval) -> Int {
        Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }

    private func windowKind(_ window: AXUIElement, isChrome: Bool, report: inout [String: Any]?) -> (eligible: Bool, unresponsive: Bool) {
        var metadata: CFArray?
        let batch = AXUIElementCopyMultipleAttributeValues(window, windowAttributes, [], &metadata)
        let values = metadata as? [AnyObject]
        var role: String?
        var subrole: String?
        if batch == .success, let values, values.count == 2 {
            role = values[0] as? String
            subrole = values[1] as? String
        }
        report?["batchStatus"] = batch.rawValue
        report?["batchCount"] = values?.count ?? -1
        if role == nil || role == kAXUnknownRole {
            let single = readAttribute(window, kAXRoleAttribute)
            report?["singleRoleStatus"] = single.status.rawValue
            role = single.value as? String
            if single.status == .cannotComplete { return (false, true) }
        }
        report?["role"] = role == nil ? "missing" : (role == kAXWindowRole ? "window" : "other")
        guard role == kAXWindowRole else { return (false, false) }
        if subrole == nil {
            let single = readAttribute(window, kAXSubroleAttribute)
            report?["singleSubroleStatus"] = single.status.rawValue
            subrole = single.value as? String
        }
        report?["subrole"] = subrole.map { supportedSubroles.contains($0) ? $0 : "other" } ?? "missing"
        // Chrome also exports its address-bar dropdown as an AXUnknown window.
        let eligible = isChrome ? Self.isChromeWindowSubrole(subrole) : (subrole.map(supportedSubroles.contains) ?? true)
        return (eligible, false)
    }

    nonisolated static func permitsFocus<App: Equatable>(from origin: App, to target: App, frontmost: App?) -> Bool {
        guard let frontmost else { return false }
        return frontmost == origin || frontmost == target
    }

    func focus(_ window: SwitchWindow, whileAuthorized: () -> Bool = { true }) async -> Bool {
        let app = window.owner
        let target = window.id.element
        let owner = AXUIElementCreateApplication(window.id.pid)
        let isChrome = app.bundleIdentifier == chromeBundle
        guard let origin = workspace.frontmostApplication else { return false }
        func isFrontmost() -> Bool { workspace.frontmostApplication == app }
        func mayWrite() -> Bool {
            !Task.isCancelled && Self.permitsFocus(from: origin, to: app, frontmost: workspace.frontmostApplication) &&
                canQueryWindows() && isEligible(app) &&
                app.processIdentifier == window.id.pid && WindowID.isOwned(target, by: app.processIdentifier) &&
                whileAuthorized()
        }
        guard mayWrite(),
              attribute(target, kAXRoleAttribute) as? String == kAXWindowRole else { return false }
        if isChrome && !isChromeSwitchable(target) { return false }
        if app.isHidden && (!mayWrite() || !app.unhide()) { return false }
        if attribute(target, kAXMinimizedAttribute) as? Bool == true {
            guard mayWrite(), AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString,
                                               kCFBooleanFalse) == .success else { return false }
        } else if !isChrome, isFrontmost(), let focused = axElement(attribute(owner, kAXFocusedWindowAttribute)),
                  CFEqual(focused, target) {
            // Returning to the current window leaves its first responder intact.
            return true
        }

        // Entering a native full-screen Space can take longer than a local
        // window raise. A retained window can also be on another desktop.
        let mayChangeSpace = isChrome && (
            attribute(target, "AXFullScreen") as? Bool == true ||
            axElement(attribute(owner, kAXFocusedWindowAttribute)).flatMap {
                WindowID.isOwned($0, by: window.id.pid) ? attribute($0, "AXFullScreen") as? Bool : nil
            } == true ||
            chromeWindows[window.id.pid]?.contains(window.id) == false)
        let deadline = ContinuousClock.now + .seconds(mayChangeSpace ? 3 : 1)
        let retryInterval = Duration.milliseconds(mayChangeSpace ? 400 : 120)
        if !isFrontmost() {
            // Choose the destination first to avoid flashing another document.
            // Some apps restore their previous key window during activation.
            guard mayWrite() else { return false }
            _ = requestFocus(target, owner: owner)
            guard mayWrite() else { return false }
            let activated = AXUIElementSetAttributeValue(owner, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            guard activated == .success || (mayWrite() && app.activate(options: [])) else { return false }
            while !isFrontmost() {
                guard !Task.isCancelled, !app.isTerminated, ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        var attempts = 0
        var nextAttempt = ContinuousClock.now
        var matchedSince: ContinuousClock.Instant?
        var raised = false
        var chromeProbe: ChromeCommitProbe?
        if isChrome {
            // A key-window report can precede an actual change in the stacking
            // order. Always explicitly raise the chosen Chrome window on release.
            guard mayWrite(), isFrontmost() else { return false }
            raised = requestFocus(target, owner: owner)
            attempts = 1
            nextAttempt = .now + retryInterval
            chromeProbe = chromeCommitProbe(for: window.id, owner: owner)
        }
        repeat {
            guard !Task.isCancelled, !app.isTerminated, canQueryWindows() else { return false }
            if !isFrontmost() {
                guard mayChangeSpace else { return false }
                // Wait passively during the transition. Do not re-activate an
                // app or issue another raise while a different app is frontmost.
                matchedSince = nil
                try? await Task.sleep(for: .milliseconds(25))
                continue
            }
            let matches: Bool
            if isChrome {
                let key = axElement(attribute(owner, kAXFocusedWindowAttribute))
                if let probe = chromeProbe, chromeKeyWindow(key, owner: owner, pid: window.id.pid) == window.id {
                    let hits = probe.points.map {
                        chromeHitWindow(at: $0, owner: owner, pid: window.id.pid, known: probe.known)
                    }
                    matches = ChromeWindowOrder.commitVisibility(target: window.id, siblings: probe.siblings,
                                                                 hits: hits) == .selected
                } else { matches = false }
            } else { matches = matchesFocus(target, owner: owner, raised: raised) }
            if matches {
                // Chrome may restore its previous window after the first two
                // observations. Require stable visual and keyboard selection.
                if let since = matchedSince, since.duration(to: .now) >= .milliseconds(isChrome ? 125 : 25) {
                    return true
                }
                if matchedSince == nil { matchedSince = .now }
            } else { matchedSince = nil }
            if !matches && attempts < 3 && ContinuousClock.now >= nextAttempt {
                guard isFrontmost(), mayWrite() else { return false }
                // The target app is frontmost now. Reassert this exact window if
                // activation chose a sibling, or if an earlier raise was delayed.
                if isChrome {
                    // Some owners expose these additional setters. Use them
                    // only after a plain raise failed to select this sibling.
                    setIfWritable(owner, kAXMainWindowAttribute, target)
                    setIfWritable(target, kAXFocusedAttribute, kCFBooleanTrue)
                }
                raised = requestFocus(target, owner: owner) || raised
                if isChrome { chromeProbe = chromeCommitProbe(for: window.id, owner: owner) }
                attempts += 1
                nextAttempt = .now + retryInterval
            }
            try? await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return false
    }

    private func requestFocus(_ window: AXUIElement, owner: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(owner, kAXFocusedWindowAttribute as CFString, window)
        return AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success
    }

    private func setIfWritable(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) {
        var writable: DarwinBoolean = false
        let key = name as CFString
        if AXUIElementIsAttributeSettable(element, key, &writable) == .success, writable.boolValue {
            AXUIElementSetAttributeValue(element, key, value)
        }
    }

    private func matchesFocus(_ window: AXUIElement, owner: AXUIElement, raised: Bool) -> Bool {
        let focused = readAttribute(owner, kAXFocusedWindowAttribute)
        if let current = axElement(focused.value) { return CFEqual(current, window) }
        // A timeout or a temporary absence of a key window can occur between
        // activation and focus. A retry must observe the final window identity.
        let unsupported: Set<AXError> = [.attributeUnsupported, .notImplemented]
        guard unsupported.contains(focused.status) else { return false }
        let main = readAttribute(owner, kAXMainWindowAttribute)
        if let current = axElement(main.value) { return CFEqual(current, window) }
        guard unsupported.contains(main.status) else { return false }
        if let isMain = attribute(window, kAXMainAttribute) as? Bool { return isMain }

        // For owners with no focus attributes, an accepted AXRaise is sufficient
        // only if the requested element is their sole window.
        guard raised, let windows = attribute(owner, kAXWindowsAttribute) as? [AnyObject],
              windows.count == 1, let onlyWindow = axElement(windows[0]) else { return false }
        return CFEqual(onlyWindow, window)
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        readAttribute(element, name).value
    }

    private func readAttribute(_ element: AXUIElement, _ name: String) -> (status: AXError, value: CFTypeRef?) {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return (status, status == .success ? value : nil)
    }

    private func axElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
}
