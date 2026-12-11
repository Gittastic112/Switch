import AppKit
import Carbon
import Security

enum ChromeScriptWindows {
    enum Failure: Error, Equatable {
        case browserUnavailable
        case permission(OSStatus)
        case event(OSStatus)
        case invalidDescriptor
        case invalidReply
    }

    static let preferenceKey = "chromeWindowAutomationEnabled"

    static var userEnabled: Bool {
        // This feature is explicitly enabled in Switch's saved settings. Do not
        // treat a temporary launch-argument override as a user's saved choice.
        guard let bundleID = Bundle.main.bundleIdentifier,
              let value = UserDefaults.standard.persistentDomain(forName: bundleID)?[preferenceKey] as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    /// One generation of the picker. Resetting it prevents any later request
    /// from starting, including the write following an in-flight ID lookup.
    final class Permit: @unchecked Sendable {
        let fixturePIDs: Set<pid_t>?
        private let fixtureInstanceMatches: ((pid_t) -> Bool)?
        private let accessibilityTrusted: () -> Bool
        private let lock = NSLock()
        private var valid = true

        init() {
            fixturePIDs = nil
            fixtureInstanceMatches = nil
            accessibilityTrusted = AXIsProcessTrusted
        }
        #if SWITCH_LIVE_TESTS
        init(fixturePIDs: Set<pid_t>) {
            self.fixturePIDs = fixturePIDs
            accessibilityTrusted = AXIsProcessTrusted
            var running: [pid_t: NSRunningApplication] = [:]
            for pid in fixturePIDs { running[pid] = NSRunningApplication(processIdentifier: pid) }
            fixtureInstanceMatches = { pid in
                guard let app = running[pid], !app.isTerminated else { return false }
                return NSRunningApplication(processIdentifier: pid) == app
            }
        }
        #endif
        #if SWITCH_SCRIPT_TESTS
        init(testPIDs: Set<pid_t>, accessibilityTrusted: @escaping () -> Bool = { true },
             instanceMatches: @escaping (pid_t) -> Bool) {
            fixturePIDs = testPIDs
            self.accessibilityTrusted = accessibilityTrusted
            fixtureInstanceMatches = instanceMatches
        }
        #endif

        func cancel() { lock.withLock { valid = false } }

        func allows(_ pid: pid_t) -> Bool {
            guard !Task.isCancelled, pid > 0, fixturePIDs?.contains(pid) ?? ChromeScriptWindows.userEnabled,
                  fixtureInstanceMatches?(pid) != false, accessibilityTrusted() else { return false }
            return lock.withLock { valid }
        }
    }

    static let chromeRequirement: SecRequirement? = {
        let text = """
        identifier "com.google.Chrome" and anchor apple generic and
        certificate 1[field.1.2.840.113635.100.6.2.6] exists and
        certificate leaf[field.1.2.840.113635.100.6.1.13] exists and
        certificate leaf[subject.OU] = EQHXZ8M8AV
        """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }()

    private static let identityLock = NSLock()
    private static var verifiedApps: [pid_t: NSRunningApplication] = [:]

    static func isTrustedBrowser(pid: pid_t) -> Bool { trustedBrowser(pid: pid) != nil }

    private static func trustedBrowser(pid: pid_t, revalidate: Bool = false) -> NSRunningApplication? {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              app.bundleIdentifier == "com.google.Chrome", let bundle = app.bundleURL?.standardizedFileURL,
              app.executableURL?.standardizedFileURL == bundle.appendingPathComponent("Contents/MacOS/Google Chrome"),
              let requirement = chromeRequirement else { return nil }
        // NSRunningApplication's identity includes the running instance. Never
        // reuse a signature verdict for a newly launched process with a reused PID.
        let cached = identityLock.withLock { verifiedApps[pid] }
        if !revalidate, let cached, !cached.isTerminated, cached == app,
           let launch = cached.launchDate, launch == app.launchDate { return app }
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess, !app.isTerminated,
              NSRunningApplication(processIdentifier: pid) == app else { return nil }
        identityLock.withLock {
            verifiedApps = verifiedApps.filter { !$0.value.isTerminated }
            verifiedApps[pid] = app
        }
        return app
    }

    static func checkPermission(pid: pid_t, prompt: Bool) -> Result<Void, Failure> {
        guard let app = trustedBrowser(pid: pid, revalidate: prompt) else { return .failure(.browserUnavailable) }
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        guard let address = target.aeDesc, !app.isTerminated else { return .failure(.browserUnavailable) }
        let status = AEDeterminePermissionToAutomateTarget(address, AEEventClass(kAECoreSuite), AEEventID(typeWildCard), prompt)
        guard !app.isTerminated else { return .failure(.browserUnavailable) }
        return status == noErr ? .success(()) : .failure(.permission(status))
    }

    // This is the complete Apple Event vocabulary of Switch. A caller cannot
    // supply a different class, property, command, or application to send().
    enum Request {
        case allIDs
        case frontID
        case select(NSAppleEventDescriptor)
        case previewTitle(NSAppleEventDescriptor)
        case previewBounds(NSAppleEventDescriptor)
        case previewIDsNamed(String)
        case pickerTabTitle(Int32)
        case pickerWindowTitle(Int32)

        var requiresCaptureConsent: Bool {
            switch self {
            case .previewTitle, .previewBounds, .previewIDsNamed: return true
            case .allIDs, .frontID, .select, .pickerTabTitle, .pickerWindowTitle: return false
            }
        }

        var requiresTitleConsent: Bool {
            switch self {
            case .pickerTabTitle, .pickerWindowTitle: return true
            default: return false
            }
        }

        var eventID: AEEventID {
            if case .select = self { return AEEventID(kAESetData) }
            return AEEventID(kAEGetData)
        }

        func event(target: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
            let form: OSType, property: OSType, selector: NSAppleEventDescriptor
            switch self {
            case .allIDs:
                var all = OSType(kAEAll)
                guard let every = NSAppleEventDescriptor(descriptorType: DescType(typeAbsoluteOrdinal),
                                                        bytes: &all, length: MemoryLayout<OSType>.size) else { return nil }
                form = OSType(formAbsolutePosition); selector = every; property = OSType(pID)
            case .frontID:
                form = OSType(formAbsolutePosition); selector = NSAppleEventDescriptor(int32: 1); property = OSType(pID)
            case .select(let id):
                guard ChromeScriptWindows.integerID(id) != nil else { return nil }
                form = OSType(formUniqueID); selector = id; property = OSType(pIndex)
            case .previewTitle(let id):
                guard ChromeScriptWindows.integerID(id) != nil else { return nil }
                form = OSType(formUniqueID); selector = id; property = OSType(pName)
            case .previewBounds(let id):
                guard ChromeScriptWindows.integerID(id) != nil else { return nil }
                form = OSType(formUniqueID); selector = id; property = OSType(pBounds)
            case .previewIDsNamed(let title):
                guard !title.isEmpty, let match = ChromeScriptWindows.windowNameEquals(title) else { return nil }
                form = OSType(formTest); selector = match; property = OSType(pID)
            case .pickerTabTitle(let id), .pickerWindowTitle(let id):
                guard id > 0 else { return nil }
                // Chrome declares a text unique ID in its scripting dictionary.
                form = OSType(formUniqueID); selector = NSAppleEventDescriptor(string: String(id)); property = OSType(pName)
            }
            guard let window = ChromeScriptWindows.specifier(want: OSType(cWindow), from: .null(), form: form, selector: selector) else { return nil }
            let container: NSAppleEventDescriptor
            if case .pickerTabTitle = self {
                // acTa is the window's active tab. Address its title directly
                // so Chrome returns one string without returning a tab list.
                guard let tab = ChromeScriptWindows.specifier(want: OSType(typeProperty), from: window,
                        form: OSType(formPropertyID), selector: NSAppleEventDescriptor(typeCode: 0x61635461)) else { return nil }
                container = tab
            } else { container = window }
            guard let object = ChromeScriptWindows.specifier(want: OSType(typeProperty), from: container, form: OSType(formPropertyID),
                                                            selector: NSAppleEventDescriptor(typeCode: property)) else { return nil }
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: eventID, targetDescriptor: target,
                                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(object, forKeyword: AEKeyword(keyDirectObject))
            if case .select = self { event.setParam(NSAppleEventDescriptor(int32: 1), forKeyword: AEKeyword(keyAEData)) }
            return event
        }
    }

    static func windowIDs(pid: pid_t, permit: Permit) -> Result<[Int32], Failure> {
        entries(pid: pid, permit: permit).map { $0.map(\.id) }
    }

    private struct Entry {
        let id: Int32
        let selector: NSAppleEventDescriptor
    }

    private static func entries(pid: pid_t, permit: Permit,
                                previewOwner: NSRunningApplication? = nil) -> Result<[Entry], Failure> {
        send(.allIDs, pid: pid, permit: permit, expectedBrowser: previewOwner,
             beforeDispatch: { previewOwner == nil || WindowPreviewConsent.allowsCapture }).flatMap { reply in
            guard let list = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
                  list.descriptorType == DescType(typeAEList) else { return .failure(.invalidReply) }
            var entries: [Entry] = []
            var seen: Set<Int32> = []
            for index in 0..<list.numberOfItems {
                guard let item = list.atIndex(index + 1), let id = integerID(item),
                      seen.insert(id).inserted else { return .failure(.invalidReply) }
                entries.append(Entry(id: id, selector: item))
            }
            return .success(entries)
        }
    }

    static func frontWindowID(pid: pid_t, permit: Permit) -> Result<Int32, Failure> {
        send(.frontID, pid: pid, permit: permit).flatMap { reply in
            guard let item = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)), let id = integerID(item) else {
                return .failure(.invalidReply)
            }
            return .success(id)
        }
    }

    static func pickerTitle(id: Int32, owner: NSRunningApplication, permit: Permit) -> String? {
        let pid = owner.processIdentifier
        guard id > 0, WindowTitleConsent.enabled, permit.allows(pid), !owner.isTerminated else { return nil }
        for request in [Request.pickerTabTitle(id), .pickerWindowTitle(id)] {
            let result = send(request, pid: pid, permit: permit, expectedBrowser: owner)
            switch result {
            case .success(let reply):
                guard WindowTitleConsent.enabled, permit.allows(pid), !owner.isTerminated else { return nil }
                if let title = nonblankText(reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))) { return title }
            case .failure(.event(let status)) where status == errAENoSuchObject || status == errAEEventNotHandled:
                continue
            case .failure: return nil
            }
        }
        return nil
    }

    static func nonblankText(_ descriptor: NSAppleEventDescriptor?) -> String? {
        guard let descriptor,
              [typeUnicodeText, typeUTF8Text, typeChar, typeUTF16ExternalRepresentation].contains(descriptor.descriptorType),
              let text = descriptor.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    static func raise(id: Int32, pid: pid_t, permit: Permit, whileFocusIsCurrent: () -> Bool) -> Result<Void, Failure> {
        guard id > 0 else { return .failure(.invalidDescriptor) }
        guard permit.allows(pid) else { return .failure(.permission(OSStatus(errAEEventNotPermitted))) }
        guard let browser = trustedBrowser(pid: pid) else { return .failure(.browserUnavailable) }
        return entries(pid: pid, permit: permit).flatMap { entries in
            guard let entry = entries.first(where: { $0.id == id }) else { return .failure(.event(OSStatus(errAENoSuchObject))) }
            return send(.select(entry.selector), pid: pid, permit: permit, expectedBrowser: browser,
                        beforeDispatch: whileFocusIsCurrent).map { _ in () }
        }
    }

    // Chrome evaluates the name comparison locally. Only the selected title
    // and frame, plus numeric IDs of matching windows, reach the preview lookup.
    static func previewIdentity(id: Int32, owner: NSRunningApplication, permit: Permit) -> (title: String, frame: CGRect)? {
        let pid = owner.processIdentifier
        guard WindowPreviewConsent.allowsCapture, permit.allows(pid), !owner.isTerminated,
              let windows = try? entries(pid: pid, permit: permit, previewOwner: owner).get(),
              let selected = windows.first(where: { $0.id == id }),
              let reply = try? send(.previewTitle(selected.selector), pid: pid, permit: permit, expectedBrowser: owner).get(),
              let item = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
              [typeUnicodeText, typeUTF8Text, typeChar, typeUTF16ExternalRepresentation].contains(item.descriptorType),
              let title = item.stringValue, !title.isEmpty,
              let matches = try? send(.previewIDsNamed(title), pid: pid, permit: permit, expectedBrowser: owner).get(),
              let ids = matches.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)),
              ids.descriptorType == DescType(typeAEList), ids.numberOfItems == 1, let only = ids.atIndex(1),
              integerID(only) == id,
              let position = try? send(.previewBounds(selected.selector), pid: pid, permit: permit, expectedBrowser: owner).get(),
              let rectangle = position.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)), let frame = previewBounds(rectangle),
              !owner.isTerminated, permit.allows(pid), WindowPreviewConsent.allowsCapture else { return nil }
        return (title, frame)
    }

    // Chrome's scripting dictionary defines window bounds as a QuickDraw Rect.
    // Its signed coordinates use the top-left of the primary screen as origin.
    static func previewBounds(_ descriptor: NSAppleEventDescriptor) -> CGRect? {
        let size = 4 * MemoryLayout<Int16>.size
        guard descriptor.descriptorType == DescType(typeQDRectangle), let value = descriptor.aeDesc,
              AEGetDescDataSize(value) == size else { return nil }
        var words = [Int16](repeating: 0, count: 4)
        let error = words.withUnsafeMutableBytes { AEGetDescData(value, $0.baseAddress!, size) }
        let top = Int(words[0]), left = Int(words[1]), bottom = Int(words[2]), right = Int(words[3])
        guard error == noErr, right > left, bottom > top else { return nil }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    static func integerID(_ item: NSAppleEventDescriptor) -> Int32? {
        let textTypes = [typeUnicodeText, typeUTF8Text, typeChar, typeUTF16ExternalRepresentation]
        let integerTypes = [typeSInt16, typeSInt32, typeSInt64, typeUInt32]
        guard textTypes.contains(item.descriptorType) || integerTypes.contains(item.descriptorType),
              let text = item.stringValue, let id = Int32(text), id > 0, String(id) == text else { return nil }
        return id
    }

    private static func specifier(want: OSType, from container: NSAppleEventDescriptor,
                                  form: OSType, selector: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        withExtendedLifetime((container, selector)) {
            guard var from = container.aeDesc?.pointee, var key = selector.aeDesc?.pointee else { return nil }
            var result = AEDesc()
            guard CreateObjSpecifier(want, &from, form, &key, false, &result) == noErr else { return nil }
            return NSAppleEventDescriptor(aeDescNoCopy: &result)
        }
    }

    private static func windowNameEquals(_ title: String) -> NSAppleEventDescriptor? {
        guard let examined = NSAppleEventDescriptor(descriptorType: DescType(typeObjectBeingExamined), bytes: nil, length: 0),
              let name = specifier(want: OSType(typeProperty), from: examined, form: OSType(formPropertyID),
                                   selector: NSAppleEventDescriptor(typeCode: OSType(pName))) else { return nil }
        let value = NSAppleEventDescriptor(string: title)
        return withExtendedLifetime((name, value)) {
            guard var left = name.aeDesc?.pointee, var right = value.aeDesc?.pointee else { return nil }
            var result = AEDesc()
            guard CreateCompDescriptor(OSType(kAEEquals), &left, &right, false, &result) == noErr else { return nil }
            return NSAppleEventDescriptor(aeDescNoCopy: &result)
        }
    }

    private static func send(_ request: Request, pid: pid_t, permit: Permit,
                             expectedBrowser: NSRunningApplication? = nil,
                             beforeDispatch: () -> Bool = { true }) -> Result<NSAppleEventDescriptor, Failure> {
        let denied = Failure.permission(OSStatus(errAEEventNotPermitted))
        func authorized() -> Bool {
            permit.allows(pid) && (!request.requiresCaptureConsent || WindowPreviewConsent.allowsCapture) &&
                (!request.requiresTitleConsent || WindowTitleConsent.enabled)
        }
        guard authorized() else { return .failure(denied) }
        let isWrite = request.eventID == AEEventID(kAESetData)
        guard let app = trustedBrowser(pid: pid, revalidate: isWrite) else { return .failure(.browserUnavailable) }
        if let expectedBrowser, expectedBrowser.isTerminated || expectedBrowser != app { return .failure(.browserUnavailable) }
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        guard let address = target.aeDesc, !app.isTerminated else { return .failure(.browserUnavailable) }
        let permission = AEDeterminePermissionToAutomateTarget(address, AEEventClass(kAECoreSuite), request.eventID, false)
        guard permission == noErr else { return .failure(.permission(permission)) }
        guard let event = request.event(target: target) else { return .failure(.invalidDescriptor) }
        // Preflight and the preceding read can take time. Re-check the picker
        // generation and user opt-in at dispatch, including for the write.
        guard !app.isTerminated, NSRunningApplication(processIdentifier: pid) == app else { return .failure(.browserUnavailable) }
        guard authorized() else { return .failure(denied) }
        guard beforeDispatch() else { return .failure(.event(OSStatus(userCanceledErr))) }
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
            guard authorized(), !app.isTerminated else { return .failure(denied) }
            let error = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value ?? noErr
            return error == noErr ? .success(reply) : .failure(.event(error))
        } catch {
            return .failure(.event(OSStatus(clamping: (error as NSError).code)))
        }
    }
}
