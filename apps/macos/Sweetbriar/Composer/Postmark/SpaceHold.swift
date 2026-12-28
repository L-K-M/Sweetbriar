// Space held down at the send-off envelope (spec/08 "Composer"). The
// envelope shows the letter for as long as the key is down, but the key
// goes on repeating after Undo Send or the end of the hold takes the
// envelope away. Whatever has the keyboard next, the restored editor or
// the main window's list, would take those repeats as typing or paging,
// so until the key comes up they stop here, app-wide.

import AppKit

@MainActor
enum SpaceHold {
    /// The key held, and the monitor that sees its events before any
    /// window does.
    private static var held: (key: UInt16, monitor: Any)?

    /// Whether a key's repeats are being held back.
    static var isHolding: Bool { held != nil }

    /// Hold back the repeats of the key `press` put down until it comes
    /// up.
    static func begin(_ press: NSEvent) {
        end()
        guard press.type == .keyDown,
            let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp], handler: { filter($0) })
        else { return }
        held = (press.keyCode, monitor)
    }

    /// What the app passes on in `event`'s place: nothing for a repeat
    /// of the held key. The key coming up ends the hold, and so does a
    /// fresh press, which means it came up where the app couldn't see,
    /// in another app or a menu.
    static func filter(_ event: NSEvent) -> NSEvent? {
        guard let held, event.type == .keyDown || event.type == .keyUp, event.keyCode == held.key else {
            return event
        }
        if event.type == .keyDown, event.isARepeat { return nil }
        end()
        return event
    }

    static func end() {
        guard let held else { return }
        self.held = nil
        NSEvent.removeMonitor(held.monitor)
    }
}
