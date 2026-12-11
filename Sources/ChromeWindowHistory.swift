/// AXWindows can omit an open window when its Space is inactive. Only keep
/// handles already identified as real windows, in their original discovery order.
struct ChromeWindowHistory<ID: Hashable> {
    private(set) var ids: [ID] = []

    @discardableResult
    mutating func remember(_ id: ID) -> Bool {
        guard !ids.contains(id) else { return false }
        ids.append(id)
        return true
    }

    mutating func retained(alongside current: [ID], stillOpen: (ID) -> Bool) -> [ID] {
        let present = Set(current)
        ids.removeAll { !present.contains($0) && !stillOpen($0) }
        for id in current { remember(id) }
        return ids.filter { !present.contains($0) }
    }
}
