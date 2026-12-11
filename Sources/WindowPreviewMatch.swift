import Foundation

struct WindowPreviewMatch {
    let number: UInt32
    let owner: Int32
    let title: String?
    let frame: CGRect
    let layer: Int

    // A browser scripting ID, an Accessibility handle and a WindowServer
    // number are different identities. Never substitute one for another.
    static func find(owner: Int32, title: String, frame: CGRect, in windows: [Self]) -> UInt32? {
        guard owner > 0, !title.isEmpty else { return nil }
        let matches = windows.filter {
            $0.owner == owner && $0.layer == 0 && $0.title == title
        }
        guard matches.count == 1, let match = matches.first, match.number != 0,
              match.frame.width.isFinite, match.frame.height.isFinite,
              match.frame.width > 0, match.frame.height > 0 else { return nil }
        // AX and ScreenCaptureKit report points in global display coordinates.
        // Tolerate pixel rounding while requiring an independently unique title.
        guard abs(frame.minX - match.frame.minX) <= 1, abs(frame.minY - match.frame.minY) <= 1,
              abs(frame.width - match.frame.width) <= 1, abs(frame.height - match.frame.height) <= 1 else { return nil }
        return match.number
    }
}
