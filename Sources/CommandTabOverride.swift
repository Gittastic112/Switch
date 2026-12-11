import ApplicationServices
import Carbon
import Foundation

enum CommandTabDecision: Equatable {
    case pass, consume, trigger(reverse: Bool)
}

/// State for a single physical Tab press. Lazy predicates keep unrelated
/// key codes and repeat metadata out of the filter's ordinary path.
struct CommandTabMatcher {
    private var awaitingTabUp = false

    mutating func handle(type: CGEventType, flags: CGEventFlags,
                         isTab: () -> Bool, isRepeat: () -> Bool) -> CommandTabDecision {
        switch type {
        case .keyDown:
            let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift,
                                          .maskSecondaryFn, .maskHelp, .maskNumericPad]
            let held = flags.intersection(modifiers)
            guard held == .maskCommand || held == [.maskCommand, .maskShift], isTab() else { return .pass }
            if isRepeat() { return awaitingTabUp ? .consume : .pass }
            awaitingTabUp = true
            return .trigger(reverse: held.contains(.maskShift))
        case .keyUp:
            // Command may have been released before Tab.
            guard awaitingTabUp, isTab() else { return .pass }
            awaitingTabUp = false
            return .consume
        default:
            return .pass
        }
    }

    mutating func reset() { awaitingTabUp = false }
}

/// An opt-in active session event tap. All ownership and callbacks use the main run loop.
final class CommandTabOverride {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var matcher = CommandTabMatcher()
    private var onPress: ((Bool) -> Void)?
    private var generation: UInt = 0

    var isRunning: Bool {
        guard let port else { return false }
        return CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
    }

    enum StartError: LocalizedError {
        case requiresAccessibility, unavailable

        var errorDescription: String? {
            switch self {
            case .requiresAccessibility:
                return "Enable Accessibility for Switch before selecting the Command + Tab override."
            case .unavailable:
                return "macOS declined the Command + Tab keyboard filter. Select another shortcut in Switch."
            }
        }
    }

    func start(onPress: @escaping (Bool) -> Void) throws {
        precondition(Thread.isMainThread)
        guard AXIsProcessTrusted() else {
            stop()
            throw StartError.requiresAccessibility
        }
        if isRunning {
            self.onPress = onPress
            return
        }
        stop()
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) |
                   (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let owner = Unmanaged<CommandTabOverride>.fromOpaque(context).takeUnretainedValue()
                return owner.filter(type, event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { throw StartError.unavailable }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            throw StartError.unavailable
        }
        self.onPress = onPress
        self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        guard isRunning else {
            stop()
            throw StartError.unavailable
        }
    }

    private func filter(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let unchanged = Unmanaged.passUnretained(event)
        if type == .tapDisabledByUserInput {
            stop()
            return unchanged
        }
        if type == .tapDisabledByTimeout {
            matcher.reset()
            generation &+= 1
            if let port, AXIsProcessTrusted() {
                CGEvent.tapEnable(tap: port, enable: true)
            } else {
                stop()
            }
            return unchanged
        }
        let decision = matcher.handle(type: type, flags: event.flags, isTab: {
            event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Tab)
        }, isRepeat: {
            event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        })
        guard decision != .pass else { return unchanged }
        guard AXIsProcessTrusted() else {
            stop()
            return unchanged
        }
        if case .trigger(let reverse) = decision {
            // Leave the keyboard delivery path before any AX window operations.
            let pendingGeneration = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == pendingGeneration, isRunning else { return }
                onPress?(reverse)
            }
        }
        return nil
    }

    func stop() {
        precondition(Thread.isMainThread)
        generation &+= 1
        onPress = nil
        matcher.reset()
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        if let port { CFMachPortInvalidate(port) }
        source = nil
        port = nil
    }

    deinit { stop() }
}
