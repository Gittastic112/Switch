import AppKit
import ScreenCaptureKit

@MainActor
enum WindowPreview {
    static func image(for window: PickerWindow, using access: PickerWindowAccess) async -> CGImage? {
        let owner = window.owner
        let pid = owner.processIdentifier
        func permitted() -> Bool {
            !Task.isCancelled && WindowPreviewConsent.allowsCapture && !owner.isTerminated &&
                NSRunningApplication(processIdentifier: pid) == owner
        }
        guard permitted(), let identity = await access.previewIdentity(for: window),
              permitted() else { return nil }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false),
              permitted() else { return nil }
        // ScreenCaptureKit returns a catalog. Inspect title metadata only for
        // layer-zero windows of this app, then capture one matched window.
        let candidates = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
        let descriptors = candidates.map {
            WindowPreviewMatch(number: $0.windowID, owner: pid, title: $0.title, frame: $0.frame, layer: $0.windowLayer)
        }
        guard let number = WindowPreviewMatch.find(owner: pid, title: identity.title, frame: identity.frame, in: descriptors),
              let selected = candidates.first(where: { $0.windowID == number }), permitted() else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: selected)
        let config = SCStreamConfiguration()
        let scale = min(1, 720 / selected.frame.width, 440 / selected.frame.height)
        config.width = max(1, Int((selected.frame.width * scale).rounded()))
        config.height = max(1, Int((selected.frame.height * scale).rounded()))
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        guard permitted(),
              let pixels = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
              permitted(), let final = await access.previewIdentity(for: window),
              final.title == identity.title, final.frame == identity.frame, permitted() else { return nil }
        return pixels
    }
}
