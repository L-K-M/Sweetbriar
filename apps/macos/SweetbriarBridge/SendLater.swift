// Send Later's times (spec/08 "Sending"): the ones the menu offers for a
// given moment, the range a chosen one may lie in, and how every view
// writes them.

import Foundation

public enum SendLater {
    /// One offered time.
    public struct Choice: Equatable, Sendable {
        public var title: String
        public var time: Date
    }

    private static let morning = 8
    private static let evening = 18
    /// A time closer than this isn't worth offering.
    private static let shortestWait: TimeInterval = 3600
    private static let monday = 2

    /// This morning or this evening while they are at least an hour away,
    /// tomorrow morning, and Monday morning unless that is one of them.
    public static func choices(now: Date, calendar: Calendar = .current) -> [Choice] {
        let today = calendar.startOfDay(for: now)
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) else { return [] }
        var choices: [Choice] = []
        func offer(_ name: String, _ hour: Int, on day: Date) {
            guard let time = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day),
                time.timeIntervalSince(now) >= shortestWait,
                !choices.contains(where: { $0.time == time })
            else { return }
            let clock = time.formatted(
                Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar, timeZone: calendar.timeZone))
            choices.append(Choice(title: "\(name), \(clock)", time: time))
        }

        offer("This Morning", morning, on: today)
        offer("This Evening", evening, on: today)
        offer("Tomorrow Morning", morning, on: tomorrow)
        if let day = calendar.nextDate(
            after: now, matching: DateComponents(hour: morning, minute: 0, weekday: monday),
            matchingPolicy: .nextTime)
        {
            offer("Monday Morning", morning, on: day)
        }
        return choices
    }

    /// The times the core accepts (spec/05 step 1), with room for the
    /// user to press the button.
    public static func range(now: Date) -> ClosedRange<Date> {
        now.addingTimeInterval(60) ... now.addingTimeInterval(364 * 24 * 3600)
    }

    public static func formatted(_ time: Date) -> String {
        time.formatted(date: .abbreviated, time: .shortened)
    }
}
