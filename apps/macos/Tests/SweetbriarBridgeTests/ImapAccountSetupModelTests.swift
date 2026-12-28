// `ImapAccountSetupModel` (plan M2.18, spec/10 "Generic IMAP"): the
// standard ports follow the security choice unless a port was typed;
// a known domain fills only what the sheet itself last wrote; no
// submission while a field is missing; one idempotency key for every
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

/// Compare a password with what it should be without putting either
/// value into a failure message (spec/10).
private func expectPassword(_ password: String, is expected: String,
                            sourceLocation: SourceLocation = #_sourceLocation) {
    let same = password.utf8.elementsEqual(expected.utf8)
    #expect(same, "the password isn't the expected one", sourceLocation: sourceLocation)
}

@MainActor
@Test func imapDefaultsAndMissingFields() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    #expect(model.port == 993)
    #expect(model.security == .tls)
    #expect(model.missing == ["an email address", "the server", "the password"])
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
    // Kept for a retry, and never shown in a failure message.
    expectPassword(model.password, is: "app-password")

    await model.submit()
    #expect(model.phase == .added(accountId: "account-1", needsAttention: nil))
    let cleared = model.password.isEmpty
    #expect(cleared, "the password is cleared once stored")
    #expect(source.requests.map(\.key) == ["sheet-key", "sheet-key"])

    let request = source.requests[1].request
    #expect(request.host == "imap.example.org")
    #expect(request.imapPort == 993)
    #expect(request.imapSecurity == .tls)
    #expect(request.username == "owner@example.org")
    let sentPassword = request.password == Data("app-password".utf8)
    #expect(sentPassword)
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

@MainActor
@Test func aKnownDomainFillsTheServerFieldsTheUserLeftAlone() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    model.username = " Owner@Gmail.COM "
    model.commit(.username)
    #expect(model.username == "Owner@Gmail.COM")
    #expect(model.host == "imap.gmail.com")
    #expect(model.port == 993)
    #expect(model.security == .tls)
    #expect(model.providerNote == "Gmail needs an app password. "
        + "Create one in your Google Account settings.")

    model.email = " owner@fastmail.com "
    model.commit(.email)
    #expect(model.email == "owner@fastmail.com")
    #expect(model.host == "imap.fastmail.com", "the sheet's own value follows the address")
    #expect(model.providerNote == "Fastmail needs an app password. "
        + "Create one in your Fastmail settings.")
}

@MainActor
@Test func theUsersOwnServerFieldsAreNeverReplaced() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    model.host = "mail.example.org"
    model.security = .startTls
    model.port = 1993
    model.email = "owner@gmail.com"
    model.commit(.email)
    #expect(model.host == "mail.example.org")
    #expect(model.port == 1993)
    #expect(model.security == .startTls)

    model.email = "owner@yahoo.com"
    model.commit(.email)
    #expect(model.host == "mail.example.org")
    #expect(model.port == 1993)
    #expect(model.security == .startTls)
}

@MainActor
@Test func anEditedSheetValueBecomesTheUsers() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    model.email = "owner@gmail.com"
    model.commit(.email)
    model.host = "imap.googlemail.com"
    model.email = "owner@yahoo.com"
    model.commit(.email)
    #expect(model.host == "imap.googlemail.com")
    #expect(model.providerNote == "Yahoo needs an app password. "
        + "Create one in your Yahoo account security settings.")
}

@MainActor
@Test func aDomainWithoutSettingsFillsNothing() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    model.email = "owner@example.org"
    model.commit(.email)
    #expect(model.host.isEmpty)
    #expect(model.providerNote == nil)

    model.email = "owner@outlook.com"
    model.commit(.email)
    #expect(model.host.isEmpty)
    #expect(model.port == 993)
    #expect(model.security == .tls)
    #expect(model.providerNote == "Microsoft doesn't accept a password for this address, "
        + "so it can't be added here.")
}

@MainActor
@Test func changingToADomainWithoutSettingsClearsTheSheetsOwnValues() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    model.email = "owner@gmail.com"
    model.commit(.email)
    #expect(model.host == "imap.gmail.com")

    model.email = "owner@example.org"
    model.commit(.email)
    #expect(model.host.isEmpty)
    #expect(model.port == 993)
    #expect(model.security == .tls)

    model.email = "owner@gmail.com"
    model.commit(.email)
    #expect(model.host == "imap.gmail.com")

    model.email = "owner@outlook.com"
    model.commit(.email)
    #expect(model.host.isEmpty)
    #expect(model.providerNote == "Microsoft doesn't accept a password for this address, "
        + "so it can't be added here.")
}

@MainActor
@Test func changingAddressPreservesTheUsersOwnServerFields() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    model.email = "owner@gmail.com"
    model.commit(.email)
    model.host = "imap.googlemail.com"
    model.security = .startTls
    model.port = 1993

    model.email = "owner@example.org"
    model.commit(.email)
    #expect(model.host == "imap.googlemail.com")
    #expect(model.port == 1993)
    #expect(model.security == .startTls)
}

@MainActor
@Test func finishingAFieldDropsSurroundingWhitespaceAndLineBreaks() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    model.host = " imap.example.org \n"
    model.username = " owner@example.org\t"
    model.email = " owner@example.org \n"
    model.commit(.host)
    model.commit(.username)
    model.commit(.email)
    #expect(model.host == "imap.example.org")
    #expect(model.username == "owner@example.org")
    #expect(model.email == "owner@example.org")
}

@MainActor
@Test func aPastedAppPasswordLosesItsSpaces() async {
    let source = FakeImapAccountSetupSource(answers: [.success(FakeImapAccountSetupSource.added())])
    let model = filled(source)
    model.email = "owner@gmail.com"
    model.commit(.email)
    model.password = "  abcd efgh ijkl mnop\n"
    model.commit(.password)
    expectPassword(model.password, is: "abcdefghijklmnop")

    model.password = "\tabcd efgh ijkl mnop "
    await model.submit()
    let sent = source.requests[0].request.password == Data("abcdefghijklmnop".utf8)
    #expect(sent, "Add Account cleans the password too")
}

@MainActor
@Test func aTypedInnerSpaceIsKept() {
    let model = ImapAccountSetupModel(source: FakeImapAccountSetupSource())
    model.email = "owner@icloud.com"
    model.commit(.email)
    model.password = " abcd efgh ijkl mnop "
    model.commit(.password)
    expectPassword(model.password, is: "abcd efgh ijkl mnop")

    model.email = "owner@gmail.com"
    model.commit(.email)
    model.password = " abcd efgh ijkl mno "
    model.commit(.password)
    let kept = model.password.utf8.elementsEqual("abcd efgh ijkl mno".utf8)
    #expect(kept, "only 16 letters or digits are joined")
}

@MainActor
@Test func aWhitespaceOnlyPasswordIsStillMissing() {
    let model = filled(FakeImapAccountSetupSource())
    model.password = " \n "
    #expect(model.missing.contains("the password"))
    #expect(!model.canSubmit)
}

@MainActor
@Test func anAddressAndAPasswordAreEnoughForAKnownProvider() async {
    let source = FakeImapAccountSetupSource(answers: [.success(FakeImapAccountSetupSource.added())])
    let model = ImapAccountSetupModel(source: source)
    model.email = "owner@posteo.de"
    model.commit(.email)
    model.password = "secret"
    #expect(model.missing.isEmpty)

    await model.submit()

    let request = source.requests[0].request
    #expect(request.host == "posteo.de")
    #expect(request.username == "owner@posteo.de", "an empty username uses the address")
}
