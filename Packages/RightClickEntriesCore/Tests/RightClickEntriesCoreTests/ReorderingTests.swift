import RightClickEntriesCore
import Testing

struct ReorderingTests {
    private struct Item: Identifiable { let id: Int }

    /// `ids` dropped in front of `target` in 1, 2, 3, 4.
    @Test(arguments: [
        ([1], 3, [2, 1, 3, 4]),        // down
        ([4], 2, [1, 4, 2, 3]),        // up
        ([4], 1, [4, 1, 2, 3]),        // to the front
        ([2], nil, [1, 3, 4, 2]),      // to the end
        ([3, 1], nil, [2, 4, 1, 3]),   // several keep their list order
        ([1], 99, [2, 3, 4, 1]),       // a target that's gone counts as the end
        ([2, 4], 2, [1, 2, 4, 3]),     // in front of one of themselves
    ] as [([Int], Int?, [Int])])
    func movesInFrontOfTheTarget(ids: [Int], target: Int?, expected: [Int]) {
        var items = [1, 2, 3, 4].map(Item.init)
        let moved = items.move(ids, before: target)
        #expect(moved)
        #expect(items.map(\.id) == expected)
    }

    @Test(arguments: [([2], 2), ([2], 3), ([4], nil), ([99], 1), ([], 1)] as [([Int], Int?)])
    func dropInPlaceChangesNothing(ids: [Int], target: Int?) {
        var items = [1, 2, 3, 4].map(Item.init)
        let moved = items.move(ids, before: target)
        #expect(!moved)
        #expect(items.map(\.id) == [1, 2, 3, 4])
    }
}
