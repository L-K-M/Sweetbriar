import Foundation

/// The rows to remove from a list and insert into it to turn one id
/// index into another, so a table keeps the cells of the rows that stay
/// (spec/08 "Message list").
public struct RowEdits: Sendable, Equatable {
    /// Ranks in the old index.
    public let removed: IndexSet
    /// Ranks in the new index.
    public let inserted: IndexSet

    /// Past this many rows between the first and the last change, a
    /// table reloads as fast as it edits.
    static let widestChange = 500

    /// Nil when the change is too wide to be worth editing row by row.
    public init?(from old: [Int64], to new: [Int64]) {
        let shorter = min(old.count, new.count)
        var top = 0
        while top < shorter, old[top] == new[top] { top += 1 }
        var bottom = 0
        while bottom < shorter - top, old[old.count - 1 - bottom] == new[new.count - 1 - bottom] {
            bottom += 1
        }

        let oldChange = old[top..<(old.count - bottom)]
        let newChange = new[top..<(new.count - bottom)]
        guard max(oldChange.count, newChange.count) <= Self.widestChange else { return nil }
        var removed = IndexSet()
        var inserted = IndexSet()
        for change in Array(newChange).difference(from: Array(oldChange)) {
            switch change {
            case .remove(let offset, _, _): removed.insert(top + offset)
            case .insert(let offset, _, _): inserted.insert(top + offset)
            }
        }
        self.removed = removed
        self.inserted = inserted
    }
}
