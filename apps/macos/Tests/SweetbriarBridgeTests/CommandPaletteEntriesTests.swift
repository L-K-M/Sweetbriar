// The command palette's ranking (spec/08 "Command palette"): every
// typed word, case and diacritics aside, word starts first, then
// places before commands.

import Foundation
import Testing
@testable import SweetbriarBridge

private func place(_ title: String, _ secondaryText: String = "") -> CommandPaletteEntry<Int> {
    CommandPaletteEntry(kind: .place, title: title, secondaryText: secondaryText, payload: 0)
}

private func command(
    _ title: String, _ secondaryText: String = "", _ shortcut: String = ""
) -> CommandPaletteEntry<Int> {
    CommandPaletteEntry(
        kind: .command, title: title, secondaryText: secondaryText, shortcut: shortcut, payload: 1)
}

private let all = [
    command("Reply", "Message", "⌘R"),
    place("Inbox", "Work"),
    command("Insert Image…", "Edit"),
    place("Archive", "Home"),
    command("Minimize", "Window"),
]

@Suite("command palette entries")
struct CommandPaletteEntriesTests {
    @Test func anEmptyFieldListsPlacesBeforeCommandsInOrder() {
        let ranked = CommandPaletteEntries.ranked(all, query: "")
        #expect(ranked.map(\.title) == ["Inbox", "Archive", "Reply", "Insert Image…", "Minimize"])
    }

    @Test func everyTypedWordMustMatchTheTitleOrTheSecondaryText() {
        let titles = { CommandPaletteEntries.ranked(all, query: $0).map(\.title) }
        #expect(titles("in") == ["Inbox", "Insert Image…", "Minimize"])
        #expect(titles("in work") == ["Inbox"])
        #expect(titles("message reply") == ["Reply"])
        #expect(titles("home") == ["Archive"])
        #expect(titles("office reply").isEmpty)
    }

    @Test func matchesAtTheStartOfAWordComeFirst() {
        // The command starts a word with "in"; the place holds it inside
        // one, so the kind does not outrank the word start.
        let entries = [place("Min", "Pinned"), command("Insert Image…", "Edit")]
        let ranked = CommandPaletteEntries.ranked(entries, query: "in")
        #expect(ranked.map(\.title) == ["Insert Image…", "Min"])
    }

    @Test func everyTypedWordMustStartAWordToRankFirst() {
        // "In a Box" starts a word with both; "Inbox" only with "in".
        let entries = [place("Inbox"), place("In a Box")]
        let ranked = CommandPaletteEntries.ranked(entries, query: "in box")
        #expect(ranked.map(\.title) == ["In a Box", "Inbox"])
    }

    @Test func aMixedListPreservesSourceOrderWithinEveryRank() {
        let entries = [
            command("Minimize", "Window"), place("Pinned"), command("Insert", "Edit"),
            place("Inbox"), command("Zoom", "Window"), place("Receipts", "Finance"),
            command("New", "Insert"), place("Sent", "Índigo"), place("Trash"),
        ]
        #expect(CommandPaletteEntries.ranked(entries, query: "in").map(\.title) == [
            "Inbox", "Sent", "Insert", "New", "Pinned", "Receipts", "Minimize", "Zoom",
        ])
    }

    @Test func matchingIgnoresCaseAndDiacritics() {
        let entries = [place("Zürich", "Büro"), command("Zoom", "Window")]
        let titles = { CommandPaletteEntries.ranked(entries, query: $0).map(\.title) }
        #expect(titles("ZURICH") == ["Zürich"])
        #expect(titles("buro") == ["Zürich"])
        #expect(titles("züri") == ["Zürich"])
    }

    @Test func theTypedWordsAreSplitOnWhitespace() {
        #expect(PaletteQuery.words(in: "  in  box ") == ["in", "box"])
        #expect(PaletteQuery.words(in: "") == [])
        #expect(PaletteQuery.contains("Inbox", every: ["in", "box"]))
        #expect(!PaletteQuery.contains("Inbox", every: ["in", "out"]))
    }

    @Test func aWordStartsAtTheTextStartOrAfterPunctuation() {
        #expect(PaletteQuery.startsWord("Inbox", "in"))
        #expect(PaletteQuery.startsWord("Mark as Read", "read"))
        #expect(PaletteQuery.startsWord("Reply-All", "all"))
        #expect(PaletteQuery.startsWord("ZÜRICH", "zürich"))
        #expect(!PaletteQuery.startsWord("Minimize", "in"))
        #expect(!PaletteQuery.startsWord("Zürich", "urich"))
        // A later occurrence can start a word where an earlier one does not.
        #expect(PaletteQuery.startsWord("Min in", "in"))
    }
}
