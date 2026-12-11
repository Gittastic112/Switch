import CoreGraphics
import Foundation

@main
enum WindowPreviewTests {
    @MainActor static func main() async {
        let frame = CGRect(x: -600, y: 100, width: 600, height: 480)
        func window(_ id: UInt32, _ pid: Int32, _ title: String?, _ layer: Int = 0) -> WindowPreviewMatch {
            WindowPreviewMatch(number: id, owner: pid, title: title, frame: frame, layer: layer)
        }
        let windows = [window(100, 20, "One"), window(101, 20, "Two"), window(200, 30, "One"), window(300, 20, "One", 5)]
        func match(_ title: String, _ bounds: CGRect, _ catalog: [WindowPreviewMatch]) -> UInt32? {
            WindowPreviewMatch.find(owner: 20, title: title, frame: bounds, in: catalog)
        }
        precondition(match("One", frame, windows) == 100 && match("Two", frame, windows) == 101)
        precondition(match("One", frame.offsetBy(dx: 0.5, dy: 0), windows) == 100)
        precondition(match("One", frame.offsetBy(dx: 20, dy: 0), windows) == nil)
        precondition(match("One", frame, windows + [window(102, 20, "One")]) == nil)
        precondition(match("One", frame, [window(200, 30, "One")]) == nil)
        precondition(match("One", frame, [window(100, 20, nil)]) == nil)
        precondition(match("", frame, [window(101, 20, "")]) == nil)
        precondition(match("One", frame, [window(0, 20, "One")]) == nil)
        await checkSelectionLifetime()
        print("Selected-window preview identity, cancellation and permission checks passed")
    }

    @MainActor private static func checkSelectionLifetime() async {
        let presenter = WindowPreviewPresenter<Int>()
        let bitmap = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let synthetic = bitmap.makeImage()!
        var allowed = true
        var showingImage = false
        var resumeFirst: CheckedContinuation<CGImage?, Never>?
        presenter.select(1, delay: .zero, allowed: { allowed }, capture: {
            await withCheckedContinuation { resumeFirst = $0 }
        }, display: { image, _ in showingImage = image != nil })
        while resumeFirst == nil { await Task.yield() }
        var completedSecond = false
        presenter.select(2, delay: .zero, allowed: { allowed }, capture: { nil },
                         display: { image, status in showingImage = image != nil; completedSecond = status != nil })
        while !completedSecond { await Task.yield() }
        resumeFirst?.resume(returning: synthetic)
        try? await Task.sleep(for: .milliseconds(15))
        precondition(!showingImage)
        presenter.select(3, delay: .zero, allowed: { allowed }, capture: { synthetic },
                         display: { image, _ in showingImage = image != nil })
        while !showingImage { await Task.yield() }
        allowed = false
        try? await Task.sleep(for: .milliseconds(700))
        precondition(!showingImage)
        var captures = 0
        presenter.select(4, delay: .zero, allowed: { allowed }, capture: { captures += 1; return synthetic },
                         display: { _, _ in })
        try? await Task.sleep(for: .milliseconds(15))
        precondition(captures == 0)
        allowed = true
        presenter.select(5, delay: .milliseconds(50), allowed: { allowed }, capture: { captures += 1; return synthetic },
                         display: { _, _ in })
        presenter.clear()
        try? await Task.sleep(for: .milliseconds(90))
        precondition(captures == 0)
    }
}
