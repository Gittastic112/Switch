#if SWITCH_LIVE_TESTS
import AppKit
import ApplicationServices
import Carbon
import Darwin

/// An explicitly launched, bounded experiment using two disposable fixture apps.
/// The release executable excludes this implementation.
@MainActor
final class FixtureTrial: LiveTrial {
    private enum Mode: String {
        case windows, chromeWindow, chromeWindows, chromePeer, chromeThreeWindows, chromeAddressThreeWindows, chromeFullscreen, chromeCold

        var threeChromeWindows: Bool { self == .chromeThreeWindows || self == .chromeAddressThreeWindows }
        var crossesSpaces: Bool { self == .chromeFullscreen || self == .chromeCold }

        var windowCount: Int {
            switch self {
            case .windows, .chromePeer, .chromeThreeWindows, .chromeAddressThreeWindows: return 3
            case .chromeWindow: return 1
            case .chromeWindows, .chromeFullscreen, .chromeCold: return 2
            }
        }
    }

    private struct Fixture: Decodable {
        let pid: pid_t
        let active: Bool
        let key: String?
        let sequence: Int
    }

    private let directory: Int32
    private let mode: Mode
    private var pids = Set<pid_t>()
    private var processes: [String: NSRunningApplication] = [:]
    private var finished = false
    private var expectingPress = false
    private var waitingForKeyboard = false
    private var callbacks = 0
    private var posted = 0
    private var sequence: [String] = []
    private var attempts: [[String: Any]] = []
    private var firstDiscovery: [String: Any]?
    private var latestDiscovery: [String: Any] = [:]
    private var observedBy = "fixture key window"
    private var chromeWindowTabs: [String: [String]] {
        if mode == .chromeWindow { return ["W1": ["A", "B", "C", "D", "E", "F"]] }
        var tabs = ["W1": ["A", "B"], "W2": ["C", "D"]]
        if mode.threeChromeWindows { tabs["W3"] = ["E", "F"] }
        return tabs
    }
    private var selectedBefore: [String: String] = [:]
    private var baselineSequence = 0
    private var selectionError: String?
    private var currentChromeObservation: [String: Any]?
    private var chromePID: pid_t?
    private var peerPID: pid_t?
    private var chromeWindowNumbers: [String: CGWindowID] = [:]
    private var enrolledAXWindows: [String: AXUIElement] = [:]
    private var fullscreenLabels = Set<String>()
    private var fullscreenChecks: [[String: Any]] = []
    private var coldFullscreenSnapshots: [[String: Any]] = []
    private var fullscreenBootstrap: [String: Any] = [:]
    private var coldScriptEvidence: [String: Any] = [:]
    private var scriptFixtureIDs: [String: Int32] = [:]
    private var highlightedChromeScriptID: () -> Int32? = { nil }
    private var discoveries = 0
    private var addressBarFocused = false
    private var stackChecks: [[String: Any]] = []
    private var windowObservations: [[String: Any]] = []
    private var optionTabRegistered: () -> Bool = { false }
    private var pickerState: () -> (visible: Bool, selectedIndex: Int?, itemCount: Int) = { (false, nil, 0) }
    private var highlightedWindow: () -> WindowID? = { nil }
    private var restartPicker: (() -> Void)?
    private var heldChecks: [[String: Any]] = []
    private var escapeDismissed = false
    private var automatic = false
    private var optionRelease: CGEvent?
    // A held test modifier must reach the same login-session state table that
    // the production picker samples when deciding whether to commit.
    private let eventSource: CGEventSource? = {
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.localEventsSuppressionInterval = 0
        return source
    }()
    private let clock = ContinuousClock()

    var eligiblePIDs: Set<pid_t>? {
        Set(processes.values.filter { pids.contains($0.processIdentifier) && !$0.isTerminated }.map(\.processIdentifier))
    }
    var usesChromeScripting: Bool { mode == .chromeCold }
    private var maxShortcutPresses: Int {
        if mode == .chromeFullscreen { return 6 }
        return mode.threeChromeWindows ? 8 : (mode.windowCount == 3 ? 7 : 2)
    }

