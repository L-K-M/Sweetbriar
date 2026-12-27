// B2a's shared presentation under test (plan M0.10): the
// context-click target rule, the VoiceOver label order, the monogram
// and account color, the visible-rank math and the row content's
// blank-field stand-ins. Foundation only.

#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
import Foundation
import Testing

@Suite("the context-click target rule")
struct ContextClickTargetTests {
    @Test("a click inside the selection targets the whole selection")
    func inside() {
        let selection: Set<Int64> = [10, 20, 30]
        #expect(ContextClickTarget.targets(clickedID: 20, selection: selection) == selection)
    }

    @Test("a click outside the selection targets that row alone")
    func outside() {
        let selection: Set<Int64> = [10, 20, 30]
        #expect(ContextClickTarget.targets(clickedID: 99, selection: selection) == [99])
        #expect(ContextClickTarget.targets(clickedID: 99, selection: []) == [99])
    }

    @Test("the disabled header counts the targets")
    func summary() {
        #expect(ContextClickTarget.targetSummary(count: 1) == "1 message")
        let many = ContextClickTarget.targetSummary(count: 2)
        #expect(many.hasPrefix("2"))
        #expect(many.hasSuffix(" messages"))
        // The prototype menus use the app's own words: Message → Star.
        #expect(ContextClickTarget.actionTitles == ["Mark as Read", "Star", "Archive", "Move to Trash"])
    }
}

