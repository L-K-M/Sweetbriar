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

    @Test func aPressOpensOnlyWhenReleasedOnTheRow() throws {
        let row = AttachmentRowView()
        row.frame = NSRect(x: 100, y: 100, width: 240, height: 30)
        var opens = 0
        row.onOpen = { opens += 1 }

        row.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 110, y: 110)))
        #expect(opens == 0)
        row.mouseUp(with: try mouse(.leftMouseUp, at: NSPoint(x: 110, y: 110)))
        #expect(opens == 1)

        row.mouseDown(with: try mouse(.leftMouseDown, at: NSPoint(x: 110, y: 110)))
        row.mouseUp(with: try mouse(.leftMouseUp, at: NSPoint(x: 350, y: 110)))
        #expect(opens == 1)

        // An unmatched release cannot open a row that did not take the press.
        row.mouseUp(with: try mouse(.leftMouseUp, at: NSPoint(x: 110, y: 110)))
        #expect(opens == 1)
    }

    @Test func keyboardAndAccessibilityPressStillOpenTheRow() throws {
        let row = AttachmentRowView()
        var opens = 0
        row.onOpen = { opens += 1 }

        #expect(row.accessibilityPerformPress())
        row.keyDown(with: try keyDown(13, characters: "\r"))
        row.keyDown(with: try keyDown(32, characters: " "))
        #expect(opens == 3)
    }

    private func mouse(
        _ type: NSEvent.EventType, at point: NSPoint
    ) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func keyDown(_ code: UInt16, characters: String) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
    }
}
