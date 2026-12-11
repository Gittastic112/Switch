import AppKit
import Carbon
import Foundation
import ApplicationServices

enum ShortcutChoice: Int, CaseIterable {
    case optionTab = 1, controlOptionTab, commandTab

    var name: String {
        switch self {
        case .optionTab: return "Option + Tab"
        case .controlOptionTab: return "Control + Option + Tab"
        case .commandTab: return "Command + Tab"
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .optionTab: return UInt32(optionKey)
        case .controlOptionTab: return UInt32(controlKey | optionKey)
        case .commandTab: return UInt32(cmdKey)
        }
    }

    var heldFlags: CGEventFlags {
        switch self {
        case .optionTab: return .maskAlternate
        case .controlOptionTab: return [.maskControl, .maskAlternate]
        case .commandTab: return .maskCommand
        }
    }

    static func preferred(in defaults: UserDefaults, domain: String? = Bundle.main.bundleIdentifier) -> Self {
        guard let domain, let saved = defaults.persistentDomain(forName: domain) else { return .optionTab }
        if let stored = saved["windowSwitchShortcut"] as? Int,
           let choice = Self(rawValue: stored) { return choice }
        return saved["useControlOptionTab"] as? Bool == true ? .controlOptionTab : .optionTab
    }

    static func commandFilterApproved(in defaults: UserDefaults, domain: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard let domain, let value = defaults.persistentDomain(forName: domain)?["approvedCommandTabFilter"],
              CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return false }
        return value as? Bool == true
    }

    func save(in defaults: UserDefaults, usingCommandFilter: Bool = false) {
        defaults.set(rawValue, forKey: "windowSwitchShortcut")
        if self == .commandTab && usingCommandFilter {
            defaults.set(true, forKey: "approvedCommandTabFilter")
        } else {
            defaults.removeObject(forKey: "approvedCommandTabFilter")
        }
    }
}

enum ShortcutEvent: Equatable {
    case step(reverse: Bool)
    case commit
    case cancel
}

/// A physical release ends a physical gesture even when a second event source
/// still contributes a modifier to the combined login-session state.
struct ShortcutHold {
    let required: CGEventFlags
    private let physicalAtPress: CGEventFlags

    init(required: CGEventFlags, hardwareAtPress: CGEventFlags) {
        self.required = required
        physicalAtPress = hardwareAtPress.intersection(required)
    }

    func isHeld(session: CGEventFlags, hardware: CGEventFlags) -> Bool {
        session.contains(required) && hardware.contains(physicalAtPress)
    }
}

/// Carbon and the optional Command event tap both deliver on the main thread.
final class GlobalShortcut {
    private static let signature: OSType = 0x53574954 // "SWIT"

    private struct HotKey {
        let id: UInt32
        let ref: EventHotKeyRef
        let reverse: Bool
    }

    private var nextID: UInt32 = 1
    private var tabKeys: [HotKey] = []
    private var escapeKeys: [HotKey] = []
    private var handler: EventHandlerRef?
    private var commandOverride: CommandTabOverride?
    private var onEvent: ((ShortcutEvent) -> Void)?
    private var gesturing = false
    private var hold: ShortcutHold?
    private var gestureGeneration: UInt = 0
    private var modifierMonitor: Any?
    private var releaseTimer: Timer?
    private(set) var activeChoice: ShortcutChoice?
    var usesCommandFilter: Bool { commandOverride != nil }
    var commandFilterIsRunning: Bool { commandOverride?.isRunning == true }

    enum RegistrationError: LocalizedError {
        case handler(OSStatus)
        case shortcut(String, OSStatus)
        case overrideNeedsAccess

        var errorDescription: String? {
            switch self {
            case .overrideNeedsAccess:
                return "Enable Switch under System Settings → Privacy & Security → Accessibility, then choose Command + Tab again."
            case .handler(let status):
                return "Switch could not listen for its shortcut (macOS error \(status)). Quit and reopen Switch to retry."
            case .shortcut(let name, let status) where status == eventHotKeyExistsErr:
                return "\(name) is already registered by macOS or another app. Choose another shortcut in Switch."
            case .shortcut(let name, let status):
                return "macOS could not register \(name) (error \(status)). Check for a conflicting shortcut or choose another shortcut in Switch."
            }
        }
    }

    func register(_ choice: ShortcutChoice, authorizeOverride: () throws -> Bool = { false },
                  onEvent: @escaping (ShortcutEvent) -> Void) throws {
        precondition(Thread.isMainThread)
        if activeChoice == choice {
            self.onEvent = onEvent
            return
        }
        if handler == nil { try installHandler() }
        defer { if activeChoice == nil { removeHandler() } }

        // Secure both directions before disturbing the existing binding. If either
        // Command chord is reserved, the single approved filter handles both.
        var replacements: [HotKey] = []
        var candidate: CommandTabOverride?
        do {
            for reverse in [false, true] {
                replacements.append(try registerKey(kVK_Tab, choice: choice, reverse: reverse))
            }
        } catch {
            for key in replacements { UnregisterEventHotKey(key.ref) }
            replacements.removeAll()
            guard case RegistrationError.shortcut(_, let code) = error,
                  code == eventHotKeyExistsErr, choice == .commandTab,
                  try authorizeOverride() else { throw error }
            guard AXIsProcessTrusted() else { throw RegistrationError.overrideNeedsAccess }
            let filter = CommandTabOverride()
            try filter.start { [weak self, weak filter] reverse in
                guard let self, let filter, self.commandOverride === filter else { return }
                self.step(reverse: reverse)
            }
            candidate = filter
        }

        if gesturing { finish(.cancel) }
        for key in tabKeys { UnregisterEventHotKey(key.ref) }
        commandOverride?.stop()
        tabKeys = replacements
        commandOverride = candidate
        activeChoice = choice
        self.onEvent = onEvent
    }

