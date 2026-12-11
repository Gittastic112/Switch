import AppKit
import ApplicationServices

/// Observe only the eligible foreground application. The callback reads the
/// identity of the current window, never the contents of the notifying element.
@MainActor
final class FocusObserver: NSObject {
    enum Change { case focus, space }

    private var observer: AXObserver?
    private var pid: pid_t?
    private let changed: (Change) -> Void

    init(changed: @escaping (Change) -> Void) {
        self.changed = changed
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(appChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(spaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    @objc private func appChanged(_ notification: Notification) { changed(.focus) }
    @objc private func spaceChanged(_ notification: Notification) { changed(.space) }

    func watch(app: NSRunningApplication?) {
        guard pid != app?.processIdentifier || observer == nil else { return }
        removeAXObserver()
        guard let app else { return }
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        var candidate: AXObserver?
        let status = AXObserverCreate(app.processIdentifier, { _, _, _, context in
            guard let context else { return }
            let tracker = Unmanaged<FocusObserver>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { tracker.changed(.focus) }
        }, &candidate)
        guard status == .success, let candidate else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(candidate, owner, kAXFocusedWindowChangedNotification as CFString, context)
        if app.bundleIdentifier == "com.google.Chrome" {
            AXObserverAddNotification(candidate, owner, kAXMainWindowChangedNotification as CFString, context)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(candidate), .commonModes)
        observer = candidate
        pid = app.processIdentifier
    }

    private func removeAXObserver() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        pid = nil
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        removeAXObserver()
    }
}
