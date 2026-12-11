import CoreGraphics

enum ChromeWindowOrder {
    enum Visibility { case selected, covered, unknown }

    // Check the target itself and the parts shared with other browser windows.
    // A partial overlap is enough to determine which one is on top after a raise.
    static func commitPoints(in frame: CGRect, siblings: [CGRect], screens: [CGRect]) -> [CGPoint] {
        guard frame.isFiniteWindowFrame else { return [] }
        var points: [CGPoint] = []
        func add(_ point: CGPoint) {
            if !points.contains(point) { points.append(point) }
        }
        for screen in screens {
            let visible = frame.intersection(screen)
            guard !visible.isEmpty else { continue }
            let mid = CGPoint(x: visible.midX, y: visible.midY)
            add(mid)
            // A titlebar hit can identify the window even if the web view
            // doesn't expose its containing AX window.
            add(CGPoint(x: mid.x, y: min(visible.minY + 16, mid.y)))
            for sibling in siblings where sibling.isFiniteWindowFrame {
                let overlap = visible.intersection(sibling)
                // Avoid rounded corners and tiny intersections at a window edge.
                if overlap.width >= 20 && overlap.height >= 20 && !overlap.isNull {
                    add(CGPoint(x: overlap.midX, y: overlap.midY))
                }
            }
        }
        return points
    }

    static func commitVisibility<ID: Hashable>(target: ID, siblings: Set<ID>, hits: [ID?]) -> Visibility {
        let windows = hits.compactMap { $0 }
        if windows.contains(where: siblings.contains) { return .covered }
        return windows.contains(target) ? .selected : .unknown
    }

    static func probePoints(in frame: CGRect) -> [CGPoint] {
        guard frame.width >= 100, frame.height >= 40, frame.isFiniteWindowFrame else { return [] }
        // A cascade may leave the rear titlebar exposed. These points lie
        // inside any rectangular overlap covering at least 90% of this frame.
        return [(0.20, 0.20), (0.50, 0.38), (0.78, 0.65)].map { x, y in
            CGPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y)
        }
    }

    static func coveringWindow<ID: Hashable>(reported: ID, frame: CGRect, hits: [ID?],
                                             siblingFrame: (ID) -> CGRect?) -> ID? {
        guard hits.count >= 2, let firstHit = hits.first, let sibling = firstHit, sibling != reported,
              hits.allSatisfy({ $0 == sibling }), frame.isFiniteWindowFrame,
              let otherFrame = siblingFrame(sibling), otherFrame.isFiniteWindowFrame else { return nil }
        let overlap = frame.intersection(otherFrame)
        guard !overlap.isEmpty,
              overlap.width * overlap.height >= 0.9 * frame.width * frame.height else { return nil }
        return sibling
    }
}

private extension CGRect {
    var isFiniteWindowFrame: Bool {
        !isNull && !isInfinite && origin.x.isFinite && origin.y.isFinite &&
            size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }
}
