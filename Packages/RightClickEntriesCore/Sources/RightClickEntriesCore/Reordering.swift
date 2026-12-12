extension Array where Element: Identifiable {
    /// Moves the elements with `ids`, in list order, in front of `target`, or to the end when
    /// `target` is nil or gone. Dropped in front of one of themselves, they land where that one
    /// was. Returns whether the order changed, so a drop in place needs no undo step.
    @discardableResult
    public mutating func move(_ ids: [Element.ID], before target: Element.ID?) -> Bool {
        let moving = Set(ids)
        let moved = filter { moving.contains($0.id) }
        guard !moved.isEmpty else { return false }
        let order = map(\.id)
        // The first element at or after the target that stays put.
        let next = target.flatMap { target in order.firstIndex(of: target) }
            .flatMap { start in order[start...].first { !moving.contains($0) } }
        var result = filter { !moving.contains($0.id) }
        let destination = next.flatMap { next in result.firstIndex { $0.id == next } } ?? result.endIndex
        result.insert(contentsOf: moved, at: destination)
        guard result.map(\.id) != order else { return false }
        self = result
        return true
    }
}
