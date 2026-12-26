// Settings → Sending's "Default mail app" row (spec/08 "mailto links"):
// reading the Mac's default never changes it, only the click's request
// does, and a refusal says why.

import Foundation
import Testing

@testable import SweetbriarBridge

/// Only the main-actor tests touch it, so no lock guards its state.
private final class FakeDefaultMailAppSource: DefaultMailAppSource, @unchecked Sendable {
    /// The app macOS currently hands `mailto:` links to; nil for none.
    var current: String?
    /// A refusal the next set answers with.
    var setFailure: (any Error)?
    /// A set that answers without changing `current`.
    var ignoresSets = false
    private(set) var reads = 0
    private(set) var sets: [(url: URL, scheme: String)] = []

    func defaultMailAppBundleID() -> String? {
        reads += 1
        return current
    }

    func setDefaultApplication(at url: URL, scheme: String) async throws {
        sets.append((url, scheme))
        if let setFailure { throw setFailure }
        if !ignoresSets { current = "ch.lkmc.Sweetbriar" }
    }
}

@MainActor
@Suite("Default mail app")
struct DefaultMailAppTests {
    private static let sweetbriar = "ch.lkmc.Sweetbriar"
    private static let application = URL(fileURLWithPath: "/Applications/Sweetbriar.app")

    private func model(_ source: FakeDefaultMailAppSource) -> DefaultMailAppModel {
        DefaultMailAppModel(
            source: source, bundleIdentifier: Self.sweetbriar, applicationURL: Self.application)
    }

    @Test func nothingIsReadOrSetBeforeTheRowAsks() {
        let source = FakeDefaultMailAppSource()
        source.current = "com.example.Other"
        let model = self.model(source)

        #expect(model.isDefault == nil)
        #expect(source.reads == 0)
        #expect(source.sets.isEmpty)

        model.refresh()
        #expect(model.isDefault == false)
        #expect(source.reads == 1)
        #expect(source.sets.isEmpty, "reading the default never changes it")
    }

    @Test func theClickSetsTheDefaultForMailtoOnce() async {
        let source = FakeDefaultMailAppSource()
        source.current = "com.example.Other"
        let model = self.model(source)
        model.refresh()

        await model.useSweetbriar()
        #expect(source.sets.count == 1)
        #expect(source.sets.first?.url == Self.application)
        #expect(source.sets.first?.scheme == "mailto")
        #expect(model.isDefault == true)
        #expect(model.failure == nil)
        #expect(!model.isSetting)
    }

    @Test func aRefusalSaysWhyAndLeavesTheDefaultAlone() async {
        let source = FakeDefaultMailAppSource()
        source.current = "com.example.Other"
        source.setFailure = CoreFailure.unavailable(reason: "macOS refused the change")
        let model = self.model(source)
        model.refresh()

        await model.useSweetbriar()
        #expect(source.sets.count == 1)
        #expect(model.isDefault == false, "the default is still the other app's")
        #expect(model.failure?.contains("macOS refused the change") == true)
        #expect(!model.isSetting)
    }

    @Test func aSetThatDoesNotStickIsAFailureNotASuccess() async {
        let source = FakeDefaultMailAppSource()
        source.current = "com.example.Other"
        source.ignoresSets = true
        let model = self.model(source)
        model.refresh()

        await model.useSweetbriar()
        #expect(model.isDefault == false)
        #expect(model.failure?.contains("System Settings") == true)
    }

    @Test func aMacWithoutADefaultMailAppIsNotSweetbriar() {
        let source = FakeDefaultMailAppSource()
        let model = self.model(source)

        model.refresh()
        #expect(model.isDefault == false)
        #expect(model.failure == nil)
    }

    @Test func sweetbriarAlreadyTheDefaultNeedsNoClick() {
        let source = FakeDefaultMailAppSource()
        source.current = Self.sweetbriar
        let model = self.model(source)

        model.refresh()
        #expect(model.isDefault == true)
        #expect(source.sets.isEmpty)
    }
}
