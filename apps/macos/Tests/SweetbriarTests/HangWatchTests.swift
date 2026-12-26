import Foundation
import Testing
@testable import Sweetbriar

/// When the shell reports a hang (spec/07 `report_hang`).
@MainActor
@Suite("Hang watch", .serialized)
struct HangWatchTests {
    @Test func onlyWorkPastTheThresholdCounts() {
        var meter = HangMeter(threshold: .seconds(1))
        #expect(meter.rests(at: .seconds(5)) == nil, "nothing woke the loop")
        meter.woke(at: .seconds(10))
        #expect(meter.rests(at: .milliseconds(10_999)) == nil)
        meter.woke(at: .seconds(20))
        #expect(meter.rests(at: .milliseconds(21_500)) == .milliseconds(1_500))
        #expect(meter.rests(at: .seconds(60)) == nil, "a rest isn't work")
    }

    /// A window's own event loop runs inside the callout that opened it.
    @Test func aNestedLoopIsMeasuredByItself() {
        var meter = HangMeter(threshold: .seconds(1))
        meter.woke(at: .seconds(1))
        #expect(meter.rests(at: .milliseconds(1_100)) == nil)
        meter.woke(at: .seconds(30))
        #expect(meter.rests(at: .milliseconds(30_100)) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aBlockedMainThreadIsReported() async throws {
        var reports: [Duration] = []
        let watch = HangWatch(threshold: .milliseconds(300)) { reports.append($0) }
        watch.start()
        defer { watch.stop() }
        try await Task.sleep(for: .milliseconds(50))

        // The hang itself.
        usleep(400_000)

        while reports.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reports[0] >= .milliseconds(400))
    }
}
