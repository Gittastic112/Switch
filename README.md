# Switch

Switch is a native macOS menu-bar app that switches between individual windows, including multiple Chrome windows. Each window keeps its active tab.

## Use the picker

This Mac is configured for **Command + Tab**. A fresh installation starts with **Option + Tab**. Use the modifier shown in the Switch menu.

| Gesture | Result |
| --- | --- |
| Tap and release the shortcut | Return to the last-used window. Tap again to switch back. |
| Hold the modifier and press Tab | Open the picker. Each additional Tab moves forward through windows in recent-use order. |
| Hold the modifier and press Shift + Tab | Move backward. |
| Release the modifier | Bring the highlighted window forward. |
| Press Escape while holding the modifier | Dismiss the picker and keep the current window. |

The list stays in the same order during a hold. The app name and window number distinguish windows with identical titles. When an app refuses a focus change, Switch briefly shows the app and window number beside its menu-bar icon.

## Menu and permissions

Open the app and click its two overlapping rectangles near the clock. macOS hides the menu bar in some full-screen apps until the pointer reaches the top edge. Switch must keep running to handle its shortcut. This Mac’s **Open at Login** entry points to the copy in this folder. [Open Switch.app](build/Switch.app)

| Menu item | What it does |
| --- | --- |
| **Request Accessibility Access** | Enables ordinary window discovery and focus. Grant **Switch** access under **System Settings → Privacy & Security → Accessibility**. |
| **Shortcut** | Choose Option + Tab, Control + Option + Tab, or Command + Tab. If macOS owns Command + Tab, select **Enable Command + Tab Override** and press Command + Tab within 15 seconds to confirm. Changing shortcuts or quitting releases the override. |
| **Find Chrome Windows Across Spaces** | Uses **Automation → Switch → Google Chrome** to find existing full-screen Chrome windows on the first shortcut. With this off, Switch learns the full-screen windows macOS exposes as you visit their Spaces. |
| **Show Window Titles** | Displays the active tab title for each Chrome window when Chrome Automation is available, the filename for documents when available, or the window caption. |
| **Show Window Previews** | Displays a still image when you pause on a highlighted window. Grant **Switch** access under **Privacy & Security → Screen & System Audio Recording**. Duplicate titles, an unavailable window, or a title or bounds mismatch can produce **Preview unavailable**. The tile still works for switching. |

## Build or verify

Requires macOS 14 or later and Apple’s Command Line Tools. From this directory, run `python3 -B Tests/verify_release.py` to verify the installed bundle without replacing it. Run `./build.sh` to test, compile, sign and install a new local build. Relaunch Switch after rebuilding. macOS may ask you to restore permissions for the changed executable.

The `--check` argument reports permissions and enabled title and preview settings without opening the picker or reading window contents. Launch Services and a direct Terminal launch can have different permission contexts.

See the privacy guide for data handling and removal, and the test guide for disposable fixtures and recorded results. [Privacy and removal](SECURITY.md) · [Tests](Tests/README.md)
