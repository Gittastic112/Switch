import ApplicationServices
import Foundation

enum WindowPreviewConsent {
    static let key = "showWindowPreviews"

    static var enabled: Bool {
        guard let domain = Bundle.main.bundleIdentifier,
              let value = UserDefaults.standard.persistentDomain(forName: domain)?[key] as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    static var allowsCapture: Bool {
        enabled && AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
    }
}
