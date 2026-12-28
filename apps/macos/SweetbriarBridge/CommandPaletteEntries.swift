// The command palette's entries and their order (spec/08 "Command
// palette"), beside the filing palette's own ranking: both read the
// same typed text, where every word must appear, ignoring case and
// diacritics.

import Foundation

/// A palette's typed text (spec/08 "Keyboard filing", "Command
/// palette").
public enum PaletteQuery {
    /// The typed words, in order.
    public static func words(in query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Whether `text` contains `word`, ignoring case and diacritics.
    public static func contains(_ text: String, _ word: String) -> Bool {
        text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Whether `text` contains every word of `words`.
    public static func contains(_ text: String, every words: [String]) -> Bool {
        words.allSatisfy { contains(text, $0) }
    }

    /// Whether some word of `text` starts with `word`, ignoring case
    /// and diacritics: a match opens the text or follows a character
    /// that is neither a letter nor a number.
    public static func startsWord(_ text: String, _ word: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var search = text.startIndex..<text.endIndex
        while let found = text.range(of: word, options: options, range: search) {
            if found.lowerBound == text.startIndex { return true }
            let before = text[text.index(before: found.lowerBound)]
            if !before.isLetter, !before.isNumber { return true }
            search = found.upperBound..<text.endIndex
        }
        return false
    }
}

/// One row of the command palette: a place to go to or a command to
/// run, what the row shows, and what Return does with it.
public struct CommandPaletteEntry<Payload> {
    public enum Kind: Sendable, Equatable {
        case place
        case command
    }

    public var kind: Kind
    public var title: String
    /// The account's name for a place, the menu path for a command.
    public var secondaryText: String
    /// The keys the menu bar runs a command with; empty for a place.
    public var shortcut: String
    public var payload: Payload

    public init(
        kind: Kind, title: String, secondaryText: String = "", shortcut: String = "",
        payload: Payload
    ) {
        self.kind = kind
        self.title = title
        self.secondaryText = secondaryText
        self.shortcut = shortcut
        self.payload = payload
    }
}

extension CommandPaletteEntry: Sendable where Payload: Sendable {}

public enum CommandPaletteEntries {
    /// The entries whose title or secondary text contains every typed
    /// word, ignoring case and diacritics. The entries whose every
    /// typed word starts a word come first, then places before
    /// commands, each in the order they were given. An empty query
    /// keeps every entry in that order.
    public static func ranked<Payload>(
        _ entries: [CommandPaletteEntry<Payload>], query: String
    ) -> [CommandPaletteEntry<Payload>] {
        let words = PaletteQuery.words(in: query)
        // Appending in source order keeps ties stable and tests word
        // boundaries once per match, even for very broad searches.
        var leadingPlaces: [CommandPaletteEntry<Payload>] = []
        var leadingCommands: [CommandPaletteEntry<Payload>] = []
        var otherPlaces: [CommandPaletteEntry<Payload>] = []
        var otherCommands: [CommandPaletteEntry<Payload>] = []
        for entry in entries {
            guard words.allSatisfy({
                PaletteQuery.contains(entry.title, $0)
                    || PaletteQuery.contains(entry.secondaryText, $0)
            }) else { continue }
            switch (startsWord(entry, words), entry.kind) {
            case (true, .place): leadingPlaces.append(entry)
            case (true, .command): leadingCommands.append(entry)
            case (false, .place): otherPlaces.append(entry)
            case (false, .command): otherCommands.append(entry)
            }
        }
        return leadingPlaces + leadingCommands + otherPlaces + otherCommands
    }

    private static func startsWord<Payload>(
        _ entry: CommandPaletteEntry<Payload>, _ words: [String]
    ) -> Bool {
        words.allSatisfy {
            PaletteQuery.startsWord(entry.title, $0)
                || PaletteQuery.startsWord(entry.secondaryText, $0)
        }
    }
}
