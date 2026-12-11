/// Tracks actual focus between gestures and freezes the picker order for each hold.
struct SwitcherSession<ID: Hashable> {
    private let historyLimit: Int
    private var history: [ID] = []
    private(set) var ordered: [ID] = []
    private(set) var selectedIndex: Int?
    var selected: ID? { selectedIndex.map { ordered[$0] } }
    var isActive: Bool { selectedIndex != nil }

    init(historyLimit: Int = 256) {
        precondition(historyLimit > 0)
        self.historyLimit = historyLimit
    }

    mutating func noteFocus(_ id: ID) {
        guard history.first != id else { return }
        history.removeAll { $0 == id }
        history.insert(id, at: 0)
        if history.count > historyLimit { history.removeLast() }
    }

    @discardableResult
    mutating func begin(available: [ID], focused: ID?, backward: Bool = false) -> ID? {
        guard !isActive else { return selected }
        guard !available.isEmpty else { return nil }
        let availableSet = Set(available)
        if let focused { noteFocus(focused) }

        var seen = Set<ID>()
        ordered = (history.filter(availableSet.contains) + available).filter { seen.insert($0).inserted }
        let hasCurrent = focused.map(availableSet.contains) ?? false
        selectedIndex = backward ? ordered.count - 1 : (hasCurrent && ordered.count > 1 ? 1 : 0)
        return selected
    }

    @discardableResult
    mutating func step(backward: Bool = false) -> ID? {
        guard let index = selectedIndex else { return nil }
        let offset = backward ? ordered.count - 1 : 1
        selectedIndex = (index + offset) % ordered.count
        return selected
    }

    /// The caller records the choice with noteFocus only once its focus request succeeds.
    mutating func finish() -> ID? {
        let result = selected
        cancel()
        return result
    }

    mutating func cancel() {
        ordered.removeAll()
        selectedIndex = nil
    }
}
