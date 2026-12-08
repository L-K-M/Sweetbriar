// The pending mark the reader carries (spec/08 "Reader" Marking read):
// the one shown Proton row, and nothing else.
//
// AppKit only: macOS CI runs it inside the app bundle.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
#if canImport(AppKit)
import AppKit
import SweetbriarBridge
import Testing

@Suite("the reader's pending mark")
@MainActor
struct PendingMarkTests {
    /// One Proton row, as the flag commands see it.
    private func row(_ id: Int64) -> FlagTarget {
        FlagTarget(occurrenceId: id, accountId: "proton-1", unread: true, flagged: false)
    }

    @Test("the one shown row is the pending mark's target")
    func oneRow() {
        let target = MainWindowController.pendingMarkTarget(targets: [row(7)])
        #expect(target?.occurrenceId == 7)
    }

    @Test("several rows leave nothing pending")
    func severalRows() {
        #expect(MainWindowController.pendingMarkTarget(targets: [row(7), row(8)]) == nil)
    }

    @Test("no rows leave nothing pending")
    func noRows() {
        #expect(MainWindowController.pendingMarkTarget(targets: []) == nil)
        #expect(MainWindowController.pendingMarkTarget(targets: nil) == nil)
    }
}
#endif
