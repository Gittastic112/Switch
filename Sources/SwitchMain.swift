import AppKit
import ApplicationServices

@main
struct SwitchMain {
    @MainActor static func main() {
        var arguments = Array(CommandLine.arguments.dropFirst())
        if let first = arguments.first, first.range(of: #"^-psn_[0-9]+_[0-9]+$"#, options: .regularExpression) != nil {
            arguments.removeFirst()
        }
        if arguments == ["--check"] {
            let access = AXIsProcessTrusted() ? "granted" : "not granted"
            print("Switch is runnable. Accessibility for this process is " + access + ".")
            #if !SWITCH_LIVE_TESTS
            print(WindowTitleConsent.enabled ? "Window titles are on." : "Window titles are off.")
            if WindowPreviewConsent.enabled {
                print(CGPreflightScreenCaptureAccess() ? "Window previews are enabled and screen access is granted." :
                    "Window previews are enabled but screen access is unavailable.")
            } else { print("Window previews are off.") }
            if ChromeScriptWindows.userEnabled {
                let chrome = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome")
                    .first { ChromeScriptWindows.isTrustedBrowser(pid: $0.processIdentifier) }
                if let chrome {
                    switch ChromeScriptWindows.checkPermission(pid: chrome.processIdentifier, prompt: false) {
                    case .success: print("Chrome Automation is enabled and granted.")
                    case .failure: print("Chrome Automation is enabled but permission is unavailable.")
                    }
                } else { print("Chrome Automation is enabled. Start Google Chrome to check permission.") }
            } else { print("Chrome Automation is off.") }
            #endif
            return
        }
        let trial: LiveTrial?
        #if SWITCH_LIVE_TESTS
        guard let requested = FixtureTrial.requested(arguments: arguments) else {
            fputs("Switch Live Tests requires a supported trial flag and a private trial directory.\n", stderr)
            exit(EX_USAGE)
        }
        trial = requested
        #else
        guard arguments.isEmpty else {
            fputs("Unsupported Switch arguments.\n", stderr)
            exit(EX_USAGE)
        }
        trial = nil
        #endif
        let app = NSApplication.shared
        let delegate = AppDelegate(trial: trial)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
