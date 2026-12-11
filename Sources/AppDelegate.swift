import AppKit
import ApplicationServices

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let shortcut = GlobalShortcut()
    private let trial: LiveTrial?
    init(trial: LiveTrial?) {
        self.trial = trial
        super.init()
    }

    private lazy var picker = PickerController(shortcut: shortcut, trial: trial) { [weak self] message in
        self?.showPickerResult(message)
    }

    private var item: NSStatusItem!
    private let menu = NSMenu()
    private let statusLine = NSMenuItem()
    private let permissionItem = NSMenuItem()
    private let chromeWindowsItem = NSMenuItem()
    private let previewItem = NSMenuItem()
    private let titlesItem = NSMenuItem()
    private var commandTrialTimer: Timer?
    private var accessTimer: Timer?
    private var hadAccessibility = false
    private var commandTrialFallback = ShortcutChoice.optionTab
    private var shortcutError: String?
    private var actionMessage: String?
    private var feedbackTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Switch windows") {
            image.isTemplate = true
            item.button?.image = image
        } else {
            item.button?.title = "Switch"
        }
        menu.delegate = self
        menu.autoenablesItems = false
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        permissionItem.title = "Request Accessibility Access…"
        permissionItem.target = self
        permissionItem.action = #selector(requestAccess)
        menu.addItem(permissionItem)
        if trial == nil {
            chromeWindowsItem.title = "Find Chrome Windows Across Spaces"
            chromeWindowsItem.target = self
            chromeWindowsItem.action = #selector(toggleChromeWindows)
            menu.addItem(chromeWindowsItem)
            previewItem.title = "Show Window Previews"
            previewItem.target = self
            previewItem.action = #selector(togglePreviews)
            menu.addItem(previewItem)
            titlesItem.title = "Show Window Titles"
            titlesItem.target = self
            titlesItem.action = #selector(toggleTitles)
            menu.addItem(titlesItem)
        }
        menu.addItem(.separator())
        let choices = NSMenu()
        choices.autoenablesItems = false
        for binding in ShortcutChoice.allCases {
            let choice = NSMenuItem(title: binding.name, action: #selector(chooseShortcut(_:)), keyEquivalent: "")
            choice.target = self
            choice.tag = binding.rawValue
            choices.addItem(choice)
        }
        let shortcuts = NSMenuItem(title: "Shortcut", action: nil, keyEquivalent: "")
        shortcuts.submenu = choices
        menu.addItem(shortcuts)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Switch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        item.menu = menu
        let preferred: ShortcutChoice = trial == nil ? ShortcutChoice.preferred(in: .standard) : .optionTab
        if !bindShortcut(preferred, authorizeOverride: { ShortcutChoice.commandFilterApproved(in: .standard) }),
           preferred != .optionTab, bindShortcut(.optionTab) {
            actionMessage = preferred.name + " unavailable · using Option + Tab"
        }
        updateStatus()
        checkAccess()
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(checkAccess), userInfo: nil, repeats: true)
        timer.tolerance = 0.2
        accessTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        trial?.start(isOptionTab: { [weak self] in self?.shortcut.activeChoice == .optionTab },
                     requestAccess: { [weak self] in self?.requestAccess() },
                     pickerState: { [weak self] in self?.picker.observation ?? (false, nil, 0) },
                     highlightedWindow: { [weak self] in self?.picker.trialHighlightedWindow },
                     restartPicker: { [weak self] in
                         self?.picker.stop()
                         self?.picker.start()
                     },
                     highlightedChromeScriptID: { [weak self] in self?.picker.trialHighlightedChromeScriptID })
    }

    func menuWillOpen(_ menu: NSMenu) { updateStatus() }

    private func showPickerResult(_ message: String?) {
        feedbackTask?.cancel()
        feedbackTask = nil
        actionMessage = message
        if message != nil {
            feedbackTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let self else { return }
                self.feedbackTask = nil
                if self.actionMessage == message { self.actionMessage = nil }
                self.updateStatus()
            }
        }
        updateStatus()
    }

    private func updateStatus() {
        let trusted = AXIsProcessTrusted()
        let message: String
        if commandTrialTimer != nil {
            message = "Press Command + Tab within 15 seconds to confirm"
        } else if let shortcutError {
            message = shortcutError
        } else if !trusted {
            message = "Accessibility access required"
        } else {
            message = actionMessage ?? "Ready · " + (shortcut.activeChoice?.name ?? "Choose a shortcut")
        }
        statusLine.title = message
        let notice = commandTrialTimer != nil ? "Press ⌘Tab to confirm" : (feedbackTask == nil ? nil : actionMessage)
        item.button?.title = notice ?? (item.button?.image == nil ? "Switch" : "")
        if item.button?.image != nil { item.button?.imagePosition = notice == nil ? .imageOnly : .imageLeading }
        item.button?.toolTip = "Switch · " + message
        permissionItem.isHidden = trusted
        chromeWindowsItem.state = ChromeScriptWindows.userEnabled ? .on : .off
        previewItem.state = WindowPreviewConsent.enabled ? .on : .off
        titlesItem.state = WindowTitleConsent.enabled ? .on : .off
        previewItem.title = WindowPreviewConsent.enabled && !CGPreflightScreenCaptureAccess()
            ? "Show Window Previews (Screen Recording access needed)" : "Show Window Previews"
        if let choices = menu.item(withTitle: "Shortcut")?.submenu {
            for choice in choices.items {
                guard let binding = ShortcutChoice(rawValue: choice.tag) else { continue }
                let active = binding == shortcut.activeChoice
                choice.state = active ? .on : .off
                choice.title = binding.name + (active ? (shortcut.usesCommandFilter ? " (event filter)" : " (registered shortcut)") : "")
            }
        }
    }

    @objc private func requestAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        updateStatus()
    }

    @objc private func toggleTitles() {
        UserDefaults.standard.set(!WindowTitleConsent.enabled, forKey: WindowTitleConsent.key)
        picker.reset()
        updateStatus()
    }

    @objc private func togglePreviews() {
        if WindowPreviewConsent.enabled {
            UserDefaults.standard.set(false, forKey: WindowPreviewConsent.key)
        } else {
            let alert = NSAlert()
            alert.messageText = "Show a preview of the highlighted window?"
            alert.informativeText = "Switch matches window titles locally and shows one still image while you hold the shortcut. Previews can show private browsing or document content. Switch keeps the image in memory and clears it when you move on. macOS requires Screen Recording access."
            alert.addButton(withTitle: "Enable Previews")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            UserDefaults.standard.set(true, forKey: WindowPreviewConsent.key)
            if !CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess() {
                showAlert(title: "Allow Switch to show previews",
                          detail: "In System Settings → Privacy & Security → Screen & System Audio Recording, enable Switch. Reopen Switch if macOS asks. Window switching works while access is pending.")
            }
        }
        picker.reset()
        updateStatus()
    }

    @objc private func toggleChromeWindows() {
        let defaults = UserDefaults.standard
        let preference = ChromeScriptWindows.preferenceKey
        if ChromeScriptWindows.userEnabled {
            defaults.set(false, forKey: preference)
            picker.reset()
            updateStatus()
            return
        }
        guard let browser = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome")
                .first(where: { !$0.isTerminated }) else {
            showAlert(title: "Open Google Chrome", detail: "Once Chrome is running, choose Find Chrome Windows Across Spaces again.")
            return
        }
        chromeWindowsItem.isEnabled = false
        let pid = browser.processIdentifier
        Task {
            let permission = await Task.detached { ChromeScriptWindows.checkPermission(pid: pid, prompt: true) }.value
            chromeWindowsItem.isEnabled = true
            switch permission {
            case .success:
                defaults.set(true, forKey: preference)
                picker.reset()
            case .failure:
                showAlert(title: "Chrome window access is unavailable",
                          detail: "Enable Google Chrome under Switch in System Settings → Privacy & Security → Automation, then try again.")
            }
            updateStatus()
        }
    }

    @objc private func chooseShortcut(_ sender: NSMenuItem) {
        guard let choice = ShortcutChoice(rawValue: sender.tag) else { return }
        if choice != shortcut.activeChoice { picker.reset() }
        let previous = shortcut.activeChoice
        if bindShortcut(choice, authorizeOverride: confirmCommandFilter) {
            actionMessage = nil
            if choice == .commandTab && (previous != choice || commandTrialTimer != nil) {
                if previous != .commandTab { commandTrialFallback = previous ?? .optionTab }
                commandTrialTimer?.invalidate()
                let timer = Timer(timeInterval: 15, target: self, selector: #selector(commandTrialExpired),
                                  userInfo: nil, repeats: false)
                commandTrialTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            } else {
                finishCommandTrial()
                choice.save(in: .standard, usingCommandFilter: shortcut.usesCommandFilter)
            }
        } else if let issue = shortcutError {
            if previous != nil { shortcutError = nil }
            showAlert(title: "Shortcut unavailable", detail: issue)
        }
        updateStatus()
    }

    private func finishCommandTrial() {
        commandTrialTimer?.invalidate()
        commandTrialTimer = nil
    }

    private func confirmCommandFilter() throws -> Bool {
        guard AXIsProcessTrusted() else { throw GlobalShortcut.RegistrationError.overrideNeedsAccess }
        let alert = NSAlert()
        alert.messageText = "Use Command + Tab for Switch?"
        alert.informativeText = "macOS has claimed this shortcut. Switch can use a global keyboard event filter while this choice is active. The filter receives key events across apps, checks for Command + Tab and Command + Shift + Tab, and passes other keys through. It does not record typing. The native app switcher gives way to Switch for this combination. Choose a different shortcut or quit Switch to release it."
        alert.addButton(withTitle: "Enable Command + Tab Override")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { throw CocoaError(.userCancelled) }
        return true
    }

    @objc private func commandTrialExpired() {
        finishCommandTrial()
        if bindShortcut(commandTrialFallback) {
            actionMessage = "Command + Tab did not reach Switch · using " + commandTrialFallback.name
        } else {
            shortcut.unregister()
        }
        updateStatus()
    }

    @objc private func checkAccess() {
        let trusted = AXIsProcessTrusted()
        if trusted != hadAccessibility {
            hadAccessibility = trusted
            if trusted {
                picker.start()
                if trial == nil, shortcut.activeChoice != .commandTab,
                   ShortcutChoice.preferred(in: .standard) == .commandTab,
                   ShortcutChoice.commandFilterApproved(in: .standard),
                   bindShortcut(.commandTab, authorizeOverride: { ShortcutChoice.commandFilterApproved(in: .standard) }) {
                    actionMessage = nil
                }
                updateStatus()
            } else {
                picker.stop()
                showPickerResult(nil)
            }
        }
        guard shortcut.usesCommandFilter, !trusted || !shortcut.commandFilterIsRunning else { return }
        finishCommandTrial()
        if trusted { picker.reset() }
        shortcut.unregister()
        if bindShortcut(commandTrialFallback) {
            actionMessage = "Command + Tab filter stopped · using " + commandTrialFallback.name
        }
        updateStatus()
    }

    @discardableResult private func bindShortcut(_ choice: ShortcutChoice,
                                                authorizeOverride: () throws -> Bool = { false }) -> Bool {
        do {
            try shortcut.register(choice, authorizeOverride: authorizeOverride) { [weak self] event in
                guard let self else { return }
                if case .step = event, self.commandTrialTimer != nil && choice == .commandTab {
                    self.finishCommandTrial()
                    choice.save(in: .standard, usingCommandFilter: self.shortcut.usesCommandFilter)
                    self.updateStatus()
                }
                self.handle(event)
            }
            shortcutError = nil
            return true
        } catch let error as CocoaError where error.code == .userCancelled {
            shortcutError = nil
            return false
        } catch {
            shortcutError = error.localizedDescription
            return false
        }
    }

    private func handle(_ event: ShortcutEvent) {
        if case .step = event {
            guard trial?.receivedShortcut() != false else {
                shortcut.endGesture()
                picker.receive(.cancel)
                return
            }
            guard AXIsProcessTrusted() else {
                picker.reset()
                if NSApp.modalWindow == nil {
                    let alert = NSAlert()
                    alert.messageText = "Allow Switch to focus windows"
                    alert.informativeText = "Enable Switch under Privacy & Security → Accessibility in System Settings."
                    alert.addButton(withTitle: "Request Access…")
                    alert.addButton(withTitle: "Later")
                    if alert.runModal() == .alertFirstButtonReturn { requestAccess() }
                }
                updateStatus()
                return
            }
        }
        picker.receive(event)
    }

    private func showAlert(title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func applicationWillTerminate(_ notification: Notification) {
        feedbackTask?.cancel()
        finishCommandTrial()
        accessTimer?.invalidate()
        picker.stop()
        shortcut.unregister()
    }
}
