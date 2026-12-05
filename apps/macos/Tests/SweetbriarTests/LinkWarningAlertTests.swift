import AppKit
import Testing

#if canImport(Sweetbriar)
@testable import Sweetbriar

/// spec/08 Reader "Links": a warned link asks before it opens. The
/// warning exists for deceptive links, so the safe answer has to be the
/// default; opening takes a deliberate click.
@Suite("Link warning alert")
@MainActor
struct LinkWarningAlertTests {
    private let url = URL(string: "https://user@192.0.2.10/confirm")!
    private let reasons = ["The destination uses an IP address instead of a domain name."]

    @Test func escapeCancelsAndOpenNeedsAClick() {
        let alert = LinkWarningAlert.make(url, reasons: reasons)
        #expect(alert.buttons.map(\.title) == ["Cancel", "Open"])
        // Escape cancels; nothing answers Return, so a reflexive Return
        // can't open the link the alert warns about.
        #expect(alert.buttons[0].keyEquivalent == "\u{1b}")
        #expect(alert.buttons[1].keyEquivalent.isEmpty)
        #expect(!alert.buttons.contains { $0.keyEquivalent == "\r" })
        #expect(alert.alertStyle == .warning)
        #expect(alert.messageText == "Open this link?")
        #expect(alert.informativeText.hasPrefix(url.absoluteString))
        #expect(alert.informativeText.contains("IP address"))
    }

    @Test func onlyOpenOpensTheLink() {
        #expect(LinkWarningAlert.opens(.alertSecondButtonReturn))
        #expect(!LinkWarningAlert.opens(.alertFirstButtonReturn))
        #expect(!LinkWarningAlert.opens(.abort))
        #expect(!LinkWarningAlert.opens(.cancel))
        #expect(!LinkWarningAlert.opens(.stop))
    }
}
#endif
