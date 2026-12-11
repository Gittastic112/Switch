# Permissions and local data

| Access | Scope in Switch |
| --- | --- |
| **Accessibility** | Lists eligible application windows, observes focus, and raises the selected window. Switch excludes Apple Passwords, Keychain Access, SecurityAgent and several common password managers. Revoking access clears cached windows and stops observation. |
| **Chrome Automation**, optional | Switch verifies Chrome’s running code against Google’s Developer ID, then addresses that process by PID. It reads window IDs and selects a window by setting its index to one. Titles can read the active tab’s title. Previews can read a window’s name and bounds and check for other windows with that name. macOS grants broader application control than these operations. |
| **Screen & System Audio Recording**, optional | Previews use ScreenCaptureKit to capture one reduced-size still from the highlighted window. Switch matches the process, title and bounds and drops ambiguous matches. Audio is disabled. |

## Keyboard and picker

Option + Tab and Control + Option + Tab use registered macOS shortcuts. If macOS already owns Command + Tab, its optional override uses a global event filter. The filter receives key-down and key-up events, checks for the configured combination, passes other keys through and does not record typing. It activates on later launches only after the user approved it and confirmed delivery. Switch checks the modifier while the picker is open and uses existing modifier-event permission when available. It does not request Input Monitoring.

Window identities and recent focus order stay in memory. When titles are enabled, Switch extracts a filename from a local document URL supplied by Accessibility without opening the file. Picker labels are available to VoiceOver. Closing the picker clears its titles and cancels pending lookups. Changing selection or dismissing the picker also clears the preview. Incognito tab titles and contents may appear while the corresponding feature is on. Desktop sharing or recording by another app can include the visible picker.

Switch saves its shortcut and feature preferences locally. It has no network client, telemetry, updater, background daemon, clipboard export, or image-file output. It runs outside the App Sandbox for cross-app Accessibility access. The release uses Hardened Runtime and the Apple Events entitlement. Its local ad-hoc signature has no Developer ID certificate or notarization ticket. The release verifier checks the signature, entitlements, expected bundle contents, file modes, system dependencies and selected binary imports and capture interfaces. [Release verifier](Tests/verify_release.py)

## Revoke access or remove Switch

Turn a feature off in the Switch menu to stop using it. To revoke its macOS grant, use **System Settings → Privacy & Security** and remove the corresponding entry for **Switch** under **Accessibility**, **Automation → Google Chrome**, or **Screen & System Audio Recording**. To uninstall, remove Switch from **General → Login Items & Extensions → Open at Login**, quit it from its menu, and move its app bundle to the Trash.

The live-test app has a separate identity and its own grants. The everyday app rejects trial arguments and excludes the fixture driver. [Disposable test procedures](Tests/README.md)