    static func requested(arguments: [String]) -> FixtureTrial? {
        guard arguments.count == 2 else { return nil }
        let mode: Mode
        switch arguments[0] {
        case "--live-test": mode = .windows
        case "--chrome-live-test", "--chrome-window-live-test": mode = .chromeWindow
        case "--chrome-windows-live-test": mode = .chromeWindows
        case "--chrome-fullscreen-live-test": mode = .chromeFullscreen
        case "--chrome-cold-live-test": mode = .chromeCold
        case "--chrome-peer-live-test": mode = .chromePeer
        case "--chrome-three-windows-live-test": mode = .chromeThreeWindows
        case "--chrome-address-three-windows-live-test": mode = .chromeAddressThreeWindows
        default: return nil
        }
        let name = arguments[1]
        let prefix = "SwitchTrial-"
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
              name.lowercased() == (prefix + id.uuidString).lowercased() else { return nil }
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let parentFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { return nil }
        defer { close(parentFD) }
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
            close(fd)
            return nil
        }
        return FixtureTrial(directory: fd, mode: mode)
    }

    private init(directory: Int32, mode: Mode) {
        self.directory = directory
        self.mode = mode
    }
    deinit { close(directory) }

    func start(isOptionTab: @escaping () -> Bool, requestAccess: @escaping () -> Void,
               pickerState: @escaping () -> (visible: Bool, selectedIndex: Int?, itemCount: Int),
               highlightedWindow: @escaping () -> WindowID? = { nil }, restartPicker: @escaping () -> Void,
               highlightedChromeScriptID: @escaping () -> Int32? = { nil }) {
        optionTabRegistered = isOptionTab
        self.pickerState = pickerState
        self.highlightedWindow = highlightedWindow
        self.restartPicker = restartPicker
        self.highlightedChromeScriptID = highlightedChromeScriptID
        Task { @MainActor in
            guard isOptionTab() else { return end("failed", "Option + Tab is not registered.") }
            if !AXIsProcessTrusted() {
                report("waiting_accessibility", "Enable Accessibility for Switch.")
                requestAccess()
                let deadline = clock.now + .seconds(900)
                while !AXIsProcessTrusted() && clock.now < deadline { await pause(500) }
                guard AXIsProcessTrusted() else { return end("failed", "Accessibility approval timed out.") }
            }
            let instruction: String
            switch mode {
            case .windows: instruction = "Bring a trial window forward."
            case .chromeWindow: instruction = "Bring the isolated six-tab Chrome window forward."
            case .chromeWindows, .chromeFullscreen: instruction = "Bring either isolated two-tab Chrome window forward."
            case .chromeCold: instruction = "Leave one of the two existing full-screen disposable Chrome windows in front."
            case .chromeThreeWindows, .chromeAddressThreeWindows: instruction = "Bring one of the three isolated Chrome windows forward."
            case .chromePeer: instruction = "Bring the isolated native B1 window forward after both Chrome windows are ready."
            }
            report("waiting_fixtures", instruction)
            let deadline = clock.now + .seconds(300)
            while clock.now < deadline {
                let focused = readFocus()
                if let selectionError { return end("failed", selectionError) }
                let initial = focused ?? (mode == .chromeCold && chromePID.map({ eligiblePIDs == [$0] }) == true
                    ? lastFocusedFixturePageWindow() : nil)
                if let label = initial {
                    sequence = [label]
                    await exercise()
                    return
                }
                await pause(200)
            }
            end("failed", "A foreground trial window could not be verified.")
        }
    }

    /// Called exclusively from the actual registered Carbon shortcut handler.
    func receivedShortcut() -> Bool {
        guard !finished else { return false }
        guard expectingPress, fixtureIsFrontmost(), optionTabRegistered() else { return false }
        if waitingForKeyboard || mode != .windows {
            guard let label = readFocus(), label == sequence.last else { return false }
        }
        callbacks += 1
        expectingPress = false
        return true
    }

    func recordAttempt(windowCount: Int, outcome: String) {
        guard !finished, attempts.count < maxShortcutPresses else { return }
        attempts.append(["windows": windowCount, "outcome": outcome])
    }

    func recordDiscovery(_ evidence: [String: Any]) {
        guard !finished else { return }
        discoveries += 1
        if firstDiscovery == nil { firstDiscovery = evidence }
        latestDiscovery = evidence
    }

    private enum Gesture {
        case quick, heldForward, doubleStep, reverseAndCancel, warmAndCancel

        func indices(windowCount: Int) -> [Int] {
            switch self {
            case .quick, .heldForward, .warmAndCancel: return [windowCount > 1 ? 1 : 0]
            case .doubleStep: return [1, 2]
            case .reverseAndCancel: return [1, 0, 1]
            }
        }
    }

    private func exercise() async {
        automatic = CGPreflightPostEventAccess()
        let gestures: [Gesture]
        switch mode {
        case .chromeFullscreen: return await exerciseFullscreen()
        case .chromeCold: return await exerciseColdChrome()
        case .windows: gestures = [.quick, .quick, .doubleStep, .reverseAndCancel]
        case .chromePeer: gestures = [.heldForward, .quick, .doubleStep, .reverseAndCancel]
        case .chromeThreeWindows, .chromeAddressThreeWindows: gestures = [.doubleStep, .quick, .doubleStep, .reverseAndCancel]
        case .chromeWindow, .chromeWindows: gestures = [.heldForward, .quick]
        }
        if mode.threeChromeWindows {
            guard await prepareOverlappingFixtureWindows() else {
                return end("failed", "Could not give each disposable Chrome window a distinct, overlapping frame.")
            }
            guard readFocus() == sequence.last else { return end("failed", "Fixture focus changed while preparing the window layout.") }
        }
        if let currentChromeObservation {
            guard let original = sequence.last, checkStack(expected: original, phase: "baseline") else {
                return end("failed", "The starting window stacking order could not be verified.")
            }
            windowObservations.append(currentChromeObservation)
        }
        if mode == .chromeAddressThreeWindows {
            guard await focusFixtureAddressBar() else {
                return end("failed", "Could not verify native address-field focus in the disposable Chrome window.")
            }
        }
        for gesture in gestures {
            guard await perform(gesture) else { return }
            await pause(250)
            guard let observed = readFocus(), observed == sequence.last, selectionError == nil else {
                return end("failed", selectionError ?? "The settled fixture focus differed from the committed target.")
            }
            if let currentChromeObservation, let expected = sequence.last {
                guard checkStack(expected: expected, phase: "settled250ms") else {
                    return end("failed", "The focused fixture window was not the uppermost fixture window after release.")
                }
                windowObservations.append(currentChromeObservation)
                await pause(750)
                guard readFocus() == expected, checkStack(expected: expected, phase: "settled1s") else {
                    return end("failed", "The chosen fixture window lost focus or slipped behind a sibling within one second.")
                }
            }
        }
        let acceptedExpectedWindows = attempts.allSatisfy {
            $0["outcome"] as? String == "accepted" && $0["windows"] as? Int == mode.windowCount
        }
        guard callbacks == maxShortcutPresses, acceptedExpectedWindows, sequence.count >= 3,
              sequence[2] == sequence[0] else {
            return end("failed", "The shortcut callbacks, focus commits or returned window differed from expectations.")
        }
        if mode.threeChromeWindows {
            let passed = Set(sequence) == Set(chromeWindowTabs.keys) && attempts.count == 3 &&
                heldChecks.count == 7 && escapeDismissed
            return end(passed ? "passed" : "failed", passed
                ? "Held selection raised each overlapping Chrome window to the front, including two nonadjacent selections."
                : "Could not verify all three overlapping Chrome windows and held selections.")
        }
        if mode == .chromePeer {
            let passed = attempts.count == 3 && sequence.first == "B1" &&
                Set(sequence) == ["W1", "W2", "B1"] && heldChecks.count == 6 && escapeDismissed
            return end(passed ? "passed" : "failed", passed
                ? "Two releases from native B1 reached different Chrome windows. The picker dismissed and both original tabs stayed selected."
                : "Could not confirm both cross-app releases, picker dismissal and retained Chrome selections.")
        }
        if mode != .windows {
            guard attempts.count == 2, Set(sequence) == Set(chromeWindowTabs.keys),
                  heldChecks.count == 1, windowObservations.count == 3 else {
                return end("failed", "Could not confirm the Chrome window count and original tab selections.")
            }
            let detail = mode == .chromeWindow
                ? "One real Chrome window with six loaded tabs produced one picker tile and retained its selected tab."
                : "Two real Chrome windows produced two picker tiles and alternated without changing either selected tab."
            return end("passed", detail)
        }
        let expected: Set<String> = ["A1", "A2", "B1"]
        let passed = Set(sequence) == expected && heldChecks.count == 5 && escapeDismissed
        end(passed ? "passed" : "failed", passed
            ? "Quick toggle, held forward and reverse selection, release to switch, and Escape to cancel passed."
            : "The picker did not visit all three targets with the expected hold and cancel behavior.")
    }

    private func fail(_ reason: String) -> Bool {
        end("failed", selectionError ?? reason)
        return false
    }

    private func perform(_ gesture: Gesture) async -> Bool {
        guard let original = sequence.last, AXIsProcessTrusted(), optionTabRegistered(),
              readFocus() == original else { return fail("The initial trial window or tab could not be confirmed.") }
        defer { releaseOption() }
        if automatic && !holdOption() { automatic = false }
        let originalAttempts = attempts.count
        var intendedFixtureWindow: String?
        for (index, highlight) in gesture.indices(windowCount: mode.windowCount).enumerated() {
            let backward = gesture == .reverseAndCancel && index == 1
            let nextCallback = callbacks + 1
            expectingPress = true
            waitingForKeyboard = !automatic
            if automatic {
                report("sampling", gesture == .quick ? "Testing a quick Option + Tab gesture." : "Testing picker navigation with Option held.")
                guard sendPickerKey(backward ? .reverse : .forward) else {
                    return fail("The fixed fixture keystroke could not be sent.")
                }
                if gesture == .quick { releaseOption() }
                if !(await waitForCallback(nextCallback, seconds: 3)) {
                    releaseOption()
                    guard index == 0, callbacks == nextCallback - 1, readFocus() == original else {
                        return fail("The held shortcut was not delivered.")
                    }
                    automatic = false
                    waitingForKeyboard = true
                }
            }
            if !automatic {
                let detail: String
                if gesture == .quick { detail = "Tap and release Option + Tab once." }
                else if index == 0 { detail = "Hold Option and tap Tab once. Keep Option held." }
                else { detail = backward ? "Keep Option held and tap Shift + Tab once." : "Keep Option held and tap Tab once." }
                report("manual_input", detail)
                guard await waitForCallback(nextCallback, seconds: 120) else { return fail("The requested shortcut was not delivered.") }
            }
            if gesture != .quick {
                guard await verifyHeld(original, index: highlight) else {
                    return fail("The picker did not show the expected highlight while the original target kept focus.")
                }
                intendedFixtureWindow = heldChecks.last?["highlightedFixtureWindow"] as? String
            }
        }
        if gesture == .reverseAndCancel || gesture == .warmAndCancel {
            if automatic {
                guard sendPickerKey(.escape) else { return fail("Could not send Escape to the fixture picker.") }
            } else {
                report("manual_input", "With Option still held, press Escape to dismiss the picker, then release Option.")
            }
            let deadline = clock.now + .seconds(automatic ? 3 : 120)
            while pickerState().visible && clock.now < deadline {
                guard fixtureIsFrontmost(), readFocus() == original else { return fail("Focus changed during Escape cancellation.") }
                await pause(20)
            }
            releaseOption()
            await pause(300)
            guard !pickerState().visible, readFocus() == original, attempts.count == originalAttempts else {
                return fail("Escape did not dismiss the picker without committing a target.")
            }
            escapeDismissed = true
            return true
        }
        if gesture == .doubleStep || gesture == .heldForward {
            if !automatic { report("manual_input", "Release Option to focus the highlighted target.") }
            releaseOption()
        }
        let deadline = clock.now + .seconds(automatic ? (mode.crossesSpaces ? 10 : 5) : 120)
        while clock.now < deadline {
            if !fixtureIsFrontmost() {
                if !mode.crossesSpaces { return fail("Focus left the fixture apps.") }
                await pause(50)
                continue
            }
            let current = readFocus()
            if let selectionError { return fail(selectionError) }
            // Reselecting the only window is a successful no-op. Wait for the
            // real commit so an ignored shortcut cannot satisfy this assertion.
            let committed = attempts.count == originalAttempts + 1
            if let current, (mode == .chromeWindow ? current == original : current != original),
               committed, !pickerState().visible {
                if let intendedFixtureWindow, current != intendedFixtureWindow {
                    return fail("The highlighted tile was " + intendedFixtureWindow + " but release activated " + current + ".")
                }
                sequence.append(current)
                return true
            }
            await pause(30)
        }
        if mode == .chromeFullscreen, let intendedFixtureWindow {
            recordFullscreen(phase: "releaseTimeout", expected: intendedFixtureWindow)
        }
        if mode == .chromeCold, let intendedFixtureWindow {
            coldScriptEvidence["releaseTimeout"] = coldPhysicalReceipt(expected: intendedFixtureWindow)
        }
        return fail("Releasing Option did not commit the expected fixture window.")
    }

    private func waitForCallback(_ count: Int, seconds: Int) async -> Bool {
        let deadline = clock.now + .seconds(seconds)
        while callbacks < count && clock.now < deadline {
            if automatic && !fixtureIsFrontmost() { return false }
            await pause(20)
        }
        return callbacks == count
    }

    private func verifyHeld(_ original: String, index: Int) async -> Bool {
        var lastVisibleCount: Int?
        let deadline = clock.now + .seconds(4)
        while clock.now < deadline {
            guard fixtureIsFrontmost(), readFocus() == original else { return false }
            let state = pickerState()
            if state.visible { lastVisibleCount = state.itemCount }
            if state.visible && state.selectedIndex == index && state.itemCount == mode.windowCount {
                guard mode == .windows || checkStack(expected: original, phase: "held") else { return false }
                var check: [String: Any] = ["focus": original, "highlight": index, "pickerTiles": state.itemCount]
                if mode == .chromeCold {
                    let script = highlightedChromeScriptID()
                    guard let other = scriptFixtureIDs.keys.first(where: { $0 != original }),
                          let expected = scriptFixtureIDs[other], script == expected else {
                        coldScriptEvidence["mismatchedHighlight"] = script as Any? ?? NSNull()
                        selectionError = "The highlighted tile did not have the other enrolled Chrome scripting ID."
                        return false
                    }
                    check["highlightedFixtureWindow"] = other
                    check["highlightedChromeScriptID"] = expected
                }
                if mode == .chromeFullscreen {
                    guard let chosen = highlightedWindow(), chosen.pid == chromePID,
                          let label = enrolledLabel(chosen.element), label != original else {
                        selectionError = "The highlighted tile did not match the other enrolled Chrome window."
                        return false
                    }
                    check["highlightedFixtureWindow"] = label
                }
                if mode.threeChromeWindows {
                    guard let chosen = highlightedWindow(), chosen.pid == chromePID, let frame = axFrame(chosen.element),
                          let snapshot = stackSnapshot() else { await pause(25); continue }
                    let matching = snapshot.frames.filter { nearFrame(frame, $0.value) }
                    guard matching.count == 1, let label = matching.first?.key else {
                        selectionError = "The highlighted tile could not be matched to one unique disposable window frame."
                        return false
                    }
                    check["highlightedFixtureWindow"] = label
                }
                heldChecks.append(check)
                return true
            }
            await pause(20)
        }
        if let count = lastVisibleCount, count != mode.windowCount {
            selectionError = "The picker displayed " + String(count) + " tiles instead of " + String(mode.windowCount) + "."
        }
        return false
    }

    private func pause(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    private func fixtureIsFrontmost() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return pids.contains(front.processIdentifier) && processes.values.contains { $0 == front && !$0.isTerminated }
    }

    private func readFocus() -> String? {
        if mode != .windows { return readChromeFocus() }
        guard let a = readFixture("A"), let b = readFixture("B"), a.pid != b.pid,
              a.active != b.active,
              let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let active = a.active ? a : b
        guard active.pid == front, let key = active.key,
              (a.active ? ["A1", "A2"].contains(key) : key == "B1") else { return nil }
        pids = [a.pid, b.pid]
        return key
    }

    private func readFixture(_ name: String) -> Fixture? {
        guard let data = readRecord(name + ".json") else { return nil }
        let expectedBundle = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("live-fixtures/SwitchFixture" + name + ".app").standardizedFileURL
        guard let state = try? JSONDecoder().decode(Fixture.self, from: data),
              state.pid > 0, let app = NSRunningApplication(processIdentifier: state.pid),
              !app.isTerminated, processes[name].map({ $0 == app && !$0.isTerminated }) ?? true,
              app.bundleURL?.standardizedFileURL.path == expectedBundle.path,
              app.bundleIdentifier == "local.macproductivity.SwitchFixture" + name else { return nil }
        processes[name] = app
        return state
    }

    private func readRecord(_ name: String, maxBytes: off_t = 4096) -> Data? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              (1...maxBytes).contains(info.st_size) else { return nil }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        return count == data.count ? data : nil
    }

    private struct ChromeFixture: Decodable {
        let pid: pid_t
        let mode: String?
        let windows: [String: [String]]?
        let windowNumbers: [String: CGWindowID]?
    }

    private struct VisibleTab: Decodable {
        let pid: pid_t
        let label: String?
        let ready: Bool
        let window: String?
        let sequence: Int?
    }

    private struct ChromeEvent: Decodable {
        let sequence: Int
        let label: String
        let window: String
        let visible: Bool
        let focused: Bool
        let event: String
    }

    private func lastFocusedFixturePageWindow() -> String? {
        guard let data = readRecord("chrome-tab-events.jsonl", maxBytes: 262_144) else { return nil }
        for line in data.split(separator: 0x0A).reversed() {
            guard let row = try? JSONDecoder().decode(ChromeEvent.self, from: line),
                  chromeWindowTabs[row.window]?.contains(row.label) == true else { return nil }
            if row.visible && row.focused && row.event != "blur" { return row.window }
        }
        return nil
    }

    private func readChromeFocus() -> String? {
        guard let record = readRecord("chrome-fixture.json"),
              let fixture = try? JSONDecoder().decode(ChromeFixture.self, from: record),
              fixture.pid > 0, let browser = NSRunningApplication(processIdentifier: fixture.pid),
              browser.bundleIdentifier == "com.google.Chrome", !browser.isTerminated,
              browser.bundleURL?.standardizedFileURL.path == "/Applications/Google Chrome.app",
              let front = NSWorkspace.shared.frontmostApplication else { return nil }

        // Bind the trial to the owner of this disposable profile, even when the
        // user's everyday Chrome is also running with the same bundle identifier.
        let profile = openat(directory, "profile", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard profile >= 0 else { return nil }
        defer { close(profile) }
        var lock = [CChar](repeating: 0, count: 1024)
        let length = readlinkat(profile, "SingletonLock", &lock, lock.count - 1)
        guard length > 0, length < lock.count - 1,
              String(cString: lock).hasSuffix("-" + String(fixture.pid)) else { return nil }
        if let attested = processes["chrome"] {
            guard attested == browser, !attested.isTerminated else { return nil }
        } else {
            guard ChromeScriptWindows.isTrustedBrowser(pid: fixture.pid),
                  FixtureProcess.usesProfile(pid: fixture.pid, directory: profile),
                  !browser.isTerminated else {
                selectionError = "Could not verify the running browser's signature and exact disposable user-data directory."
                return nil
            }
            processes["chrome"] = browser
        }
        guard let current = readRecord("chrome-active.json"),
              let visible = try? JSONDecoder().decode(VisibleTab.self, from: current),
              visible.ready, visible.pid == fixture.pid,
              let index = visible.sequence, index > 0 else { return nil }
        let expectedMode = mode.threeChromeWindows ? "three-windows" : (mode == .chromeWindow ? "one-window" : "two-windows")
        guard fixture.mode == expectedMode, fixture.windows == chromeWindowTabs,
              let numbers = fixture.windowNumbers, Set(numbers.keys) == Set(chromeWindowTabs.keys),
              Set(numbers.values).count == numbers.count, !numbers.values.contains(kCGNullWindowID) else { return nil }
        if let chromePID, chromePID != fixture.pid || chromeWindowNumbers != numbers { return nil }
        chromePID = fixture.pid
        chromeWindowNumbers = numbers

        if mode == .chromePeer {
            guard let peer = readFixture("B"), peer.pid != fixture.pid else { return nil }
            pids = [fixture.pid, peer.pid]
            peerPID = peer.pid
            if front.processIdentifier == peer.pid {
                guard peer.active, peer.key == "B1" else { return nil }
                let observed = verifiedChromeWindow("B1", label: nil, through: index)
                if observed != nil { currentChromeObservation?["peerSequence"] = peer.sequence }
                return observed
            }
            // Starting on the peer makes both outbound selections cross-app.
            guard !sequence.isEmpty else { return nil }
        } else { pids = [fixture.pid] }
        guard front.processIdentifier == fixture.pid else { return nil }
        // Chrome can keep focus in its native address field when returning to a window.
        // Only this explicit fixture mode accepts a blurred document as the starting state.
        if mode == .chromeAddressThreeWindows, addressBarFocused, visible.label == nil,
           let stacked = stackSnapshot()?.order.first {
            return verifiedChromeWindow(stacked, label: nil, through: index)
        }
        guard let window = visible.window,
              let label = visible.label, chromeWindowTabs[window]?.contains(label) == true else { return nil }
        return verifiedChromeWindow(window, label: label, through: index)
    }

    private func verifiedChromeWindow(_ window: String, label: String?, through index: Int) -> String? {
        guard let journal = readRecord("chrome-tab-events.jsonl", maxBytes: 262_144) else { return nil }
        var lastIndex = 0
        var focused: String?
        var selected: [String: String] = [:]
        let decoder = JSONDecoder()
        for line in journal.split(separator: 0x0A) {
            guard let row = try? decoder.decode(ChromeEvent.self, from: line),
                  row.sequence == lastIndex + 1, chromeWindowTabs[row.window]?.contains(row.label) == true else { return nil }
            lastIndex = row.sequence
            // Occluding a whole window may hide its selected page. The last
            // positively visible page in each window remains the selection.
            if row.visible && row.event != "blur" {
                selected[row.window] = row.label
                if baselineSequence > 0 && row.sequence > baselineSequence && selectedBefore[row.window] != row.label {
                    selectionError = "The selected tab changed in isolated Chrome window " + row.window + "."
                    return nil
                }
            }
            if row.visible && row.focused && row.event != "blur" { focused = row.label }
            else if !row.focused && focused == row.label { focused = nil }
            if lastIndex == index { break }
        }
        guard lastIndex == index, selected.count == chromeWindowTabs.count else { return nil }
        if let label {
            guard focused == label, selected[window] == label else { return nil }
        } else if !(mode == .chromePeer && window == "B1") {
            guard mode == .chromeAddressThreeWindows, addressBarFocused, focused == nil else { return nil }
        }
        if baselineSequence == 0 {
            baselineSequence = index
            selectedBefore = selected
            observedBy = mode == .chromePeer ? "native fixture key window, Chrome page focus and visibility"
                                            : "fixture document focus and per-window page visibility"
        }
        currentChromeObservation = ["sequence": index, "window": window, "focusedTab": label as Any? ?? NSNull(), "selected": selected]
        return window
    }

    /// WindowServer lists visible windows front-to-back. Compare the independently
    /// enrolled window numbers, even when Chrome reports a different focused page.
    private func stackSnapshot() -> (order: [String], frames: [String: CGRect])? {
        guard let chromePID, eligiblePIDs?.contains(chromePID) == true else { return nil }
        let rows: [[String: Any]]
        if mode == .chromeCold || !fullscreenLabels.isEmpty {
            // Only one enrolled window is supposed to appear on this Space.
            // No ordering between simultaneous windows is needed for this assertion.
            rows = chromeWindowNumbers.values.flatMap { number -> [[String: Any]] in
                let matching = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]] ?? []
                return matching.filter { $0[kCGWindowIsOnscreen as String] as? Bool == true }
            }
        } else {
            guard let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                            kCGNullWindowID) as? [[String: Any]] else { return nil }
            rows = visible
        }
        let labels = Dictionary(uniqueKeysWithValues: chromeWindowNumbers.map { ($0.value, $0.key) })
        var order: [String] = []
        var frames: [String: CGRect] = [:]
        for row in rows {
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  pid == chromePID || pid == peerPID,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let number = row[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.width >= 280, frame.height >= 120 else { continue }
            let label = pid == chromePID ? labels[number] : "B1"
            if let label {
                order.append(label)
                frames[label] = frame
            }
        }
        return (order, frames)
    }

    private func checkStack(expected: String, phase: String) -> Bool {
        guard let (order, frames) = stackSnapshot() else { return false }
        var sample: [String: Any] = ["expected": expected, "phase": phase, "order": order]
        if !fullscreenLabels.isEmpty || mode == .chromeCold {
            let matches = order == [expected]
            sample["visibleEnrolledNumbers"] = order.compactMap { chromeWindowNumbers[$0] }
            sample["matched"] = matches
            stackChecks.append(sample)
            return matches
        }
        let chromeFrames = chromeWindowNumbers.keys.compactMap { frames[$0] }
        var minimumOverlap = 1.0
        for (index, first) in chromeFrames.enumerated() {
            for second in chromeFrames.dropFirst(index + 1) {
                let shared = first.intersection(second)
                let fraction = shared.isEmpty ? 0 : shared.width * shared.height /
                    min(first.width * first.height, second.width * second.height)
                minimumOverlap = min(minimumOverlap, fraction)
            }
        }
        if chromeFrames.count > 1 { sample["chromeOverlapPercent"] = Int(minimumOverlap * 100) }
        let matches = order.count == mode.windowCount && Set(order).count == order.count &&
            order.first == expected && minimumOverlap >= 0.2
        sample["matched"] = matches
        stackChecks.append(sample)
        return matches
    }

    private func nearFrame(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 2 && abs(lhs.minY - rhs.minY) <= 2 &&
            abs(lhs.width - rhs.width) <= 2 && abs(lhs.height - rhs.height) <= 2
    }

    private func axFrame(_ window: AXUIElement) -> CGRect? {
        func read(_ key: String, type: AXValueType, into pointer: UnsafeMutableRawPointer) -> Bool {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, key as CFString, &result) == .success, let result,
                  CFGetTypeID(result) == AXValueGetTypeID() else { return false }
            return AXValueGetValue(result as! AXValue, type, pointer)
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard read(kAXPositionAttribute, type: .cgPoint, into: &point),
              read(kAXSizeAttribute, type: .cgSize, into: &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func prepareOverlappingFixtureWindows() async -> Bool {
        guard mode.threeChromeWindows || mode == .chromeFullscreen, let pid = chromePID, pids == [pid], fixtureIsFrontmost(),
              let snapshot = stackSnapshot(), snapshot.frames.count == mode.windowCount else { return false }
        let frames = Array(snapshot.frames.values)
        func distinguishable(_ candidates: [CGRect]) -> Bool {
            guard candidates.count == mode.windowCount else { return false }
            for (i, first) in candidates.enumerated() {
                for second in candidates.dropFirst(i + 1) {
                    let shared = first.intersection(second)
                    if nearFrame(first, second) || shared.isEmpty ||
                        shared.width * shared.height < 0.20 * min(first.width * first.height, second.width * second.height) {
                        return false
                    }
                }
            }
            return true
        }
        if distinguishable(frames) { return true }
        // Chromium can ignore later --window-position values forwarded to a running
        // profile. Give only this attested, disposable process fixed offsets.
        let owner = AXUIElementCreateApplication(pid)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(owner, kAXWindowsAttribute as CFString, &result) == .success,
              let elements = result as? [AXUIElement], elements.count == mode.windowCount, let anchor = frames.first else { return false }
        for (i, element) in elements.enumerated() {
            guard axFrame(element) != nil else { return false }
            var origin = CGPoint(x: anchor.minX + CGFloat(i * 41), y: anchor.minY + CGFloat(i * 23))
            guard let value = AXValueCreate(.cgPoint, &origin),
                  AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success else { return false }
        }
        let deadline = clock.now + .seconds(1)
        while clock.now < deadline {
            if let latest = stackSnapshot(), distinguishable(Array(latest.frames.values)) { return true }
            await pause(30)
        }
        return false
    }

    private func enrolledLabel(_ element: AXUIElement) -> String? {
        enrolledAXWindows.first { CFEqual($0.value, element) }?.key
    }

    private func rawFixtureWindows(_ pid: pid_t) -> (AXError, [AXUIElement]) {
        var result: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &result)
        return (status, result as? [AXUIElement] ?? [])
    }

    private func focusedFixtureAXWindow(_ pid: pid_t) -> AXUIElement? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString,
                                            &result) == .success, let result,
              CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }

    private func focusedEnrolledLabel(_ pid: pid_t) -> String? {
        focusedFixtureAXWindow(pid).flatMap(enrolledLabel)
    }

    private func fullscreenFlag(_ window: AXUIElement) -> Bool? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &result) == .success else { return nil }
        return result as? Bool
    }

    private func enrollFullscreenWindows() async -> Bool {
        guard let pid = chromePID, pids == [pid], await prepareOverlappingFixtureWindows(),
              let snapshot = stackSnapshot(), snapshot.frames.count == 2 else { return false }
        let (status, windows) = rawFixtureWindows(pid)
        guard status == .success else { return false }
        for (label, frame) in snapshot.frames {
            let matches = windows.filter { element in
                guard let bounds = axFrame(element), nearFrame(bounds, frame) else { return false }
                var subrole: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success &&
                    subrole as? String == kAXStandardWindowSubrole
            }
            guard matches.count == 1, let window = matches.first, fullscreenFlag(window) == false else { return false }
            enrolledAXWindows[label] = window
        }
        guard let original = sequence.last else { return false }
        return enrolledAXWindows.count == 2 && readFocus() == original && focusedEnrolledLabel(pid) == original &&
            checkStack(expected: original, phase: "beforeFullscreen")
    }

    // Compare the raw AXWindows result with the two known handles. It is a
    // fresh OS query, independent of any cached entries in the production picker.
    private func recordFullscreen(phase: String, expected: String, setStatus: AXError? = nil) {
        guard let pid = chromePID else { return }
        let (status, windows) = rawFixtureWindows(pid)
        let stack = stackSnapshot()?.order ?? []
        var row: [String: Any] = [
            "phase": phase, "expected": expected, "rawAXStatus": status.rawValue,
            "rawAXCount": windows.count, "rawEnrolledLabels": windows.compactMap(enrolledLabel).sorted(),
            "enrolledWindowNumbers": chromeWindowNumbers,
            "visibleEnrolledNumbers": stack.compactMap { chromeWindowNumbers[$0] },
            "fixtureFrontmost": fixtureIsFrontmost(), "visibleEnrolledLabels": stack,
            "nativeFocusedWindow": focusedEnrolledLabel(pid) as Any? ?? NSNull(),
            "focusedHandleAvailable": focusedFixtureAXWindow(pid) != nil,
            "nativeFullscreen": enrolledAXWindows.mapValues { fullscreenFlag($0) as Any? ?? NSNull() }
        ]
        if let setStatus { row["setFullScreenStatus"] = setStatus.rawValue }
        fullscreenChecks.append(row)
    }

    private func recordColdFullscreenSnapshot(_ expected: String) async {
        guard let pid = chromePID, pids == [pid] else { return }
        let fresh = WindowAccess()
        let snapshot = await fresh.snapshot(allowedPIDs: [pid])
        coldFullscreenSnapshots.append([
            "foreground": expected, "fullscreenWindows": fullscreenLabels.sorted(),
            "count": snapshot.windows.count, "matchedEnrolledLabels": snapshot.windows.compactMap { enrolledLabel($0.id.element) },
            "freshDiscovery": fresh.trialDiagnostics
        ])
    }

    private func enterFixtureFullscreen(_ expected: String) async -> Bool {
        guard let pid = chromePID, pids == [pid], let window = enrolledAXWindows[expected],
              !fullscreenLabels.contains(expected), readFocus() == expected, fixtureIsFrontmost(),
              focusedEnrolledLabel(pid) == expected, stackSnapshot()?.order.first == expected,
              fullscreenFlag(window) == false else { return fail("Could not attest the ordinary foreground fixture window before entering native full screen.") }
        let status = AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanTrue)
        recordFullscreen(phase: "requestNativeFullscreen", expected: expected, setStatus: status)
        guard status == .success else {
            return fail("Chrome declined AXFullScreen on " + expected + " with AX status " + String(status.rawValue) + ".")
        }
        fullscreenLabels.insert(expected)
        guard await settleFullscreen(expected, phase: "enteredNativeFullscreen") else { return false }
        await recordColdFullscreenSnapshot(expected)
        return true
    }

    private func settleFullscreen(_ expected: String, phase: String) async -> Bool {
        guard let pid = chromePID, let window = enrolledAXWindows[expected] else { return fail("Missing enrolled fixture window.") }
        let deadline = clock.now + .seconds(10)
        var consistentSince: ContinuousClock.Instant?
        while clock.now < deadline {
            // Chromium can create a new accessibility handle for the same NSWindow
            // when entering a Space. Rebind only when Chrome page, CG window
            // number, foreground process and native focused window agree.
            if phase == "enteredNativeFullscreen", fixtureIsFrontmost(), readFocus() == expected,
               let knownFrame = stackSnapshot()?.frames[expected], let current = focusedFixtureAXWindow(pid),
               enrolledLabel(current) == nil, fullscreenFlag(current) == true,
               let currentFrame = axFrame(current), nearFrame(knownFrame, currentFrame) {
                recordFullscreen(phase: "replacedAXHandle", expected: expected)
                enrolledAXWindows[expected] = current
            }
            let matches = fixtureIsFrontmost() && stackSnapshot()?.order == [expected] &&
                focusedEnrolledLabel(pid) == expected && fullscreenFlag(enrolledAXWindows[expected] ?? window) == fullscreenLabels.contains(expected) &&
                readFocus() == expected
            if let selectionError { return fail(selectionError) }
            if matches {
                if consistentSince == nil { consistentSince = clock.now }
                // Require agreement for a full second, including after the Space animation.
                if let since = consistentSince, clock.now - since >= .seconds(1) {
                    recordFullscreen(phase: phase, expected: expected)
                    if let observation = currentChromeObservation { windowObservations.append(observation) }
                    return checkStack(expected: expected, phase: phase) || fail("The settled WindowServer order changed.")
                }
            } else { consistentSince = nil }
            await pause(80)
        }
        recordFullscreen(phase: phase + "Timeout", expected: expected)
        return fail("Chrome page focus, native window focus, full-screen state and the active Space's enrolled window number did not settle on " + expected + ".")
    }

    private func exerciseFullscreen() async {
        guard let original = sequence.last, let other = chromeWindowTabs.keys.first(where: { $0 != original }),
              await enrollFullscreenWindows() else { return end("failed", "Could not enroll two distinct ordinary Chrome windows by their fixture numbers and AX frames.") }
        recordFullscreen(phase: "beforeFullscreen", expected: original)
        if let observation = currentChromeObservation { windowObservations.append(observation) }
        guard await perform(.warmAndCancel) else { return }
        guard await enterFixtureFullscreen(original), await perform(.heldForward),
              await settleFullscreen(other, phase: "fullscreenToOrdinary") else { return }
        guard await enterFixtureFullscreen(other), await perform(.heldForward),
              await settleFullscreen(original, phase: "betweenFullscreenSpaces"),
              await perform(.heldForward), await settleFullscreen(other, phase: "returnBetweenFullscreenSpaces") else { return }
        let passed = fullscreenLabels == Set(chromeWindowTabs.keys) &&
            sequence == [original, other, original, other] && callbacks == 4 && heldChecks.count == 4 &&
            escapeDismissed && attempts.count == 3 && attempts.allSatisfy {
                $0["outcome"] as? String == "accepted" && $0["windows"] as? Int == 2
            }
        fullscreenBootstrap["beforeReset"] = [
            "passed": passed, "sequence": sequence, "heldChecks": heldChecks.count,
            "commits": attempts.count, "discoveries": discoveries
        ] as [String: Any]
        guard passed else {
            return end("failed", "The shortcut, two-tile picker, committed windows or native full-screen sightings did not match the expected sequence.")
        }
        guard await exerciseFullscreenBootstrap(start: other, destination: original) else { return }
        end("passed", "Chrome retained its selected tabs on every switch. With both windows already full screen, one independent visit after restarting the picker enabled Option + Tab in both directions.")
    }

    private func exerciseFullscreenBootstrap(start: String, destination: String) async -> Bool {
        guard let pid = chromePID, pids == [pid], readFocus() == start, fixtureIsFrontmost(),
              stackSnapshot()?.order == [start], fullscreenLabels == Set([start, destination]),
              let target = enrolledAXWindows[destination], let restartPicker else {
            return fail("Could not attest both enrolled full-screen fixture windows before restarting the picker.")
        }
        let before = discoveries
        fullscreenBootstrap["start"] = start
        fullscreenBootstrap["manualDestination"] = destination
        fullscreenBootstrap["coldCountAtStart"] = coldFullscreenSnapshots.last?["count"]
        fullscreenBootstrap["phase"] = "restarting"
        report("sampling", "Restarting the picker with both disposable windows already full screen.")
        restartPicker()
        guard !pickerState().visible, readFocus() == start, fixtureIsFrontmost(),
              focusedEnrolledLabel(pid) == start, discoveries == before else {
            return fail("Restarting the picker disturbed fixture focus or ran a discovery.")
        }
        // Emulate one ordinary visit independently of Switch. Only the attested
        // owner and target are used. The production observer receives native events.
        let owner = AXUIElementCreateApplication(pid)
        let main = AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
        let focus = AXUIElementSetAttributeValue(owner, kAXFocusedWindowAttribute as CFString, target)
        let raise = AXUIElementPerformAction(target, kAXRaiseAction as CFString)
        fullscreenBootstrap["manualVisitAXStatus"] = ["main": main.rawValue, "focusedWindow": focus.rawValue, "raise": raise.rawValue]
        fullscreenBootstrap["phase"] = "manualVisit"
        guard await settleFullscreen(destination, phase: "manualVisitAfterRestart") else { return false }
        sequence.append(destination)
        fullscreenBootstrap["discoveriesThroughManualVisit"] = discoveries - before
        guard discoveries == before, attempts.count == 3, callbacks == 4 else {
            return fail("The picker discovered or committed a target during the independent native fixture visit.")
        }
        fullscreenBootstrap["phase"] = "firstShortcutAfterVisit"
        guard await perform(.heldForward), await settleFullscreen(start, phase: "bootstrapReturn"),
              discoveries > before else {
            if !finished { return fail("The first post-visit gesture did not run fresh discovery.") }
            return false
        }
        fullscreenBootstrap["firstPostVisitDiscovery"] = latestDiscovery
        fullscreenBootstrap["phase"] = "secondShortcutAfterVisit"
        guard await perform(.heldForward), await settleFullscreen(destination, phase: "bootstrapForward") else { return false }
        let learned = callbacks == 6 && heldChecks.count == 6 && attempts.count == 5 &&
            Array(sequence.suffix(3)) == [destination, start, destination] &&
            attempts.suffix(2).allSatisfy { $0["outcome"] as? String == "accepted" && $0["windows"] as? Int == 2 }
        fullscreenBootstrap["afterManualVisit"] = [
            "passed": learned, "sequence": Array(sequence.suffix(3)),
            "heldChecks": Array(heldChecks.suffix(2)), "commits": Array(attempts.suffix(2)),
            "discoveries": discoveries - before
        ] as [String: Any]
        fullscreenBootstrap["phase"] = learned ? "passed" : "failed"
        return learned || fail("Could not verify both post-visit full-screen picker selections and releases.")
    }

    private func coldPhysicalReceipt(expected: String) -> [String: Any] {
        let observed = readFocus()
        let order = stackSnapshot()?.order ?? []
        let native = chromePID.flatMap(focusedFixtureAXWindow).flatMap(fullscreenFlag)
        return [
            "expected": expected, "frontmostIsFixture": fixtureIsFrontmost(), "pageWindow": observed as Any? ?? NSNull(),
            "tabReceipt": observed == nil ? NSNull() as Any : currentChromeObservation as Any? ?? NSNull(),
            "focusedWindowFullscreen": native as Any? ?? NSNull(), "visibleEnrolledWindows": order,
            "visibleWindowNumbers": order.compactMap { chromeWindowNumbers[$0] },
            "matched": fixtureIsFrontmost() && observed == expected && native == true && order == [expected]
        ]
    }

    private func settleColdPhysical(_ expected: String, phase: String) async -> Bool {
        let deadline = clock.now + .seconds(10)
        var since: ContinuousClock.Instant?
        while clock.now < deadline {
            let row = coldPhysicalReceipt(expected: expected)
            coldScriptEvidence[phase] = row
            if let selectionError { return fail(selectionError) }
            if row["matched"] as? Bool == true {
                if since == nil { since = clock.now }
                if let since, clock.now - since >= .seconds(1) {
                    if let currentChromeObservation { windowObservations.append(currentChromeObservation) }
                    return true
                }
            } else { since = nil }
            await pause(80)
        }
        return fail("Chrome's active Space, native full-screen state and selected tab did not settle on " + expected + ".")
    }

    private func scriptFailure(_ error: ChromeScriptWindows.Failure) -> [String: Any] {
        switch error {
        case .browserUnavailable: return ["kind": "browserUnavailable"]
        case .permission(let status): return ["kind": "permission", "status": status]
        case .event(let status): return ["kind": "event", "status": status]
        case .invalidDescriptor: return ["kind": "invalidDescriptor"]
        case .invalidReply: return ["kind": "invalidReply"]
        }
    }

    private func exerciseColdChrome() async {
        guard let pid = chromePID, eligiblePIDs == [pid], let original = sequence.last,
              let other = chromeWindowTabs.keys.first(where: { $0 != original }),
              let source = focusedFixtureAXWindow(pid), fullscreenFlag(source) == true else {
            return end("failed", "The disposable browser must already have an identifiable focused native full-screen window.")
        }
        let permit = ChromeScriptWindows.Permit(fixturePIDs: [pid])
        defer { permit.cancel() }
        coldScriptEvidence["start"] = original
        coldScriptEvidence["enrolledWindowNumbers"] = chromeWindowNumbers
        report("waiting_automation", "Allow Switch to control the disposable Chrome process if macOS asks.")
        let permission = await Task.detached {
            ChromeScriptWindows.checkPermission(pid: pid, prompt: true)
        }.value
        if case .failure(let error) = permission {
            coldScriptEvidence["permissionError"] = scriptFailure(error)
            return end("failed", "Chrome Automation permission was unavailable for the isolated browser.")
        }
        coldScriptEvidence["permissionGranted"] = true
        guard eligiblePIDs == [pid] else { return end("failed", "The attested fixture process changed during the permission prompt.") }
        let beforeRecovery = await Task.detached { ChromeScriptWindows.frontWindowID(pid: pid, permit: permit) }.value
        guard case .success(let initialID) = beforeRecovery else {
            if case .failure(let error) = beforeRecovery { coldScriptEvidence["frontIDError"] = scriptFailure(error) }
            return end("failed", "Chrome's initial front scripting ID could not be determined.")
        }
        coldScriptEvidence["initialFrontScriptID"] = initialID
        guard await restoreColdSource(pid: pid, window: source, label: original) else { return }
        guard await settleColdPhysical(original, phase: "beforeFirstShortcut") else { return }

        // These reads establish identity independently of the production picker.
        // Both target the attested PID. Neither selects a window nor visits a Space.
        let (ids, front) = await Task.detached {
            (ChromeScriptWindows.windowIDs(pid: pid, permit: permit), ChromeScriptWindows.frontWindowID(pid: pid, permit: permit))
        }.value
        switch ids {
        case .success(let list): coldScriptEvidence["scriptIDs"] = list; coldScriptEvidence["scriptCount"] = list.count
        case .failure(let error): coldScriptEvidence["windowIDsError"] = scriptFailure(error)
        }
        switch front {
        case .success(let id): coldScriptEvidence["frontScriptID"] = id
        case .failure(let error): coldScriptEvidence["frontIDError"] = scriptFailure(error)
        }
        guard case .success(let list) = ids, list.count == 2, Set(list).count == 2,
              case .success(let first) = front, first == initialID, list.contains(first), let second = list.first(where: { $0 != first }),
              coldPhysicalReceipt(expected: original)["matched"] as? Bool == true else {
            return end("failed", "The cold scripting query did not identify two distinct windows and a front window that could be bound to the visible fixture.")
        }
        scriptFixtureIDs = [original: first, other: second]
        coldScriptEvidence["setupVisitedDestination"] = false
        coldScriptEvidence["scriptIDsByFixtureWindow"] = scriptFixtureIDs
        coldScriptEvidence["productionDiscoveriesBeforeFirstShortcut"] = discoveries
        guard discoveries == 0 else { return end("failed", "The picker ran window discovery before the cold shortcut.") }

        for (destination, phase) in [(other, "firstRelease"), (original, "returnRelease")] {
            guard await perform(.heldForward), await settleColdPhysical(destination, phase: phase) else { return }
            let frontAfterRelease = await Task.detached { ChromeScriptWindows.frontWindowID(pid: pid, permit: permit) }.value
            switch frontAfterRelease {
            case .success(let id):
                coldScriptEvidence[phase + "ScriptID"] = id
                guard id == scriptFixtureIDs[destination] else {
                    return end("failed", "Chrome reported a different front scripting ID after the selected window appeared.")
                }
            case .failure(let error):
                coldScriptEvidence[phase + "ScriptError"] = scriptFailure(error)
                return end("failed", "Chrome's front window ID could not be verified after release.")
            }
        }
        let passed = callbacks == 2 && attempts.count == 2 && heldChecks.count == 2 &&
            sequence == [original, other, original] && attempts.allSatisfy {
                $0["outcome"] as? String == "accepted" && $0["windows"] as? Int == 2
            }
        end(passed ? "passed" : "failed", passed
            ? "The first cold shortcut and the return shortcut each raised the highlighted full-screen Chrome window and preserved both tab selections."
            : "The cold picker target, focus commits or expected two-window sequence could not be verified.")
    }

    private func restoreColdSource(pid: pid_t, window: AXUIElement, label: String) async -> Bool {
        if coldPhysicalReceipt(expected: label)["matched"] as? Bool == true { return true }
        guard eligiblePIDs == [pid], let browser = processes["chrome"], !browser.isTerminated,
              let current = focusedFixtureAXWindow(pid), CFEqual(current, window), fullscreenFlag(window) == true else {
            return fail("The disposable browser's initially focused window changed during the permission prompt.")
        }
        report("sampling", "Restoring the initially focused full-screen fixture window after the permission prompt.")
        let raise = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let activated = browser.activate(options: [])
        coldScriptEvidence["sourceRecovery"] = ["raise": raise.rawValue, "activated": activated] as [String: Any]
        let deadline = clock.now + .seconds(8)
        var nextFocusCycle = clock.now + .milliseconds(700)
        var cycles = 0
        while clock.now < deadline {
            guard eligiblePIDs == [pid] else { return fail("The disposable browser closed during source recovery.") }
            let receipt = coldPhysicalReceipt(expected: label)
            if receipt["matched"] as? Bool == true { return true }
            guard selectionError == nil else { return fail("The disposable tab selection changed during recovery.") }
            if let front = receipt["pageWindow"] as? String, front != label {
                return fail("Chrome switched to a different fixture window during source recovery.")
            }
            // F6 cycles focus within the same verified Chrome window. It is sent
            // only after its numeric WindowServer ID confirms the source Space.
            if cycles < 3, clock.now >= nextFocusCycle, fixtureIsFrontmost(), stackSnapshot()?.order == [label],
               let focused = focusedFixtureAXWindow(pid), CFEqual(focused, window), fullscreenFlag(focused) == true,
               lastFocusedFixturePageWindow() == label, CGPreflightPostEventAccess(), let source = eventSource,
               CGEventSource.flagsState(.hidSystemState).intersection([.maskAlternate, .maskControl, .maskCommand, .maskShift]).isEmpty,
               let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_F6), keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_F6), keyDown: false) {
                down.flags = []; up.flags = []
                down.postToPid(pid)
                up.postToPid(pid)
                cycles += 1
                coldScriptEvidence["sourceFocusCycles"] = cycles
                nextFocusCycle = clock.now + .milliseconds(750)
            }
            await pause(80)
        }
        coldScriptEvidence["sourceRecoveryTimeout"] = coldPhysicalReceipt(expected: label)
        return fail("Could not restore the initially focused fixture window and its original selected page.")
    }

    private func focusFixtureAddressBar() async -> Bool {
        guard let pid = chromePID, let expected = sequence.last, !addressBarFocused,
              mode == .chromeAddressThreeWindows, readFocus() == expected, fixtureIsFrontmost(),
              CGPreflightPostEventAccess(), AXIsProcessTrusted(), let source = eventSource,
              CGEventSource.flagsState(.hidSystemState).intersection([.maskAlternate, .maskCommand, .maskControl, .maskShift]).isEmpty,
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_L), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_L), keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = .maskCommand
            event.postToPid(pid)
        }
        let deadline = clock.now + .seconds(3)
        while clock.now < deadline {
            guard fixtureIsFrontmost() else { return false }
            if let data = readRecord("chrome-active.json"),
               let visible = try? JSONDecoder().decode(VisibleTab.self, from: data), visible.pid == pid,
               visible.ready, visible.label == nil, nativeTextFieldHasFocus(pid: pid) {
                addressBarFocused = true
                return readFocus() == expected && checkStack(expected: expected, phase: "addressBarFocused")
            }
            await pause(30)
        }
        return false
    }

    // Inspect roles and native parent links only. Never read a field's value.
    private func nativeTextFieldHasFocus(pid: pid_t) -> Bool {
        func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
            return result
        }
        func element(_ value: CFTypeRef?) -> AXUIElement? {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        let owner = AXUIElementCreateApplication(pid)
        guard var item = element(attribute(owner, kAXFocusedUIElementAttribute)),
              let fieldRole = attribute(item, kAXRoleAttribute) as? String,
              [kAXTextFieldRole, kAXComboBoxRole].contains(fieldRole) else { return false }
        for _ in 0..<24 {
            switch attribute(item, kAXRoleAttribute) as? String {
            case kAXWindowRole: return true
            case "AXWebArea": return false
            default: break
            }
            guard let parent = element(attribute(item, kAXParentAttribute)) else { return false }
            item = parent
        }
        return false
    }

    private enum PickerKey { case forward, reverse, escape }

    private func holdOption() -> Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        guard optionRelease == nil, posted < maxShortcutPresses, fixtureIsFrontmost(), AXIsProcessTrusted(),
              optionTabRegistered(), CGPreflightPostEventAccess(),
              flags.intersection([.maskAlternate, .maskCommand, .maskShift, .maskControl, .maskSecondaryFn]).isEmpty,
              let source = eventSource,
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Option), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Option), keyDown: false) else { return false }
        let caps = flags.intersection(.maskAlphaShift)
        down.type = .flagsChanged
        up.type = .flagsChanged
        down.flags = caps.union(.maskAlternate)
        up.flags = caps
        optionRelease = up
        down.post(tap: .cghidEventTap)
        return true
    }

    private func releaseOption() {
        optionRelease?.post(tap: .cghidEventTap)
        optionRelease = nil
    }

    // The only generated keys are fixed picker controls. Escape is sent only
    // while the nonactivating picker is visibly open over a verified fixture.
    private func sendPickerKey(_ key: PickerKey) -> Bool {
        guard let release = optionRelease, let source = eventSource, fixtureIsFrontmost(),
              AXIsProcessTrusted(), optionTabRegistered(), CGPreflightPostEventAccess() else { return false }
        if key == .escape {
            guard mode.windowCount == 3 || mode == .chromeFullscreen, !escapeDismissed, pickerState().visible else { return false }
        } else {
            guard expectingPress, posted < maxShortcutPresses else { return false }
        }
        let code = CGKeyCode(key == .escape ? kVK_Escape : kVK_Tab)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        let option = release.flags.union(.maskAlternate)
        let flags = key == .reverse ? option.union(.maskShift) : option
        down.flags = flags
        up.flags = flags
        if key == .reverse {
            guard let shiftDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Shift), keyDown: true),
                  let shiftUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Shift), keyDown: false) else { return false }
            shiftDown.type = .flagsChanged
            shiftDown.flags = flags
            shiftUp.type = .flagsChanged
            shiftUp.flags = option
            for event in [shiftDown, down, up, shiftUp] { event.post(tap: .cghidEventTap) }
        } else {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        if key != .escape { posted += 1 }
        return true
    }

    private func end(_ state: String, _ detail: String) {
        expectingPress = false
        finished = true
        // An explicit test launch stays isolated, including after completion.
        pids.removeAll()
        report(state, detail)
    }

    private func report(_ state: String, _ detail: String) {
        var result: [String: Any] = [
            "state": state, "detail": detail, "sequence": sequence, "callbacks": callbacks,
            "posted": posted, "trusted": AXIsProcessTrusted(), "optionTabRegistered": optionTabRegistered(),
            "attempts": attempts, "switchPID": getpid(), "fixtureDiscovery": latestDiscovery,
            "mode": mode.rawValue, "observedBy": observedBy
        ]
        if let firstDiscovery { result["firstFixtureDiscovery"] = firstDiscovery }
        if mode != .windows {
            result["windowObservations"] = windowObservations
            result["windowStackChecks"] = stackChecks
            if mode == .chromeFullscreen {
                result["fullscreenChecks"] = fullscreenChecks
                result["fullscreenBootstrap"] = fullscreenBootstrap
                result["coldFullscreenSnapshots"] = coldFullscreenSnapshots
            }
            if mode == .chromeCold { result["coldChrome"] = coldScriptEvidence }
            if mode == .chromeAddressThreeWindows { result["addressBarFocused"] = addressBarFocused }
        }
        result["heldChecks"] = heldChecks
        result["escapeDismissed"] = escapeDismissed
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) else { return }
        let temp = ".status-" + UUID().uuidString
        let fd = openat(directory, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        if written != data.count || renameat(directory, temp, directory, "trial.json") != 0 {
            unlinkat(directory, temp, 0)
        }
    }
}
#endif
