// The composer's attachment controls under test (spec/08
// "Attachments"): the accessibility name each publication row's button
// carries.

import AppKit
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

@Suite("Composer attachment controls")
@MainActor
struct AttachmentControlsTests {
    /// Each publication row's Cancel/Dismiss button names its file, so
    /// VoiceOver can tell several in-flight publications apart
    /// (spec/08 "Attachments").
    @Test func publicationButtonsNameTheirFile() {
        #expect(
            ComposeAttachmentControls.publicationButtonLabel(filename: "report.pdf", failed: false)
                == "Cancel attaching report.pdf")
        #expect(
            ComposeAttachmentControls.publicationButtonLabel(filename: "report.pdf", failed: true)
                == "Dismiss failed attachment report.pdf")
    }
}
