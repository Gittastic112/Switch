import Foundation

enum WindowTitleConsent {
    static let key = "showWindowTitles"

    static var enabled: Bool {
        guard let domain = Bundle.main.bundleIdentifier,
              let stored = UserDefaults.standard.persistentDomain(forName: domain)?[key] as? NSNumber,
              CFGetTypeID(stored) == CFBooleanGetTypeID() else { return false }
        return stored.boolValue
    }
}
