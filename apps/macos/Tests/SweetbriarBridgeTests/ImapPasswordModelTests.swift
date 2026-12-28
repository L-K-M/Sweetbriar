// `ImapPasswordModel` (spec/08 "Changing the password"): the server has
// to accept the password before the sheet ends, a refusal keeps the
// field, and every attempt uses the sheet's one key.

import Foundation
import Testing
@testable import SweetbriarBridge

private final class FakeImapPasswordSource: ImapPasswordSource, @unchecked Sendable {
    struct Call: Equatable {
        var key: String
        var accountId: String
        /// Never the password itself, so a failed test can't print it.
        var bytes: Int
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    private var answers: [Result<Void, any Error>]

    init(answers: [Result<Void, any Error>] = []) {
        self.answers = answers
    }

    var calls: [Call] { lock.withLock { recorded } }

    func updateImapPassword(
        idempotencyKey: String, accountId: String, password: Data
    ) async throws {
        let answer: Result<Void, any Error> = lock.withLock {
            recorded.append(
                Call(key: idempotencyKey, accountId: accountId, bytes: password.count))
            return answers.isEmpty ? .success(()) : answers.removeFirst()
        }
        try answer.get()
    }
}

@MainActor
@Suite("IMAP password change")
struct ImapPasswordModelTests {
    private func model(
        _ source: FakeImapPasswordSource, address: String? = nil,
        username: String = "owner@example.org"
    ) -> ImapPasswordModel {
        ImapPasswordModel(
            source: source,
            account: Account(
                accountId: "account-1", kind: .imap, displayName: "Work", state: .needsAttention,
                stateReason: "The server refused the username or password", sortOrder: 1,
                username: username),
            address: address, idempotencyKey: "sheet-key")
    }

    @Test func anEmptyPasswordCantBeSent() async {
        let source = FakeImapPasswordSource()
        let model = model(source)
        for blank in ["", " \n"] {
            model.password = blank
            #expect(!model.canSubmit)
            await model.submit()
        }
        #expect(source.calls.isEmpty)
    }

    @Test func aRefusalKeepsTheFieldAndTheNextAttemptChangesIt() async {
        let refusal = CoreFailure.invalidInput(
            field: "password", message: "the server refused the username or password")
        let source = FakeImapPasswordSource(answers: [.failure(refusal)])
        let model = model(source)
        model.password = " renewed\n"

        await model.submit()

        #expect(model.phase == .editing)
        #expect(model.failure == "The server refused the username or password.")
        #expect(!model.password.isEmpty, "a refusal keeps what was typed")

        await model.submit()

        #expect(model.phase == .changed)
        #expect(model.failure == nil)
        #expect(model.password.isEmpty, "an accepted password is forgotten")
        let call = FakeImapPasswordSource.Call(key: "sheet-key", accountId: "account-1", bytes: 7)
        #expect(source.calls == [call, call])
    }

    @Test func aGroupedGmailAppPasswordIsCleanedBeforeTheServerSeesIt() async {
        let source = FakeImapPasswordSource()
        let model = model(source, address: "owner@gmail.com")
        model.password = "abcd efgh ijkl mnop"

        #expect(model.providerNote == "Gmail needs an app password. "
            + "Create one in your Google Account settings.")

        await model.submit()

        #expect(model.phase == .changed)
        #expect(source.calls.map(\.bytes) == [16])
    }

    @Test func aGmailUsernameSuppliesTheProviderWhenNoIdentityIsKnown() async {
        let source = FakeImapPasswordSource()
        let model = model(source, username: "Owner@GMAIL.com")
        model.password = "abcd efgh ijkl mnop"

        await model.submit()

        #expect(model.phase == .changed)
        #expect(source.calls.map(\.bytes) == [16])
    }

    @Test func anUnknownProviderKeepsAnInnerSpace() async {
        let source = FakeImapPasswordSource()
        let model = model(source, address: "owner@example.org")
        model.password = "two words"

        #expect(model.providerNote == nil)

        await model.submit()

        #expect(model.phase == .changed)
        #expect(source.calls.map(\.bytes) == [9])
    }
}
