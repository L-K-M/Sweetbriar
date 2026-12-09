// The reader's attachment rows under test (spec/08 "Reader"): the size
// text's format, after the shared formatter replaced the per-row
// `ByteCountFormatter`.

import AppKit
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

@Suite("Reader attachment rows")
@MainActor
struct AttachmentRowTests {
    /// The size text keeps its "damaged" sentinel and a non-empty size
    /// for known byte counts.
    @Test func attachmentSizesKeepTheirFormat() {
        #expect(AttachmentRowViewModel.sizeText(nil) == "damaged")
        #expect(!AttachmentRowViewModel.sizeText(0).isEmpty)
        #expect(!AttachmentRowViewModel.sizeText(1_500_000).isEmpty)
    }
}
