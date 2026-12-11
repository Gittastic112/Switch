import CoreGraphics
import Foundation

@MainActor
final class WindowPreviewPresenter<ID: Equatable> {
    private var selected: ID?
    private var task: Task<Void, Never>?

    func select(_ id: ID, delay: Duration = .milliseconds(140),
                allowed: @escaping () -> Bool,
                capture: @escaping () async -> CGImage?,
                display: @escaping (CGImage?, String?) -> Void) {
        guard id != selected else { return }
        clear()
        selected = id
        display(nil, nil)
        task = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, allowed() else { return }
            guard let image = await capture(), !Task.isCancelled, allowed() else {
                if !Task.isCancelled { display(nil, "Preview unavailable") }
                return
            }
            display(image, nil)
            // A user can revoke access while holding the picker open.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard allowed() else { display(nil, "Preview unavailable"); return }
            }
        }
    }

    func clear() {
        task?.cancel()
        task = nil
        selected = nil
    }
}
