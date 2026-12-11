import Foundation

@main
@MainActor
enum WindowTitleTests {
    static func main() async {
        checkSanitization()
        await checkOrder()
        await checkDismissalAndReplacement()
        await checkPermission()
        print("Window title ordering, cancellation, permission and label checks passed")
    }

    private static func waitFor(_ condition: () -> Bool, _ message: String) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        precondition(condition(), message)
    }

    private static func checkSanitization() {
        typealias Loader = WindowTitleLoader<Int>
        precondition(Loader.label("  \t\n ") == nil)
        precondition(Loader.label("\u{0001}\u{202E}\u{2069}") == nil)
        precondition(Loader.label("  Draft\n\t appendix  ") == "Draft appendix")
        precondition(Loader.label("Title\u{0001}\u{0085}\u{202E}safe\u{2069}\u{200F}") == "Title safe")
        precondition(Loader.label("Résumé 窗口 📄") == "Résumé 窗口 📄")
        let prefix = String(repeating: "x", count: 158) + "👩🏽‍💻"
        precondition(Loader.label(prefix + "!") == prefix + "!")
        let shortened = Loader.label(prefix + String(repeating: "x", count: 8_000))!
        precondition(shortened == prefix + "…" && shortened.count == 160)
    }

    private static func checkOrder() async {
        let loader = WindowTitleLoader<Int>()
        let ids = [41, 13, 25, 62]
        var reads: [Int] = []
        var inFlight = 0
        var results: [Int: String] = [:]
        loader.show(ids, startingAt: 2, allowed: { true }, read: { id in
            inFlight += 1
            precondition(inFlight == 1)
            reads.append(id)
            try? await Task.sleep(for: .milliseconds(2))
            inFlight -= 1
            return id == 13 ? nil : "  Window\n\(id)  "
        }, display: { index, value in
            precondition(ids.indices.contains(index) && results[index] == nil)
            results[index] = value
        })
        await waitFor({ reads.count == ids.count && inFlight == 0 && results.count == 3 }, "Missing title reads")
        precondition(reads == [25, 62, 41, 13])
        precondition(results == [0: "Window 41", 2: "Window 25", 3: "Window 62"])
        loader.clear()
    }

    private static func checkDismissalAndReplacement() async {
        let loader = WindowTitleLoader<Int>()
        var release: CheckedContinuation<String?, Never>?
        var returned = false
        var seen: [String] = []
        var reads: [Int] = []
        loader.show([500], startingAt: 0, allowed: { true }, read: { id in reads.append(id); return "Dismissed" },
                    display: { _, title in seen.append(title) })
        loader.clear()
        await Task.yield()
        precondition(reads.isEmpty && seen.isEmpty)
        loader.show([101, 102, 103], startingAt: 1, allowed: { true }, read: { id in
            reads.append(id)
            let title = await withCheckedContinuation { release = $0 }
            returned = true
            return title
        }, display: { _, title in seen.append(title) })
        await waitFor({ release != nil }, "First title read did not start")
        loader.clear()
        loader.show([7], startingAt: 0, allowed: { true }, read: { _ in "Current" },
                    display: { _, title in seen.append(title) })
        release?.resume(returning: "Dismissed")
        await waitFor({ returned && seen.contains("Current") }, "Replacement title read did not finish")
        await Task.yield()
        precondition(reads == [102] && seen == ["Current"])
        loader.clear()
    }

    private static func checkPermission() async {
        let loader = WindowTitleLoader<Int>()
        var permitted = false
        var reads: [Int] = []
        var release: CheckedContinuation<String?, Never>?
        var finished = false
        var displayed: [String] = []
        loader.show([1], startingAt: 0, allowed: { permitted }, read: { id in reads.append(id); return "Denied" },
                    display: { _, title in displayed.append(title) })
        try? await Task.sleep(for: .milliseconds(30))
        precondition(reads.isEmpty && displayed.isEmpty)
        permitted = true
        loader.show([2, 3], startingAt: 0, allowed: { permitted }, read: { id in
            reads.append(id)
            let title = await withCheckedContinuation { release = $0 }
            finished = true
            return title
        }, display: { _, title in displayed.append(title) })
        await waitFor({ release != nil }, "Allowed title read did not start")
        permitted = false
        release?.resume(returning: "Revoked")
        await waitFor({ finished }, "Revoked read did not finish")
        await Task.yield()
        precondition(reads == [2] && displayed.isEmpty)
        loader.clear()
    }
}
