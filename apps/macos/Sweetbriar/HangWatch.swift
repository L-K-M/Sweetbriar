import Foundation

/// How long the main thread stayed away from its run loop.
struct HangMeter {
    let threshold: Duration
    private var busySince: Duration?

    init(threshold: Duration) {
        self.threshold = threshold
    }

    /// The run loop woke, so the thread is at work from `now`.
    mutating func woke(at now: Duration) {
        busySince = now
    }

    /// The run loop is about to sleep: the time the work took, if it was
    /// long enough for a person to notice.
    mutating func rests(at now: Duration) -> Duration? {
        guard let since = busySince else { return nil }
        busySince = nil
        let took = now - since
        return took >= threshold ? took : nil
    }
}

/// Tells the core when the main thread didn't answer for a second or more
/// (spec/07 `report_hang`), for the event log. It reads a clock when the
/// run loop wakes and sleeps, so an idle app does nothing for it. A hang
/// that never ends isn't reported: macOS writes its own report of that.
@MainActor
final class HangWatch {
    private var meter: HangMeter
    private var observer: CFRunLoopObserver?
    private let report: @MainActor (Duration) -> Void

    init(threshold: Duration = .seconds(1), report: @escaping @MainActor (Duration) -> Void) {
        meter = HangMeter(threshold: threshold)
        self.report = report
    }

    func start() {
        guard observer == nil else { return }
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        // Last in line, so the layout and drawing that AppKit does just
        // before the loop sleeps count as work.
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, activities.rawValue, true, CFIndex.max
        ) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.observe(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func stop() {
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
    }

    private func observe(_ activity: CFRunLoopActivity) {
        // A clock that stands still while the Mac sleeps.
        let now = Duration.nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)))
        if activity == .afterWaiting {
            meter.woke(at: now)
        } else if let took = meter.rests(at: now) {
            report(took)
        }
    }
}
