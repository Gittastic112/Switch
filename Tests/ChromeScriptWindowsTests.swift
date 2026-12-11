import AppKit
import Carbon

@main
enum ChromeScriptWindowsTests {
    static func main() {
        precondition(ChromeScriptWindows.chromeRequirement != nil)
        let textID = NSAppleEventDescriptor(string: "271")
        precondition(ChromeScriptWindows.integerID(textID) == 271)
        precondition(ChromeScriptWindows.integerID(NSAppleEventDescriptor(int32: 271)) == 271)
        for value in ["", "-1", "0", "00", "001", " 71", "71.0", "2147483648", "chrome://settings"] {
            precondition(ChromeScriptWindows.integerID(NSAppleEventDescriptor(string: value)) == nil)
        }
        var huge = Int64(Int32.max) + 2
        let outOfRange = NSAppleEventDescriptor(descriptorType: DescType(typeSInt64), bytes: &huge, length: MemoryLayout<Int64>.size)!
        precondition(ChromeScriptWindows.integerID(outOfRange) == nil)
        precondition(ChromeScriptWindows.integerID(.null()) == nil)

        let target = NSAppleEventDescriptor(processIdentifier: 22)
        checkPickerTitles(target)
        let all = ChromeScriptWindows.Request.allIDs.event(target: target)!
        let front = ChromeScriptWindows.Request.frontID.event(target: target)!
        let select = ChromeScriptWindows.Request.select(textID).event(target: target)!
        for event in [all, front, select] {
            precondition(event.eventClass == AEEventClass(kAECoreSuite))
            let direct = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))!
            precondition(direct.descriptorType == DescType(typeObjectSpecifier))
            precondition(direct.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == OSType(typeProperty))
            let window = direct.forKeyword(AEKeyword(keyAEContainer))!
            precondition(window.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == OSType(cWindow))
            precondition(window.forKeyword(AEKeyword(keyAEContainer))?.descriptorType == DescType(typeNull))
            let selector = window.forKeyword(AEKeyword(keyAEKeyData))!
            if event === select {
                precondition(event.eventID == AEEventID(kAESetData))
                precondition(direct.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == OSType(pIndex))
                precondition(window.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue == OSType(formUniqueID))
                precondition(selector.descriptorType == textID.descriptorType && selector.stringValue == "271")
                precondition(event.paramDescriptor(forKeyword: AEKeyword(keyAEData))?.int32Value == 1)
            } else {
                precondition(event.eventID == AEEventID(kAEGetData))
                precondition(direct.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == OSType(pID))
                precondition(window.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue == OSType(formAbsolutePosition))
                precondition(event.paramDescriptor(forKeyword: AEKeyword(keyAEData)) == nil)
                if event === all { precondition(selector.descriptorType == DescType(typeAbsoluteOrdinal)) }
                else { precondition(selector.int32Value == 1) }
            }
        }
        precondition(ChromeScriptWindows.Request.select(NSAppleEventDescriptor(string: "not an ID")).event(target: target) == nil)

        let titleQuery = ChromeScriptWindows.Request.previewTitle(textID)
        let boundsQuery = ChromeScriptWindows.Request.previewBounds(textID)
        let duplicateQuery = ChromeScriptWindows.Request.previewIDsNamed("Disposable Window")
        precondition(titleQuery.requiresCaptureConsent && boundsQuery.requiresCaptureConsent && duplicateQuery.requiresCaptureConsent)
        precondition(!ChromeScriptWindows.Request.allIDs.requiresCaptureConsent)
        precondition(!ChromeScriptWindows.Request.frontID.requiresCaptureConsent)
        precondition(!ChromeScriptWindows.Request.select(textID).requiresCaptureConsent)
        for query in [titleQuery, boundsQuery, duplicateQuery] {
            let event = query.event(target: target)!
            precondition(event.eventID == AEEventID(kAEGetData))
            let property = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))!
            let window = property.forKeyword(AEKeyword(keyAEContainer))!
            precondition(window.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == OSType(cWindow))
            switch query {
            case .previewTitle, .previewBounds:
                let propertyCode: OSType
                if case .previewTitle = query { propertyCode = OSType(pName) } else { propertyCode = OSType(pBounds) }
                precondition(property.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == propertyCode)
                precondition(window.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue == OSType(formUniqueID))
                precondition(window.forKeyword(AEKeyword(keyAEKeyData))?.stringValue == textID.stringValue)
            case .previewIDsNamed:
                precondition(property.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == OSType(pID))
                precondition(window.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue == OSType(formTest))
                let comparison = window.forKeyword(AEKeyword(keyAEKeyData))!
                precondition(comparison.descriptorType == DescType(typeCompDescriptor))
                precondition(comparison.forKeyword(AEKeyword(keyAECompOperator))?.enumCodeValue == OSType(kAEEquals))
                let name = comparison.forKeyword(AEKeyword(keyAEObject1))!
                precondition(name.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == OSType(pName))
                precondition(name.forKeyword(AEKeyword(keyAEContainer))?.descriptorType == DescType(typeObjectBeingExamined))
                precondition(comparison.forKeyword(AEKeyword(keyAEObject2))?.stringValue == "Disposable Window")
            default: preconditionFailure("unexpected preview request")
            }
        }
        precondition(ChromeScriptWindows.Request.previewIDsNamed("").event(target: target) == nil)
        precondition(ChromeScriptWindows.Request.previewTitle(.null()).event(target: target) == nil)
        precondition(ChromeScriptWindows.Request.previewBounds(.null()).event(target: target) == nil)
        func bounds(_ top: Int16, _ left: Int16, _ bottom: Int16, _ right: Int16) -> CGRect? {
            let descriptor = [top, left, bottom, right].withUnsafeBytes {
                NSAppleEventDescriptor(descriptorType: DescType(typeQDRectangle), bytes: $0.baseAddress, length: $0.count)!
            }
            return ChromeScriptWindows.previewBounds(descriptor)
        }
        precondition(bounds(-240, -2000, 560, -500) == CGRect(x: -2000, y: -240, width: 1500, height: 800))
        precondition(bounds(0, -32768, 1, 32767)?.width == 65535)
        precondition(bounds(1, 0, 1, 2) == nil && bounds(0, 10, 9, 1) == nil)
        precondition(ChromeScriptWindows.previewBounds(textID) == nil)
        let truncated = NSAppleEventDescriptor(descriptorType: DescType(typeQDRectangle), bytes: nil, length: 0)!
        precondition(ChromeScriptWindows.previewBounds(truncated) == nil)

        // These cases fail before resolving a PID or sending any Apple Event.
        var sameInstance = true
        var accessibility = true
        let permit = ChromeScriptWindows.Permit(testPIDs: [22], accessibilityTrusted: { accessibility }) { _ in sameInstance }
        precondition(permit.allows(22) && !permit.allows(23) && !permit.allows(0))
        precondition(denied(ChromeScriptWindows.windowIDs(pid: 23, permit: permit)))
        sameInstance = false
        precondition(denied(ChromeScriptWindows.raise(id: 271, pid: 22, permit: permit) { true }))
        sameInstance = true
        accessibility = false
        precondition(!permit.allows(22))
        precondition(denied(ChromeScriptWindows.frontWindowID(pid: 22, permit: permit)))
        precondition(denied(ChromeScriptWindows.raise(id: 271, pid: 22, permit: permit) { true }))
        accessibility = true
        permit.cancel()
        precondition(!permit.allows(22))
        precondition(denied(ChromeScriptWindows.windowIDs(pid: 22, permit: permit)))
        precondition(denied(ChromeScriptWindows.raise(id: 271, pid: 22, permit: permit) { true }))
        print("Chrome Apple Event payload, ID and cancellation checks passed")
    }

    private static func checkPickerTitles(_ target: NSAppleEventDescriptor) {
        for query in [ChromeScriptWindows.Request.pickerTabTitle(271), .pickerWindowTitle(271)] {
            precondition(query.requiresTitleConsent && !query.requiresCaptureConsent)
            let event = query.event(target: target)!
            precondition(event.eventClass == AEEventClass(kAECoreSuite) && event.eventID == AEEventID(kAEGetData))
            precondition(event.paramDescriptor(forKeyword: AEKeyword(keyAEData)) == nil)
            let title = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))!
            precondition(title.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == OSType(typeProperty))
            precondition(title.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == OSType(pName))
            var window = title.forKeyword(AEKeyword(keyAEContainer))!
            if case .pickerTabTitle = query {
                precondition(window.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == OSType(typeProperty))
                precondition(window.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == 0x61635461)
                window = window.forKeyword(AEKeyword(keyAEContainer))!
            }
            precondition(window.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == OSType(cWindow))
            precondition(window.forKeyword(AEKeyword(keyAEContainer))?.descriptorType == DescType(typeNull))
            precondition(window.forKeyword(AEKeyword(keyAEKeyForm))?.enumCodeValue == OSType(formUniqueID))
            precondition(window.forKeyword(AEKeyword(keyAEKeyData))?.stringValue == "271")
        }
        precondition(!ChromeScriptWindows.Request.previewTitle(.null()).requiresTitleConsent)
        precondition(ChromeScriptWindows.Request.pickerTabTitle(0).event(target: target) == nil)
        precondition(ChromeScriptWindows.Request.pickerWindowTitle(-1).event(target: target) == nil)
        precondition(ChromeScriptWindows.nonblankText(.null()) == nil)
        precondition(ChromeScriptWindows.nonblankText(NSAppleEventDescriptor(int32: 4)) == nil)
        precondition(ChromeScriptWindows.nonblankText(NSAppleEventDescriptor(string: "  ")) == nil)
        // Identically titled tabs in separate windows are valid labels.
        for id: Int32 in [1, 2] {
            precondition(ChromeScriptWindows.Request.pickerTabTitle(id).event(target: target) != nil)
            precondition(ChromeScriptWindows.nonblankText(NSAppleEventDescriptor(string: "Quarterly report")) == "Quarterly report")
        }
    }

    private static func denied<T>(_ result: Result<T, ChromeScriptWindows.Failure>) -> Bool {
        if case .failure(.permission(let status)) = result { return status == OSStatus(errAEEventNotPermitted) }
        return false
    }
}
