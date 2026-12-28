// The times Send Later offers (spec/08 "Sending").

import Foundation
import Testing

@testable import SweetbriarBridge

@Suite struct SendLaterTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Zurich")!
        return calendar
    }()

    private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(
            from: DateComponents(year: 2027, month: 1, day: day, hour: hour, minute: minute))!
    }

    private func offered(_ now: Date) -> [String] {
        SendLater.choices(now: now, calendar: calendar).map { choice in
            let parts = calendar.dateComponents([.day, .hour, .minute], from: choice.time)
            #expect(parts.minute == 0)
            let name = choice.title.prefix { $0 != "," }
            return "\(name) \(parts.day!)/\(parts.hour!)"
        }
    }

    // 4 January 2027 is a Monday.
    @Test func theOfferFollowsTheTimeOfDay() {
        #expect(offered(at(6, 9)) == ["This Evening 6/18", "Tomorrow Morning 7/8", "Monday Morning 11/8"])
        #expect(offered(at(6, 17, 30)) == ["Tomorrow Morning 7/8", "Monday Morning 11/8"])
        #expect(
            offered(at(6, 1))
                == ["This Morning 6/8", "This Evening 6/18", "Tomorrow Morning 7/8", "Monday Morning 11/8"])
    }

    @Test func oneTimeIsOfferedOnce() {
        // Sunday: tomorrow is Monday. Early on Monday: this morning is.
        #expect(offered(at(10, 20)) == ["Tomorrow Morning 11/8"])
        #expect(offered(at(4, 5)) == ["This Morning 4/8", "This Evening 4/18", "Tomorrow Morning 5/8"])
    }

    /// Across the change to summer time on 28 March 2027, too.
    @Test func aReminderKeepsTheClockTime() {
        let sent = calendar.date(from: DateComponents(year: 2027, month: 3, day: 27, hour: 9))!
        let days = ReplyReminder.allCases.map { reminder in
            reminder.time(after: sent, calendar: calendar).map {
                calendar.dateComponents([.month, .day, .hour], from: $0)
            }
        }
        #expect(
            days == [
                nil, DateComponents(month: 3, day: 28, hour: 9), DateComponents(month: 3, day: 30, hour: 9),
                DateComponents(month: 4, day: 3, hour: 9),
            ])
    }
}