    private func registerKey(_ code: Int, choice: ShortcutChoice, reverse: Bool) throws -> HotKey {
        let id = nextID
        nextID &+= 1
        var ref: EventHotKeyRef?
        let modifiers = choice.modifiers | (reverse ? UInt32(shiftKey) : 0)
        let status = RegisterEventHotKey(UInt32(code), modifiers, EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else {
            let key = code == kVK_Tab ? "Tab" : "Escape"
            let name = choice.name.replacingOccurrences(of: "Tab", with: (reverse ? "Shift + " : "") + key)
            throw RegistrationError.shortcut(name, status)
        }
        return HotKey(id: id, ref: ref, reverse: reverse)
    }

    private func step(reverse: Bool) {
        guard let choice = activeChoice else { return }
        let generation = gestureGeneration
        var alreadyReleased = false
        if !gesturing {
            gesturing = true
            let hardware = CGEventSource.flagsState(.hidSystemState)
            let tracking = ShortcutHold(required: choice.heldFlags, hardwareAtPress: hardware)
            hold = tracking
            alreadyReleased = !tracking.isHeld(session: CGEventSource.flagsState(.combinedSessionState), hardware: hardware)
            if !alreadyReleased { startGestureTracking(choice) }
        }
        onEvent?(.step(reverse: reverse))
        // A quick tap can release its modifier before Carbon delivers the press.
        // It remains a completed gesture even if the user presses it again.
        guard generation == gestureGeneration else { return }
        if alreadyReleased { finish(.commit) } else { sampleGesture() }
    }

    private func startGestureTracking(_ choice: ShortcutChoice) {
        for reverse in [false, true] {
            if let key = try? registerKey(kVK_Escape, choice: choice, reverse: reverse) { escapeKeys.append(key) }
        }
        // Observe only modifier transitions, only during this hold, and only
        // when macOS already permits the observer. The timer works independently.
        let generation = gestureGeneration
        if CGPreflightListenEventAccess() {
            let start = ProcessInfo.processInfo.systemUptime
            modifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                guard let self, generation == self.gestureGeneration, event.timestamp >= start,
                      !CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)).contains(choice.heldFlags) else { return }
                self.finish(.commit)
            }
        }
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            guard let self, generation == self.gestureGeneration else { return }
            self.sampleGesture()
        }
        releaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func sampleGesture() {
        guard gesturing, let choice = activeChoice, let hold else { return }
        let held = CGEventSource.flagsState(.combinedSessionState)
        if !hold.isHeld(session: held, hardware: CGEventSource.flagsState(.hidSystemState)) {
            finish(.commit)
        } else if escapeKeys.count < 2 {
            // If another app owns either Escape chord, macOS retains that
            // binding. Check only Escape for this hold so the picker can cancel.
            let relevant: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift,
                                          .maskSecondaryFn, .maskHelp, .maskNumericPad]
            let chord = held.intersection(relevant)
            let reverse = chord.contains(.maskShift)
            if chord == choice.heldFlags.union(reverse ? .maskShift : []),
               !escapeKeys.contains(where: { $0.reverse == reverse }),
               CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(kVK_Escape)) { finish(.cancel) }
        }
    }

    private func finish(_ event: ShortcutEvent) {
        guard gesturing else { return }
        endGesture()
        onEvent?(event)
    }

    func endGesture() {
        gestureGeneration &+= 1
        gesturing = false
        hold = nil
        releaseTimer?.invalidate()
        releaseTimer = nil
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
        modifierMonitor = nil
        for key in escapeKeys { UnregisterEventHotKey(key.ref) }
        escapeKeys.removeAll()
    }

    private func installHandler() throws {
        let target = GetApplicationEventTarget()
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let installStatus = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var received = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &received
            )
            let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(context).takeUnretainedValue()
            guard status == noErr, received.signature == GlobalShortcut.signature else {
                return OSStatus(eventNotHandledErr)
            }
            if let tab = shortcut.tabKeys.first(where: { $0.id == received.id }) {
                shortcut.step(reverse: tab.reverse)
            } else if shortcut.escapeKeys.contains(where: { $0.id == received.id }) {
                shortcut.finish(.cancel)
            } else {
                return OSStatus(eventNotHandledErr)
            }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installStatus == noErr else { throw RegistrationError.handler(installStatus) }
    }

    private func removeHandler() {
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    func unregister() {
        precondition(Thread.isMainThread)
        if gesturing { finish(.cancel) }
        activeChoice = nil
        onEvent = nil
        commandOverride?.stop()
        commandOverride = nil
        for key in tabKeys { UnregisterEventHotKey(key.ref) }
        tabKeys.removeAll()
        removeHandler()
    }

    deinit {
        unregister()
    }
}
