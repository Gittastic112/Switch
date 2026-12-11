import ApplicationServices
import Foundation

@main
struct WindowIdentityTests {
    static func main() {
        precondition(WindowAccess.localDocumentName("file:///tmp/Financial%20Report%20%232.pdf") == "Financial Report #2.pdf")
        precondition(WindowAccess.localDocumentName(URL(fileURLWithPath: "/NeverRead/Café.xlsx")) == "Café.xlsx")
        precondition(WindowAccess.localDocumentName("file://localhost/private/a.txt") == "a.txt")
        for invalid in ["https://host/a.txt", "smb://host/a.txt", "file://host/a", "file://localhost:50/a", "file:////host/a",
                        "file:///tmp/%2Fhidden", "file:///tmp/%00hidden", "file:///tmp/..", "file:///tmp/", "relative.txt"] {
            precondition(WindowAccess.localDocumentName(invalid) == nil)
        }
        precondition(WindowAccess.localDocumentName(nil) == nil)
        precondition(WindowAccess.documentCaption("/Users/example/Reports/Memo.pdf") == "Memo.pdf")
        precondition(WindowAccess.documentCaption("file:///Users/example/Memo%20rev1.pdf") == "Memo rev1.pdf")
        precondition(WindowAccess.documentCaption("Editor | Memo: rev 1") == "Editor | Memo: rev 1")
        precondition(WindowAccess.documentCaption("file://remote/private/report") == nil)
        // These synthetic AX handles support CF equality and hashing without
        // querying a running application or requiring Accessibility approval.
        let first = WindowID(pid: 31001, element: AXUIElementCreateApplication(31001))!
        let second = WindowID(pid: 31002, element: AXUIElementCreateApplication(31002))!
        let freshFirst = WindowID(pid: 31001, element: AXUIElementCreateApplication(31001))!
        let editor = WindowID(pid: 31003, element: AXUIElementCreateApplication(31003))!
        precondition(first == freshFirst && Set([first, freshFirst, second, editor]).count == 3)
        precondition(WindowID(pid: 31002, element: first.element) == nil)
        precondition(WindowID(pid: 0, element: first.element) == nil)
        precondition(WindowAccess.permitsFocus(from: 1, to: 2, frontmost: 1))
        precondition(WindowAccess.permitsFocus(from: 1, to: 2, frontmost: 2))
        precondition(!WindowAccess.permitsFocus(from: 1, to: 2, frontmost: 3))
        precondition(!WindowAccess.permitsFocus(from: 2, to: 2, frontmost: 1))
        precondition(!WindowAccess.permitsFocus(from: 1, to: 2, frontmost: nil))
        precondition(WindowAccess.isChromeWindowSubrole(kAXStandardWindowSubrole))
        precondition(WindowAccess.isChromeWindowSubrole(kAXDialogSubrole))
        precondition(!WindowAccess.isChromeWindowSubrole(kAXUnknownSubrole))
        precondition(!WindowAccess.isChromeWindowSubrole(nil))

        // A genuine window observed in another Space stays selectable when a
        // subsequent nonempty AXWindows list names only its sibling.
        var history = ChromeWindowHistory<WindowID>()
        precondition(history.remember(first))
        precondition(!history.remember(freshFirst))
        precondition(history.retained(alongside: [second], stillOpen: { $0 == first }) == [first])
        precondition(history.ids == [first, second])
        // A temporary failure to enumerate the owner preserves both handles.
        precondition(history.retained(alongside: [], stillOpen: { _ in true }) == [first, second])
        // Positive closure drops the missing handle but leaves the sibling.
        precondition(history.retained(alongside: [second], stillOpen: { _ in false }).isEmpty)
        precondition(history.ids == [second])
        precondition(history.retained(alongside: [second, second], stillOpen: { _ in false }).isEmpty)
        precondition(history.ids == [second])

        // Chrome may report the rear window as focused when both maximized
        // windows occupy the same frame. Probe results identify the window
        // covering it, even though the frames alone are indistinguishable.
        let frame = CGRect(x: 30, y: 50, width: 1000, height: 700)
        func cover(_ hits: [WindowID?], sibling: CGRect = frame, reported: CGRect = frame) -> WindowID? {
            ChromeWindowOrder.coveringWindow(reported: first, frame: reported, hits: hits) { id in
                id == second ? sibling : nil
            }
        }
        precondition(cover([second, second, second]) == second)
        precondition(cover([second, second], sibling: frame.offsetBy(dx: 40, dy: 10)) == second)
        precondition(cover([first, first, first]) == nil)
        precondition(cover([second]) == nil)
        precondition(cover([second, nil, second]) == nil)
        precondition(cover([second, first, second]) == nil)
        precondition(cover([editor, editor, editor]) == nil)
        precondition(cover([second, second], sibling: frame.offsetBy(dx: 150, dy: 0)) == nil)
        precondition(cover([second, second], sibling: frame.offsetBy(dx: 1100, dy: 0)) == nil)
        precondition(cover([second, second], reported: .zero) == nil)
        let probes = ChromeWindowOrder.probePoints(in: frame)
        precondition(probes.count == 3 && Set(probes.map(\.x)).count == 3)
        precondition(probes.allSatisfy { frame.contains($0) })
        for offset in [CGPoint(x: 25, y: 30), CGPoint(x: -25, y: -30)] {
            let cascaded = frame.offsetBy(dx: offset.x, dy: offset.y)
            precondition(probes.allSatisfy(cascaded.contains),
                         "A rear window's exposed title bar cannot establish that it is in front")
        }
        precondition(ChromeWindowOrder.probePoints(in: .zero).isEmpty)

        // Partial coverage cannot establish the gesture's origin, but a
        // browser sibling above the target contradicts a completed raise.
        let partiallyOver = frame.offsetBy(dx: 150, dy: 0)
        let shared = frame.intersection(partiallyOver)
        let points = ChromeWindowOrder.commitPoints(in: frame, siblings: [partiallyOver], screens: [frame])
        precondition(points.contains(CGPoint(x: shared.midX, y: shared.midY)))
        func commit(_ hits: [WindowID?]) -> ChromeWindowOrder.Visibility {
            ChromeWindowOrder.commitVisibility(target: first, siblings: [second], hits: hits)
        }
        precondition(commit([first, second, first]) == .covered)
        precondition(commit([first, nil, first]) == .selected)
        precondition(commit([nil, nil]) == .unknown)
        precondition(commit([]) == .unknown)
        // A popup or floating dialog is not evidence of another browser in front.
        precondition(commit([editor, first]) == .selected)
        precondition(commit([editor]) == .unknown)
        precondition(ChromeWindowOrder.commitVisibility(target: first, siblings: [], hits: [first]) == .selected)
        let sliver = CGRect(x: frame.maxX - 12, y: frame.minY, width: 12, height: frame.height)
        let edgePoints = ChromeWindowOrder.commitPoints(in: frame, siblings: [], screens: [sliver])
        precondition(!edgePoints.isEmpty && edgePoints.allSatisfy(sliver.contains))
        precondition(ChromeWindowOrder.commitPoints(in: frame, siblings: [partiallyOver],
                                                    screens: [frame.offsetBy(dx: 2000, dy: 0)]).isEmpty)

        var coveredPicker = SwitcherSession<WindowID>()
        let visible = cover([second, second, second]) ?? first
        precondition(coveredPicker.begin(available: [first, second], focused: visible) == first,
                     "The first tap must select the rear Chrome window when AX focus is stale")

        var picker = SwitcherSession<WindowID>()
        picker.noteFocus(editor)
        // All focus observations in a Chrome window refer to the same window.
        // Repeated observations must never create extra stops in the picker.
        for _ in 0..<6 { picker.noteFocus(freshFirst) }
        precondition(picker.begin(available: [first, editor], focused: freshFirst) == editor)
        precondition(picker.ordered == [first, editor])
        picker.cancel()

        // Opening a sibling Chrome window adds exactly one independently
        // selectable item. Crossing to another app keeps both siblings in history.
        picker.noteFocus(second)
        precondition(picker.begin(available: [editor, second, first, freshFirst], focused: second) == first)
        precondition(picker.ordered == [second, first, editor])
        precondition(picker.step() == editor && picker.step() == second)
        picker.cancel()
        precondition(picker.begin(available: [first, editor], focused: editor) == first)
        precondition(picker.ordered == [editor, first], "A closed sibling must disappear on the next gesture")
        print("Window identity and same-app switching tests passed")
    }
}
