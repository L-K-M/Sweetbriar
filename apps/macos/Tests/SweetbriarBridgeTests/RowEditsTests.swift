// The edits that turn one id index into another (spec/08 "Message
// list": "What a refresh redraws").

import Foundation
import Testing
@testable import SweetbriarBridge

/// `edits` as a table applies them: removals by old rank, then
/// insertions by new rank.
private func apply(_ edits: RowEdits, to old: [Int64], from new: [Int64]) -> [Int64] {
    var rows = old
    for rank in edits.removed.reversed() { rows.remove(at: rank) }
    for rank in edits.inserted { rows.insert(new[rank], at: rank) }
    return rows
}

@Suite("row edits")
struct RowEditsTests {
    @Test func onlyTheRowsThatComeOrGoAreEdited() throws {
        let old: [Int64] = [9, 8, 7, 6, 5]

        let arrival = try #require(RowEdits(from: old, to: [10, 9, 8, 7, 6, 5]))
        #expect(arrival.removed.isEmpty)
        #expect(arrival.inserted == [0])

        let filed = try #require(RowEdits(from: old, to: [9, 6, 5]))
        #expect(filed.removed == [1, 2])
        #expect(filed.inserted.isEmpty)

        let same = try #require(RowEdits(from: old, to: old))
        #expect(same.removed.isEmpty && same.inserted.isEmpty)
    }

    @Test(arguments: [
        ([], [3, 2, 1]), ([3, 2, 1], []), ([1, 2, 3], [3, 2, 1]), ([4, 3, 1], [5, 3, 2, 1]),
        ([5, 5, 4], [5, 4]), ([5, 4], [5, 5, 4]),
    ] as [([Int64], [Int64])])
    func theEditsMakeTheNewIndex(old: [Int64], new: [Int64]) throws {
        let edits = try #require(RowEdits(from: old, to: new))
        #expect(apply(edits, to: old, from: new) == new)
    }

    @Test func aLargeListWithASmallChangeIsEdited() throws {
        let old = (0 ..< 100_000).map { Int64(100_000 - $0) }
        var new = old
        new.remove(at: 60_000)
        new.insert(200_000, at: 59_900)

        let edits = try #require(RowEdits(from: old, to: new))

        #expect(edits.removed == [60_000])
        #expect(edits.inserted == [59_900])
    }

    @Test func aWideChangeIsLeftToAReload() {
        let old = (0 ..< 2_000).map { Int64($0) }
        #expect(RowEdits(from: old, to: old.reversed()) == nil)
        #expect(RowEdits(from: [], to: old) == nil)
    }
}
