@main
struct SwitcherSessionTests {
    static func main() {
        var picker = SwitcherSession<Int>(historyLimit: 4)
        for id in [4, 2, 3, 1] { picker.noteFocus(id) }
        precondition(picker.begin(available: [1, 2, 3, 4, 4], focused: 1) == 3)
        precondition(picker.ordered == [1, 3, 2, 4] && picker.selectedIndex == 1)
        picker.noteFocus(4)
        precondition(picker.begin(available: [5], focused: 5) == 3)
        precondition(picker.step() == 2 && picker.step() == 4 && picker.step() == 1)
        precondition(picker.step(backward: true) == 4)
        picker.cancel()
        precondition(!picker.isActive && picker.finish() == nil && picker.step() == nil)
        precondition(picker.begin(available: [1, 2, 3, 4], focused: 1) == 4)
        precondition(picker.finish() == 4)
        picker.noteFocus(4)
        precondition(picker.begin(available: [1, 2, 3, 4], focused: 4) == 1)
        picker.cancel()
        precondition(picker.begin(available: [1, 2, 3, 4], focused: 4, backward: true) == 2)
        picker.cancel()

        var cancelled = SwitcherSession<Int>()
        for id in [3, 2, 1] { cancelled.noteFocus(id) }
        precondition(cancelled.begin(available: [1, 2, 3], focused: 1) == 2)
        precondition(cancelled.step() == 3)
        cancelled.cancel()
        precondition(cancelled.begin(available: [1, 2, 3], focused: 1) == 2)
        precondition(cancelled.step() == 3 && cancelled.finish() == 3)
        // A refused focus request must leave the last-used target intact.
        precondition(cancelled.begin(available: [1, 2, 3], focused: 1) == 2)

        var bounded = SwitcherSession<Int>(historyLimit: 2)
        for id in [2, 1, 4, 3] { bounded.noteFocus(id) }
        precondition(bounded.begin(available: [1, 2, 3, 4], focused: nil) == 3)
        precondition(bounded.ordered == [3, 4, 1, 2])
        bounded.cancel()
        precondition(bounded.begin(available: [], focused: nil) == nil)
        precondition(bounded.begin(available: [7], focused: 7) == 7 && bounded.step() == 7)

        print("Window selection, recency and cancellation tests passed")
    }
}
