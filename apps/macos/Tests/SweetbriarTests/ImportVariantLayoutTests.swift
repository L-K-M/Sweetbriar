import AppKit
import SweetbriarBridge
import Testing

#if canImport(Sweetbriar)
@testable import Sweetbriar

private actor AmbiguousImport: ImportJobSource {
    let mailbox = String(repeating: "Courrier 長い箱 ", count: 12)

    func startImport(paths: [String], target: ImportTarget) async throws -> ImportStarted {
        throw CoreFailure.unavailable(reason: "not used")
    }
    func confirmImport(jobId: String, variants: [VariantChoice]) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "not used")
    }
    func cancelJob(jobId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "not used")
    }
    func importReport(jobId: String) async throws -> ImportReport? { nil }
    func importJob(id: String) async throws -> ImportJob {
        let source = ImportSource(
            ordinal: 1, path: "/tmp/mail.mbox", mailbox: mailbox, kind: .mbox,
            messages: 1, bytes: 1, sha256: "", needsVariant: true,
            variant: nil, messagesDone: 0)
        return ImportJob(
            id: id, state: .awaitingConfirmation, sources: [source], problems: [],
            problemCount: 0, totals: ImportTotals(
                processed: 0, imported: 0, duplicates: 0, rejected: 0,
                bytesStored: 0, readFromHeaders: 0, readDefault: 0, flagsIncomplete: 0),
            failure: nil, reportPath: nil)
    }
}

@MainActor
private func button(withIdentifier identifier: String, in view: NSView) -> NSButton? {
    if view.accessibilityIdentifier() == identifier { return view as? NSButton }
    for child in view.subviews {
        if let found = button(withIdentifier: identifier, in: child) { return found }
    }
    return nil
}

@MainActor
private func variantPopup(in view: NSView) -> NSPopUpButton? {
    if view.accessibilityIdentifier() == "importVariant-1" { return view as? NSPopUpButton }
    for child in view.subviews {
        if let found = variantPopup(in: child) { return found }
    }
    return nil
}

@Suite("Import variant layout")
@MainActor
struct ImportVariantLayoutTests {
    @Test func longMailboxKeepsItsVariantPickerVisibleAndNamed() async throws {
        let source = AmbiguousImport()
        let session = ImportSession(source: source, pollInterval: .milliseconds(10))
        session.attach(jobId: "synthetic")
        defer { session.detach() }
        let deadline = ContinuousClock.now + .seconds(5)
        while session.job == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(session.job != nil)
        let controller = ImportSheetController(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.view
        controller.view.layoutSubtreeIfNeeded()
        let popup = try #require(variantPopup(in: controller.view))
        var ancestor = popup.superview
        while ancestor != nil && !(ancestor is NSClipView) { ancestor = ancestor?.superview }
        let clip = try #require(ancestor as? NSClipView)
        let frame = popup.convert(popup.bounds, to: clip)
        let mailbox = source.mailbox
        let row = try #require(popup.superview as? NSStackView)
        let label = try #require(row.arrangedSubviews.first as? NSTextField)
        #expect(clip.bounds.width > 400)
        #expect(frame.width >= popup.fittingSize.width - 0.5)
        #expect(popup.fittingSize.width > 0)
        #expect(frame.minX >= clip.bounds.minX - 0.5)
        #expect(frame.maxX <= clip.bounds.maxX + 0.5)
        #expect(popup.accessibilityLabel()?.contains(mailbox) == true)
        #expect(label.toolTip?.contains(mailbox) == true)
        #expect(label.toolTip?.contains("/tmp/mail.mbox") == true)
    }

    @Test func theActionRowUsesTheSheetTrailingEdge() async throws {
        let source = AmbiguousImport()
        let session = ImportSession(source: source, pollInterval: .milliseconds(10))
        session.attach(jobId: "synthetic")
        defer { session.detach() }
        let deadline = ContinuousClock.now + .seconds(5)
        while session.job == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(session.job != nil)
        let controller = ImportSheetController(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.view
        controller.view.layoutSubtreeIfNeeded()

        let confirm = try #require(button(withIdentifier: "importConfirm", in: controller.view))
        let close = try #require(button(withIdentifier: "importClose", in: controller.view))
        let confirmFrame = confirm.convert(confirm.bounds, to: controller.view)
        let closeFrame = close.convert(close.bounds, to: controller.view)
        let trailingContentEdge = controller.view.bounds.maxX - 20
        #expect(abs(confirmFrame.maxX - trailingContentEdge) < 0.5)
        #expect(confirmFrame.minX >= closeFrame.maxX - 0.5)
    }

    /// The dismiss button names its state: "Later" while the import is
    /// only ready, "Close" while it runs, "Done" when it finishes
    /// (spec/08).
    @Test func theDismissButtonNamesItsState() {
        #expect(
            ImportSheetController.closeButtonTitle(state: .awaitingConfirmation, finished: false)
                == "Later")
        #expect(ImportSheetController.closeButtonTitle(state: .running, finished: false) == "Close")
        #expect(ImportSheetController.closeButtonTitle(state: .completed, finished: true) == "Done")
        #expect(ImportSheetController.closeButtonTitle(state: nil, finished: false) == "Close")
    }
}
#endif
