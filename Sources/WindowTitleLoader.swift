import Foundation

@MainActor
final class WindowTitleLoader<ID: Hashable> {
    private var task: Task<Void, Never>?

    func show(_ ids: [ID], startingAt index: Int, allowed: @escaping () -> Bool,
              read: @escaping (ID) async -> String?, display: @escaping (Int, String) -> Void) {
        clear()
        guard ids.indices.contains(index), allowed() else { return }
        task = Task {
            // Read one window at a time, starting with the one the user sees highlighted.
            for offset in ids.indices {
                let row = (index + offset) % ids.count
                guard !Task.isCancelled, allowed() else { return }
                let raw = await read(ids[row])
                guard !Task.isCancelled, allowed() else { return }
                if let raw, let name = Self.label(raw) { display(row, name) }
                await Task.yield()
            }
        }
    }

    func clear() {
        task?.cancel()
        task = nil
    }

    static func label(_ value: String) -> String? {
        var text = ""
        var space = false
        var shortened = false
        for (index, scalar) in value.unicodeScalars.enumerated() {
            if index == 4096 { shortened = true; break }
            switch scalar.value {
            case 0x061C, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069:
                continue
            default:
                if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control {
                    space = !text.isEmpty
                } else {
                    if space { text.append(" "); space = false }
                    text.unicodeScalars.append(scalar)
                }
            }
        }
        guard !text.isEmpty else { return nil }
        return shortened || text.count > 160 ? String(text.prefix(159)) + "…" : text
    }
}
