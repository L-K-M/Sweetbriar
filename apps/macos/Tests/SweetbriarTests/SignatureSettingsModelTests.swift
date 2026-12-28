import Foundation
import SweetbriarBridge
import Testing
@testable import Sweetbriar

/// The Settings → Sending Signature model (spec/08 "Signatures"; spec/07
/// "Identities"): the identities that can send, one edit per identity,
/// the write and what it does with a failure or a conflict.
@MainActor
@Suite("Signature settings")
struct SignatureSettingsModelTests {
    @Test func loadListsTheIdentitiesThatCanSend() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        #expect(!model.showsEmptyState, "nothing is confirmed before the first read")
        await model.load()

        #expect(model.identities.map(\.identityId) == ["a", "b", "graph"])
        #expect(model.selectedIdentityId == "a", "the catalog's own default")
        #expect(model.text(for: "a") == "Signature A")
        #expect(model.text(for: "graph") == "Graph")
        #expect(model.text(for: "b") == "", "an identity without a signature starts empty")
        #expect(model.loadError == nil)
        #expect(!model.showsEmptyState)
    }

    @Test func anEmptyCatalogAndAFailedFirstLoadAreNotTheSame() async {
        let empty = SignatureSettingsModel(source: FakeSignatureSource(ComposeCatalog(
            identities: [], defaultIdentityId: nil)))
        await empty.load()
        #expect(empty.showsEmptyState)

        let failingSource = FakeSignatureSource(Self.catalog())
        let failing = SignatureSettingsModel(source: failingSource)
        await failingSource.failCatalog(CoreFailure.unavailable(reason: "the core is closed"))
        await failing.load()
        #expect(!failing.showsEmptyState)
        #expect(failing.loadError != nil)
    }

    @Test func aDanglingDefaultSelectsTheFirstIdentityThatCanSend() async {
        let source = FakeSignatureSource(Self.catalog(defaultId: "local"))
        let model = SignatureSettingsModel(source: source)
        await model.load()

        #expect(model.selectedIdentityId == "a")
    }

    @Test func aFailedLoadSaysWhyAndKeepsTheLastList() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        await source.failCatalog(CoreFailure.unavailable(reason: "the core is closed"))

        #expect(!(await model.load()))
        #expect(model.loadError?.contains("the core is closed") == true)
        #expect(model.identities.map(\.identityId) == ["a", "b", "graph"])
    }

    @Test func anEditIsDirtyOnlyWhenItDiffersFromWhatIsStored() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()

        #expect(!model.isDirty("a"))
        await model.save(identityId: "a")
        #expect(await source.requests.isEmpty, "a save without a change makes no call")

        model.setText("Signature A", for: "a")
        #expect(!model.isDirty("a"), "the same text is no change")
        model.setText("Signature A ", for: "a")
        #expect(model.isDirty("a"))
        model.setText("", for: "b")
        #expect(!model.isDirty("b"), "blank text on an identity without a signature")
        model.setText("  \n", for: "a")
        #expect(model.isDirty("a"), "blank text clears a stored signature")
    }

    @Test func saveStoresTheEditAndReadsTheCatalogAgain() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Signature A\nAlex", for: "a")

        await model.save(identityId: "a")

        #expect(
            await source.requests == [
                IdentitySignatureRequest(
                    identityId: "a", expectedRevision: 1, text: "Signature A\nAlex")
            ])
        #expect(model.status == "Signature saved.")
        #expect(model.saveError == nil)
        #expect(await source.reads == 2, "a landed save re-reads the catalog")
        #expect(!model.isDirty("a"))
        #expect(model.text(for: "a") == "Signature A\nAlex")
    }

    @Test(arguments: [false, true])
    func aSaveDoesNotClaimNewerTextWasStored(reloadFails: Bool) async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Submitted", for: "a")
        await source.beforeWriteReturns { model.setText("Still editing", for: "a") }
        if reloadFails { await source.failCatalog(CoreFailure.unavailable(reason: "offline")) }

        await model.save(identityId: "a")

        #expect(await source.requests.first?.signature == "Submitted")
        #expect(model.status == nil)
        #expect(model.text(for: "a") == "Still editing")
        #expect(model.isDirty("a"))
        #expect((model.loadError != nil) == reloadFails)
    }

    @Test func anEditDuringAFailedReloadStaysUnsaved() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Café", for: "a")
        await source.beforeReadReturns { model.setText("Cafe\u{301}", for: "a") }
        await source.failCatalog(CoreFailure.unavailable(reason: "offline"))
        await model.save(identityId: "a")
        #expect(model.loadError != nil)
        #expect(model.status == nil)
        #expect(model.text(for: "a").utf8.elementsEqual("Cafe\u{301}".utf8))
    }

    @Test func editingAnotherAddressDoesNotSuppressTheSave() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Submitted", for: "a")
        await source.beforeWriteReturns { model.setText("Other edit", for: "b") }
        await model.save(identityId: "a")
        #expect(model.status == "Signature saved.")
        #expect(model.isDirty("b"))
    }

    @Test func blankTextClearsTheSignature() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText(" \n", for: "a")

        await model.save(identityId: "a")

        #expect(await source.requests.map(\.signature) == [String?.none])
        #expect(model.status == "Signature cleared.")
        #expect(!model.isDirty("a"))
        #expect(model.identities.first { $0.identityId == "a" }?.signatureSource == nil)
    }

    @Test func lineEndingsBecomeLineFeedsBeforeSaving() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Alex\r\nExample\rOrg", for: "a")

        await model.save(identityId: "a")

        #expect(await source.requests.map(\.signature) == ["Alex\nExample\nOrg"])
    }

    @Test func aFailedSaveKeepsTheTypedTextAndSaysWhy() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Typed", for: "a")
        await source.fail(
            CoreFailure.invalidInput(field: "signature", message: "a signature is at most 16 KiB"))

        await model.save(identityId: "a")

        #expect(model.saveError?.contains("a signature is at most 16 KiB") == true)
        #expect(model.status == nil)
        #expect(model.text(for: "a") == "Typed")
        #expect(model.isDirty("a"))
        #expect(await source.reads == 1, "a failed save keeps the last good list")
        #expect(model.identities.first { $0.identityId == "a" }?.signatureSource == "Signature A")
    }

    @Test func aConflictReadsTheCatalogAgainAndKeepsTheTypedText() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Typed", for: "a")
        // Another window stored a signature meanwhile.
        await source.store(signature: "Other", revision: 2, for: "a")

        await model.save(identityId: "a")

        #expect(model.saveError?.contains("changed meanwhile") == true)
        #expect(model.status == nil)
        #expect(model.text(for: "a") == "Typed")
        #expect(model.isDirty("a"), "the typed text still differs from what is stored")
        #expect(model.identities.first { $0.identityId == "a" }?.revision == 2)
        #expect(await source.reads == 2)

        await model.save(identityId: "a")

        #expect(model.status == "Signature saved.")
        #expect(model.saveError == nil)
        #expect(await source.requests.map(\.expectedRevision) == [1, 2])
        #expect(model.identities.first { $0.identityId == "a" }?.signatureSource == "Typed")
    }

    @Test func switchingTheAddressKeepsEachEdit() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Draft for A", for: "a")
        model.select("b")

        #expect(model.selectedIdentityId == "b")
        #expect(model.text(for: "b") == "")
        model.setText("Draft for B", for: "b")
        model.select("a")

        #expect(model.text(for: "a") == "Draft for A")
        #expect(model.text(for: "b") == "Draft for B")
        #expect(model.isDirty("a") && model.isDirty("b"))
    }

    /// What became of a save stands under the address it was for.
    @Test func anotherAddressShowsNothingOfASave() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Typed", for: "a")
        await model.save(identityId: "a")
        model.select("b")
        #expect(model.status == nil)
        model.select("a")
        #expect(model.status == "Signature saved.")

        await source.fail(CoreFailure.unavailable(reason: "the core is closed"))
        model.setText("Typed again", for: "a")
        #expect(model.status == nil)
        await model.save(identityId: "a")
        model.select("b")
        #expect(model.saveError == nil)
        model.setText("For B", for: "b")
        model.select("a")
        #expect(model.saveError != nil, "typing for another address clears nothing here")
        model.setText("Typed", for: "a")
        #expect(model.saveError == nil)
    }

    /// The first read may still run when a save's own read lands.
    @Test func anOlderReadThatFinishesLaterIsDropped() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        await source.holdNextRead()
        let older = Task { await model.load() }
        while await source.reads < 2 { await Task.yield() }

        model.setText("Typed", for: "a")
        await model.save(identityId: "a")
        await source.release()
        #expect(await older.value)

        #expect(model.identities.first { $0.identityId == "a" }?.signatureSource == "Typed")
        #expect(!model.isDirty("a"))
        #expect(!model.isLoading)
    }

    @Test func anAddressThatIsNoLongerListedIsNotSaved() async {
        let source = FakeSignatureSource(Self.catalog())
        let model = SignatureSettingsModel(source: source)
        await model.load()
        model.setText("Typed", for: "a")
        await source.remove("a")
        await model.load()

        await model.save(identityId: "a")

        #expect(await source.requests.isEmpty)
        #expect(model.saveError != nil)
    }

    private static func identity(
        _ id: String, kind: AccountKind = .imap, sendable: IdentitySendable = .validated,
        signature: String? = nil
    ) -> ComposeIdentity {
        ComposeIdentity(
            identityId: id, accountId: "account-\(id)", accountName: "Account \(id)",
            accountKind: kind, email: "\(id)@example.org", displayName: "Name \(id)", replyTo: nil,
            signatureSource: signature, isDefault: id == "a", sendable: sendable, revision: 1)
    }

    private static func catalog(defaultId: String? = "a") -> ComposeCatalog {
        ComposeCatalog(
            identities: [
                identity("a", signature: "Signature A"),
                identity("b", kind: .proton, sendable: .provisional),
                identity("c", sendable: .unavailable, signature: "Unavailable"),
                identity("local", kind: .local, signature: "Local"),
                identity("graph", kind: .graph, signature: "Graph"),
            ],
            defaultIdentityId: defaultId)
    }
}

