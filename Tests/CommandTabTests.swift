import CoreGraphics
import Foundation

private final class ShortcutTestDefaults: UserDefaults {
    let appDomain = "test.Switch.shortcut"
    var saved = [String: Any]()

    override func persistentDomain(forName domainName: String) -> [String: Any]? {
        domainName == appDomain ? saved : nil
    }

    // Model inherited values that ordinary defaults lookup would accept.
    override func object(forKey key: String) -> Any? {
        saved[key] ?? ["windowSwitchShortcut": 3, "approvedCommandTabFilter": true][key]
    }
    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func set(_ value: Any?, forKey key: String) { saved[key] = value }
    override func set(_ value: Bool, forKey key: String) { saved[key] = value }
    override func set(_ value: Int, forKey key: String) { saved[key] = value }
    override func removeObject(forKey key: String) { saved.removeValue(forKey: key) }
}

@main
struct CommandTabTests {
    static func main() {
        let preferences = ShortcutTestDefaults()
        let domain = preferences.appDomain
        precondition(preferences.bool(forKey: "approvedCommandTabFilter"))
        precondition(!ShortcutChoice.commandFilterApproved(in: preferences, domain: domain))
        precondition(ShortcutChoice.preferred(in: preferences, domain: domain) == .optionTab)
        preferences.saved["useControlOptionTab"] = true
        precondition(ShortcutChoice.preferred(in: preferences, domain: domain) == .controlOptionTab)
        preferences.saved["approvedCommandTabFilter"] = 1
        precondition(!ShortcutChoice.commandFilterApproved(in: preferences, domain: domain))
        ShortcutChoice.commandTab.save(in: preferences, usingCommandFilter: true)
        precondition(ShortcutChoice.preferred(in: preferences, domain: domain) == .commandTab)
        precondition(ShortcutChoice.commandFilterApproved(in: preferences, domain: domain))
        precondition(!ShortcutChoice.commandFilterApproved(in: preferences, domain: nil))
        ShortcutChoice.optionTab.save(in: preferences)
        precondition(!ShortcutChoice.commandFilterApproved(in: preferences, domain: domain))
        print("App-specific shortcut preference and explicit override consent checks passed")

        var matcher = CommandTabMatcher()
        var checks = 0

        func expect(_ expected: CommandTabDecision, _ label: String, _ type: CGEventType,
                    _ flags: CGEventFlags = [], tab: Bool = true, repeating: Bool = false) {
            let result = matcher.handle(type: type, flags: flags, isTab: { tab }, isRepeat: { repeating })
            precondition(result == expected, "\(label): expected \(expected), got \(result)")
            checks += 1
        }

        // There is no Quartz event or live keyboard hook in these fixtures.
        // Plain typing and modifier changes can pass without inspecting a key.
        for (type, flags) in [(CGEventType.keyDown, CGEventFlags()), (.flagsChanged, .maskCommand)] {
            let result = matcher.handle(type: type, flags: flags,
                                        isTab: { fatalError("Unrelated event queried its key") },
                                        isRepeat: { fatalError("Unrelated event queried repeat state") })
            precondition(result == .pass)
            checks += 1
        }
        expect(.pass, "Plain Tab", .keyDown)
        expect(.pass, "Command+C", .keyDown, .maskCommand, tab: false)
        expect(.pass, "Command+C release", .keyUp, .maskCommand, tab: false)
        for extra: CGEventFlags in [.maskControl, .maskAlternate,
                                    .maskSecondaryFn, .maskHelp, .maskNumericPad] {
            expect(.pass, "Command+Tab with another modifier", .keyDown, [.maskCommand, extra])
        }
        expect(.trigger(reverse: true), "Command+Shift+Tab moves back", .keyDown, [.maskCommand, .maskShift])
        expect(.consume, "Reverse hold repeat", .keyDown, [.maskCommand, .maskShift], repeating: true)
        expect(.consume, "Shift released before reverse Tab", .keyUp, .maskCommand)
        expect(.pass, "Shift+Tab belongs to the foreground app", .keyDown, .maskShift)
        expect(.pass, "Command+Shift+C remains an app shortcut", .keyDown, [.maskCommand, .maskShift], tab: false)
        expect(.pass, "System chords with Option still pass", .keyDown, [.maskCommand, .maskShift, .maskAlternate])
        expect(.pass, "Orphaned repeat", .keyDown, .maskCommand, repeating: true)
        expect(.pass, "Orphaned release", .keyUp, .maskCommand)

        expect(.trigger(reverse: false), "First Command+Tab down", .keyDown, .maskCommand)
        expect(.consume, "Held Tab repeats without triggering again", .keyDown, .maskCommand, repeating: true)
        expect(.pass, "Unrelated release during a matched press", .keyUp, .maskCommand, tab: false)
        expect(.pass, "Releasing Command first", .flagsChanged)
        let unmodifiedDown = matcher.handle(type: .keyDown, flags: [],
            isTab: { fatalError("Inspected an unmodified key while waiting for Tab release") },
            isRepeat: { fatalError("Inspected an unmodified repeat while waiting for Tab release") })
        precondition(unmodifiedDown == .pass)
        checks += 1
        expect(.consume, "Paired Tab release after Command is up", .keyUp)
        expect(.pass, "Second release passes", .keyUp)
        expect(.trigger(reverse: false), "A new tap works with Caps Lock", .keyDown, [.maskCommand, .maskAlphaShift])
        expect(.consume, "Paired release with Command still down", .keyUp, [.maskCommand, .maskAlphaShift])

        expect(.trigger(reverse: false), "Press before reset", .keyDown, .maskCommand)
        matcher.reset()
        expect(.pass, "Reset discarded the outstanding release", .keyUp, .maskCommand)
        expect(.pass, "Reset discarded the outstanding repeat", .keyDown, .maskCommand, repeating: true)
        expect(.trigger(reverse: false), "Works again after reset", .keyDown, .maskCommand)
        expect(.consume, "Release after reset and fresh press", .keyUp)
        print("\(checks) Command + Tab matching checks passed")

        let physical = ShortcutHold(required: .maskAlternate, hardwareAtPress: .maskAlternate)
        precondition(physical.isHeld(session: .maskAlternate, hardware: .maskAlternate))
        precondition(!physical.isHeld(session: .maskAlternate, hardware: []),
                     "A physical Option release commits even when session flags lag")
        precondition(physical.isHeld(session: [.maskAlternate, .maskShift], hardware: [.maskAlternate, .maskShift]),
                     "Pressing Shift to reverse direction keeps Option held")

        let remapped = ShortcutHold(required: .maskAlternate, hardwareAtPress: [])
        precondition(remapped.isHeld(session: .maskAlternate, hardware: []),
                     "A session-only Option gesture remains open while its logical modifier is down")
        precondition(!remapped.isHeld(session: [], hardware: []))

        let both: CGEventFlags = [.maskControl, .maskAlternate]
        let chord = ShortcutHold(required: both, hardwareAtPress: both)
        precondition(chord.isHeld(session: both, hardware: both))
        for remaining: CGEventFlags in [.maskControl, .maskAlternate] {
            precondition(!chord.isHeld(session: both, hardware: remaining),
                         "Releasing either physical modifier commits Control + Option")
        }
        let mixed = ShortcutHold(required: both, hardwareAtPress: .maskControl)
        precondition(mixed.isHeld(session: both, hardware: .maskControl))
        precondition(!mixed.isHeld(session: both, hardware: []),
                     "Releasing physical Control commits even when Option was supplied by a remapper")
        print("Shortcut modifier release checks passed")
    }
}