@Suite("the shared row presentation")
@MainActor
struct MessageRowPresentationTests {
    @Test("the VoiceOver label order: sender, subject, date, flags, attachment")
    func labelOrder() {
        #expect(
            MessageRowFormatter.accessibilityLabel(
                sender: "Ada", subject: "Hi", date: "10:00",
                unread: true, flagged: true, hasAttachments: true
            ) == "Ada, Hi, 10:00, unread, flagged, attachment"
        )
        #expect(
            MessageRowFormatter.accessibilityLabel(
                sender: "Ada", subject: "Hi", date: "10:00",
                unread: false, flagged: false, hasAttachments: true
            ) == "Ada, Hi, 10:00, attachment"
        )
        #expect(
            MessageRowFormatter.accessibilityLabel(
                sender: "Ada", subject: "Hi", date: "10:00",
                unread: false, flagged: false, hasAttachments: false
            ) == "Ada, Hi, 10:00"
        )
    }

    @Test("the monogram is the account id's last component's letter")
    func monogram() {
        #expect(MessageRowFormatter.monogram(for: "synthetic-b") == "B")
        #expect(MessageRowFormatter.monogram(for: "synthetic") == "S")
        #expect(MessageRowFormatter.monogram(for: "") == "?")
    }

    @Test("the account color index is deterministic and in range")
    func accountColor() {
        let index = MessageRowFormatter.accountColorIndex(for: "synthetic-a")
        #expect((0 ..< MessageRowMetrics.accountColorCount).contains(index))
        #expect(index == MessageRowFormatter.accountColorIndex(for: "synthetic-a"))
        // FNV-1a, not hashValue — a known input, a known slot.
        #expect(index == 4)
    }

    @Test("visibleRanks: partial rows included, clamped to the list")
    func visibleRanks() {
        // 640 pt at 56 pt pitch → twelve rows from the top.
        #expect(MessageRowMetrics.visibleRanks(top: 0, height: 640, count: 500_000) == 0 ..< 12)
        #expect(
            MessageRowMetrics.visibleRanks(top: 560, height: 640, count: 500_000)
                == 10 ..< 22
        )
        // Scrolled to the end: clamped to the row count.
        #expect(
            MessageRowMetrics.visibleRanks(
                top: 56 * 499_995, height: 640, count: 500_000
            ) == 499_995 ..< 500_000
        )
        #expect(MessageRowMetrics.visibleRanks(top: 0, height: 0, count: 10).isEmpty)
        #expect(MessageRowMetrics.visibleRanks(top: -100, height: 640, count: 10) == 0 ..< 10)
    }

    @Test("blank fields get stand-ins; the label carries the flags")
    func present() {
        let formatter = MessageRowFormatter()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let content = formatter.present(
            sender: "\n\t", subject: "Subject", snippet: "",
            dateMilliseconds: 1_760_000_000_000,
            unread: true, flagged: false, hasAttachments: true,
            tags: ["tag"], accountID: "synthetic-a", now: now
        )
        #expect(content.sender == "No Sender")
        #expect(content.subject == "Subject")
        #expect(
            formatter.present(
                sender: "Sender", subject: " \n\t", snippet: "",
                dateMilliseconds: 1_760_000_000_000,
                unread: false, flagged: false, hasAttachments: false,
                tags: [], accountID: "synthetic-a", now: now
            ).subject == "No Subject"
        )
        #expect(content.snippet == "")
        #expect(content.unread && content.hasAttachments)
        #expect(content.accessibilityLabel.hasPrefix("No Sender, Subject, "))
        #expect(content.accessibilityLabel.hasSuffix(", unread, attachment"))
        #expect(content.tags == ["tag"])
        #expect(content.monogram == "A")
    }

    /// The core keeps a snippet's line breaks (HTML blocks and plain
    /// lines stay apart), but a row draws it on one line, which stops
    /// at the first break: "Hi Robin," and nothing after it.
    @Test("a snippet reads as one line: breaks and runs of spaces become one space")
    func snippetIsOneLine() {
        let formatter = MessageRowFormatter()
        func snippet(_ stored: String) -> String {
            formatter.present(
                sender: "Sender", subject: "Subject", snippet: stored,
                dateMilliseconds: 0, unread: false, flagged: false,
                hasAttachments: false, tags: [], accountID: "synthetic-a"
            ).snippet
        }
        #expect(snippet("Hi Robin,\n\nThanks for the draft.\r\n  It reads\twell. ")
            == "Hi Robin, Thanks for the draft. It reads well.")
        #expect(snippet("\n\nAfter blank lines") == "After blank lines")
        #expect(snippet(" \n\t ") == "")
    }

    @Test("tags cap at the visible count and report the collapsed rest")
    func tagOverflow() {
        let formatter = MessageRowFormatter()
        let content = formatter.present(
            sender: "Ada", subject: "Hi", snippet: "",
            dateMilliseconds: 1_760_000_000_000,
            unread: false, flagged: false, hasAttachments: false,
            tags: ["one", "two", "three", "four", "five"],
            accountID: "synthetic-a"
        )
        #expect(content.visibleTags == ["one", "two", "three"])
        #expect(content.hiddenTagCount == 2)
        #expect(content.tags == ["one", "two", "three", "four", "five"])
        #expect(content.accessibilityTagsSuffix == ", tags: one, two, three, and 2 more")

        let fitting = formatter.present(
            sender: "Ada", subject: "Hi", snippet: "",
            dateMilliseconds: 1_760_000_000_000,
            unread: false, flagged: false, hasAttachments: false,
            tags: ["one", "two"],
            accountID: "synthetic-a"
        )
        #expect(fitting.visibleTags == ["one", "two"])
        #expect(fitting.hiddenTagCount == 0)
        #expect(fitting.accessibilityTagsSuffix == ", tags: one, two")

        let single = formatter.present(
            sender: "Ada", subject: "Hi", snippet: "",
            dateMilliseconds: 1_760_000_000_000,
            unread: false, flagged: false, hasAttachments: true,
            tags: ["one"],
            accountID: "synthetic-a"
        )
        #expect(single.accessibilityTagsSuffix == ", tag: one")
        #expect(single.accessibilityLabel.hasSuffix(", attachment"))

        let untagged = formatter.present(
            sender: "Ada", subject: "Hi", snippet: "",
            dateMilliseconds: 1_760_000_000_000,
            unread: false, flagged: false, hasAttachments: false,
            tags: [],
            accountID: "synthetic-a"
        )
        #expect(untagged.accessibilityTagsSuffix.isEmpty)
    }

    @Test("the date rule is stable across alternating buckets")
    func dateRuleIsStableAcrossBuckets() {
        let formatter = MessageRowFormatter()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        func date(_ milliseconds: Int64) -> String {
            formatter.present(
                sender: "Ada", subject: "Hi", snippet: "",
                dateMilliseconds: milliseconds,
                unread: false, flagged: false, hasAttachments: false,
                tags: [], accountID: "synthetic-a", now: now
            ).date
        }
        let today = date(1_760_000_000_000)
        let thisYear = date(1_740_000_000_000)
        let older = date(1_500_000_000_000)
        #expect(today != thisYear && thisYear != older)
        for _ in 0..<10 {
            #expect(date(1_760_000_000_000) == today)
            #expect(date(1_740_000_000_000) == thisYear)
            #expect(date(1_500_000_000_000) == older)
        }

    }

    @Test("the date rule's buckets stay distinct")
    func dateBuckets() {
        let formatter = MessageRowFormatter()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        func content(_ seconds: TimeInterval) -> MessageRowContent {
            formatter.present(
                sender: "Ada", subject: "Hi", snippet: "",
                dateMilliseconds: Int64(seconds * 1_000),
                unread: false, flagged: false, hasAttachments: false,
                tags: [], accountID: "synthetic-a", now: now
            )
        }
        let today = content(1_760_000_000)
        let thisYear = content(1_750_000_000)
        let older = content(1_700_000_000)
        #expect(today.date != thisYear.date)
        #expect(thisYear.date != older.date)
        #expect(today.date != older.date)
    }

    @Test("yesterday and the last week read as words")
    func dateWordsForTheLastWeek() throws {
        let formatter = MessageRowFormatter()
        let calendar = Calendar.current
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        func day(_ daysAgo: Int) throws -> Date {
            try #require(calendar.date(byAdding: .day, value: -daysAgo, to: now))
        }
        func date(_ daysAgo: Int) throws -> String {
            formatter.present(
                sender: "Ada", subject: "Hi", snippet: "",
                dateMilliseconds: Int64(try day(daysAgo).timeIntervalSince1970 * 1_000),
                unread: false, flagged: false, hasAttachments: false,
                tags: [], accountID: "synthetic-a", now: now
            ).date
        }
        func formatted(_ template: String, _ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.dateFormat = DateFormatter.dateFormat(
                fromTemplate: template, options: 0, locale: .current)
            return formatter.string(from: date)
        }
        #expect(try date(0) == formatted("jmm", now))
        #expect(try date(1) == "Yesterday")
        for daysAgo in 2...6 {
            #expect(try date(daysAgo) == formatted("EEE", try day(daysAgo)))
        }
        // A week back is a date again, and so is anything older.
        #expect(try date(7) == formatted("dMMM", try day(7)))
        #expect(try date(60) == formatted("dMMM", try day(60)))
        // A message dated ahead of the clock is no word.
        let ahead = try #require(calendar.date(byAdding: .day, value: 2, to: now))
        #expect(formatter.present(
            sender: "Ada", subject: "Hi", snippet: "",
            dateMilliseconds: Int64(ahead.timeIntervalSince1970 * 1_000),
            unread: false, flagged: false, hasAttachments: false,
            tags: [], accountID: "synthetic-a", now: now
        ).date == formatted("dMMM", ahead))
    }
}
