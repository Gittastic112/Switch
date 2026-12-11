import Darwin

@MainActor
protocol LiveTrial: AnyObject {
    var eligiblePIDs: Set<pid_t>? { get }
    var usesChromeScripting: Bool { get }
    func start(isOptionTab: @escaping () -> Bool, requestAccess: @escaping () -> Void,
               pickerState: @escaping () -> (visible: Bool, selectedIndex: Int?, itemCount: Int),
               highlightedWindow: @escaping () -> WindowID?, restartPicker: @escaping () -> Void,
               highlightedChromeScriptID: @escaping () -> Int32?)
    func receivedShortcut() -> Bool
    func recordAttempt(windowCount: Int, outcome: String)
    func recordDiscovery(_ evidence: [String: Any])
}