/// The core's catalog query and signature command, in memory: the
/// command stores against the expected revision like `set_identity_signature`
/// (spec/07), so a stale revision conflicts.
private actor FakeSignatureSource: ComposeCatalogSource, IdentitySignatureSource {
    private var catalog: ComposeCatalog
    private(set) var requests: [IdentitySignatureRequest] = []
    private(set) var reads = 0
    private var failure: (any Error)?
    private var catalogFailure: (any Error)?
    private var holdsNextRead = false
    private var beforeReceipt: (@MainActor @Sendable () -> Void)?
    private var beforeRead: (@MainActor @Sendable () -> Void)?
    private var held: CheckedContinuation<Void, Never>?

    init(_ catalog: ComposeCatalog) {
        self.catalog = catalog
    }

    func fail(_ failure: (any Error)?) { self.failure = failure }
    func failCatalog(_ failure: (any Error)?) { catalogFailure = failure }

    /// The next read answers with what is stored now, but only once
    /// `release` is called.
    func holdNextRead() { holdsNextRead = true }
    func beforeWriteReturns(_ work: @escaping @MainActor @Sendable () -> Void) { beforeReceipt = work }
    func beforeReadReturns(_ work: @escaping @MainActor @Sendable () -> Void) { beforeRead = work }
    func release() {
        held?.resume()
        held = nil
    }

    /// Another window's change: a new signature at a new revision.
    func store(signature: String?, revision: Int64, for identityId: String) {
        guard let index = catalog.identities.firstIndex(where: { $0.identityId == identityId })
        else { return }
        catalog.identities[index].signatureSource = signature
        catalog.identities[index].revision = revision
    }

    func remove(_ identityId: String) {
        catalog.identities.removeAll { $0.identityId == identityId }
    }

    func composeCatalog(preferredAccountId: String?) async throws -> ComposeCatalog {
        reads += 1
        let work = beforeRead
        beforeRead = nil
        await work?()
        if let catalogFailure { throw catalogFailure }
        let answer = catalog
        if holdsNextRead {
            holdsNextRead = false
            await withCheckedContinuation { held = $0 }
        }
        return answer
    }

    func setIdentitySignature(request: IdentitySignatureRequest) async throws -> Receipt {
        requests.append(request)
        if let failure { throw failure }
        guard let index = catalog.identities.firstIndex(where: {
            $0.identityId == request.identityId
        }) else { throw CoreFailure.notFound(what: request.identityId) }
        guard catalog.identities[index].revision == request.expectedRevision else {
            throw CoreFailure.conflict(detail: "the identity changed since it was read")
        }
        catalog.identities[index].signatureSource = request.signature
        catalog.identities[index].revision += 1
        let work = beforeReceipt
        beforeReceipt = nil
        await work?()
        return Receipt(command: "set_identity_signature", resultJson: "{}", createdAtMs: 0)
    }
}
