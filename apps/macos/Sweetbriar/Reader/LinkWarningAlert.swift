// The confirmation a warned link asks for (spec/08 Reader, "Links"):
// the link text names another domain, the target is a raw IP address,
// or it carries user info. The warning exists for deceptive links, so
// Return must not open it: Escape cancels, nothing answers Return, and
// opening the link takes a deliberate click on Open.

import AppKit

@MainActor
enum LinkWarningAlert {
    static let messageText = "Open this link?"
    static let openTitle = "Open"
    static let cancelTitle = "Cancel"

    /// The alert for `url` and its warnings. Cancel is added first, so
    /// it sits at the trailing edge and NSAlert gives it Escape; Open
    /// gets no key equivalent, so no button answers Return.
    static func make(_ url: URL, reasons: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = messageText
        alert.informativeText = ([url.absoluteString] + reasons).joined(separator: "\n\n")
        alert.alertStyle = .warning
        alert.addButton(withTitle: cancelTitle)
        let open = alert.addButton(withTitle: openTitle)
        open.keyEquivalent = ""
        return alert
    }

    /// Whether the alert's answer opens the link: only a click on Open,
    /// its second button.
    static func opens(_ response: NSApplication.ModalResponse) -> Bool {
        response == .alertSecondButtonReturn
    }

    /// Ask, as a sheet on the reader's window when it has one, so only
    /// that window waits; an app-modal alert would block every window.
    static func confirm(_ url: URL, reasons: [String], in window: NSWindow?) async -> Bool {
        let alert = make(url, reasons: reasons)
        guard let window else { return opens(alert.runModal()) }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: opens(response))
            }
        }
    }
}
