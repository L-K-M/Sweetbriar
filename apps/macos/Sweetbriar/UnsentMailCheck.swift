import AppKit
import SweetbriarBridge

/// Asks before a quit that would stop mail on its way out (spec/08
/// "Quitting"): Sweetbriar sends only while it is open, so the message
/// would sit in the Out Box unnoticed until the next launch.
@MainActor
final class UnsentMailCheck {
    enum Answer {
        case quitWhenSent
        case quitAnyway
        case cancel
    }

    private let outBox: @MainActor () async throws -> OutBox
    private let ask: @MainActor (Int) async -> Answer
    private let quit: @MainActor () -> Void
    private let interval: Duration
    private let patience: Duration
    private var waiting: Task<Void, Never>?

    init(
        outBox: @escaping @MainActor () async throws -> OutBox,
        interval: Duration = .milliseconds(500),
        patience: Duration = .seconds(60),
        ask: @escaping @MainActor (Int) async -> Answer = UnsentMailCheck.askUser,
        quit: @escaping @MainActor () -> Void = UnsentMailCheck.quitApp
    ) {
        self.outBox = outBox
        self.interval = interval
        self.patience = patience
        self.ask = ask
        self.quit = quit
    }

    deinit { waiting?.cancel() }

    /// Whether a quit may go on now. "Quit When Sent" answers no and quits
    /// again by itself.
    func mayQuit() async -> Bool {
        waiting?.cancel()
        waiting = nil
        // An Out Box that can't be read holds no quit back.
        guard let count = await unsent(), count > 0 else { return true }
        switch await ask(count) {
        case .quitAnyway:
            return true
        case .cancel:
            return false
        case .quitWhenSent:
            waiting = Task { [weak self] in await self?.quitWhenSent() }
            return false
        }
    }

    /// Quits once the mail is out, or after `patience`, when the quit asks
    /// again: a message that can't be sent must not close the app an hour
    /// later under the user's hands.
    private func quitWhenSent() async {
        let deadline = ContinuousClock.now + patience
        // A failed read isn't an empty Out Box: look again.
        while await unsent() != 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: interval)
            if Task.isCancelled { return }
        }
        guard !Task.isCancelled else { return }
        quit()
    }

    /// How many messages are on their way; nil when that can't be read.
    private func unsent() async -> Int? {
        guard let box = try? await outBox() else { return nil }
        return Self.count(in: box)
    }

    /// The messages the user sent that are still on their way. A scheduled
    /// one isn't: Send Later says that Sweetbriar must be open then.
    static func count(in box: OutBox) -> Int {
        box.live.count { row in
            switch row.state {
            case .held: row.sendAtMs == nil
            case .queued: !row.waitsForConfirmation
            case .submitting: true
            case .outcomeUnknown, .accepted, .failed, .cancelled: false
            }
        }
    }

    /// The question belongs to the app and not to a window: a compose
    /// window closes by itself when its undo window ends, and would take a
    /// sheet and the quit's answer with it.
    static func askUser(_ count: Int) async -> Answer {
        let response = await withCheckedContinuation { continuation in
            fromRunLoop { continuation.resume(returning: question(count).runModal()) }
        }
        return switch response {
        case .alertFirstButtonReturn: .quitWhenSent
        case .alertThirdButtonReturn: .quitAnyway
        default: .cancel
        }
    }

    private static func question(_ count: Int) -> NSAlert {
        let alert = NSAlert()
        alert.messageText =
            count == 1 ? "A message is still being sent" : "\(count) messages are still being sent"
        alert.informativeText =
            "Sweetbriar sends mail only while it's open. What hasn't gone out when you quit "
            + "waits in the Out Box until you open Sweetbriar again."
        alert.addButton(withTitle: "Quit When Sent")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway")
        return alert
    }

    static func quitApp() {
        fromRunLoop { NSApplication.shared.terminate(nil) }
    }

    /// From the run loop, not from the task that asked: the question and a
    /// quit run a loop of their own, in which every main-actor task would
    /// have to wait for that one.
    private static func fromRunLoop(_ work: @escaping @MainActor @Sendable () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(work) }
    }

    /// Whether the quit under way belongs to a logout, restart or shutdown,
    /// which the user has already decided on.
    static var isSystemQuit: Bool {
        NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
    }
}
