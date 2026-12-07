// `ImapAccountSetupModel` (plan M2.18, spec/10 "Generic IMAP"): the
// standard ports follow the security choice unless a port was typed;
// no submission while a field is missing; one idempotency key for every
// attempt; a refusal kept by its field, or above the buttons when no
// field shows it; an account added without its password.

import Foundation
import Testing
@testable import SweetbriarBridge

/// A scripted `ImapAccountSetupSource` recording what the model asked.
final class FakeImapAccountSetupSource: ImapAccountSetupSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [(key: String, request: ImapAccountRequest)] = []
    private var answers: [Result<BridgeAccountAdded, CoreFailure>]

    init(answers: [Result<BridgeAccountAdded, CoreFailure>] = []) {
        self.answers = answers
    }

    var requests: [(key: String, request: ImapAccountRequest)] {
        lock.withLock { _requests }
    }

    func addImapAccount(
        idempotencyKey: String, request: ImapAccountRequest
    ) async throws -> BridgeAccountAdded {
        let answer: Result<BridgeAccountAdded, CoreFailure> = lock.withLock {
            _requests.append((idempotencyKey, request))
            return answers.isEmpty ? .success(Self.added()) : answers.removeFirst()
        }
        return try answer.get()
    }

    static func added(needsAttention: CredentialPause? = nil) -> BridgeAccountAdded {
        BridgeAccountAdded(
            receipt: Receipt(command: "add_imap_account", resultJson: "{}", createdAtMs: 0),
            accountId: "account-1",
            needsAttention: needsAttention
        )
    }
}

@MainActor
private func filled(_ source: FakeImapAccountSetupSource) -> ImapAccountSetupModel {
    let model = ImapAccountSetupModel(source: source, idempotencyKey: "sheet-key")
    model.host = " imap.example.org "
    model.username = "owner@example.org"
    model.password = "app-password"
    return model
}

@MainActor
@Test func imapDefaultsAndMissingFields() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    #expect(model.port == 993)
    #expect(model.security == .tls)
    #expect(model.missing == ["the server", "the username", "the password", "an email address"])
    #expect(!model.canSubmit)

    model.host = "imap.example.org"
    model.username = "owner"
    model.password = "secret"
    #expect(model.missing == ["an email address"], "a username that isn't an address needs one")
    model.email = "owner@example.org"
    #expect(model.canSubmit)

    model.port = 0
    #expect(model.missing == ["the port"])
}

@MainActor
@Test func theStandardPortFollowsSecurityUnlessTyped() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    model.security = .startTls
    #expect(model.port == 143)
    model.security = .tls
    #expect(model.port == 993)

    model.port = 1993
    model.security = .startTls
    #expect(model.port == 1993, "a typed port is kept")
}

@MainActor
@Test func submissionCarriesTrimmedFieldsAndOneKey() async {
    let source = FakeImapAccountSetupSource(answers: [
        .failure(.unavailable(reason: "the server did not answer: connection refused")),
        .success(FakeImapAccountSetupSource.added()),
    ])
    let model = filled(source)
    model.senderName = " Owner "

    await model.submit()
    #expect(model.phase == .editing)
    #expect(model.generalFailure == "The server did not answer: connection refused.")
    #expect(model.password == "app-password", "the password stays for a retry")

    await model.submit()
    #expect(model.phase == .added(accountId: "account-1", needsAttention: nil))
    #expect(model.password.isEmpty, "the password is cleared once stored")
    #expect(source.requests.map(\.key) == ["sheet-key", "sheet-key"])

    let request = source.requests[1].request
    #expect(request.host == "imap.example.org")
    #expect(request.imapPort == 993)
    #expect(request.imapSecurity == .tls)
    #expect(request.username == "owner@example.org")
    #expect(request.password == Data("app-password".utf8))
    #expect(request.displayName == "owner@example.org", "an empty name uses the address")
    #expect(request.identities == [
        BridgeIdentity(
            email: "owner@example.org", displayName: "Owner", isDefault: true,
            sendable: .unavailable
        ),
    ])
    #expect(!request.description.contains("app-password"))
}

@MainActor
@Test func aFieldRefusalStaysByItsField() async {
    let source = FakeImapAccountSetupSource(answers: [
        .failure(.invalidInput(field: "password", message: "the server refused this username or password")),
        .failure(.invalidInput(field: "certificate", message: "the server's certificate is not trusted by this Mac")),
        .failure(.invalidInput(field: "smtp_port", message: "unexpected field")),
    ])
    let model = filled(source)

    await model.submit()
    #expect(model.failure(for: "password") == "The server refused this username or password.")
    #expect(model.failure(for: "host") == nil)
    #expect(model.generalFailure == nil, "an inline refusal does not repeat above the buttons")

    await model.submit()
    #expect(model.failure(for: "certificate") == "The server's certificate is not trusted by this Mac.")
    #expect(model.failure(for: "password") == nil, "a new attempt replaces the old refusal")

    await model.submit()
    #expect(model.generalFailure == "Unexpected field.", "a field the sheet lacks shows above the buttons")
}

@MainActor
@Test func anImapAccountAddedWithoutItsPasswordSaysSo() async {
    let source = FakeImapAccountSetupSource(answers: [
        .success(FakeImapAccountSetupSource.added(needsAttention: .storeRefused)),
    ])
    let model = filled(source)
    await model.submit()
    #expect(model.phase == .added(accountId: "account-1", needsAttention: .storeRefused))
}

@MainActor
@Test func nothingIsSubmittedWhileAFieldIsMissing() async {
    let source = FakeImapAccountSetupSource()
    let model = filled(source)
    model.password = ""
    await model.submit()
    #expect(source.requests.isEmpty)
    #expect(model.phase == .editing)
}
