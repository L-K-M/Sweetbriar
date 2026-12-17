import CoreServices
import Foundation
import Testing
@testable import SweetbriarBridge

private actor ImportCatalog: ComposeCatalogSource {
    let fail: Bool
    init(fail: Bool = false) { self.fail = fail }

    func composeCatalog(preferredAccountId: String?) async throws -> ComposeCatalog {
        if fail { throw CoreFailure.unavailable(reason: "private detail") }
        let existing = ComposeIdentity(
            identityId: "1", accountId: "work", accountName: "Renamed", accountKind: .imap,
            email: "ALEX@example.org", displayName: "", replyTo: nil, signatureSource: nil,
            isDefault: true, sendable: .unavailable, revision: 1)
        return ComposeCatalog(identities: [existing], defaultIdentityId: nil)
    }
}

@Suite
struct AccountImportTests {
    private typealias Failure = AccountImportPreview.Failure
    private typealias Descriptor = NSAppleEventDescriptor

    private func file() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".plist")
    }

    private func row(type: Int = 0, host: String = "imap.example.org",
                     port: Int = 993, ssl: Bool = true) -> [String: Any] {
        [
            "type": type, "name": " Work ", "hostname": host, "port_number": port,
            "ssl": ssl, "login_name": "alex",
            "email_address_list": [
                ["address": "alex@example.org", "address_comment": "Alex Example"],
                ["address": "alias@example.org", "address_comment": "Alias"]
            ],
            "login_password": "do-not-import", "properties": "private detail"
        ]
    }

    @Test(arguments: [PropertyListSerialization.PropertyListFormat.xml, .binary])
    @MainActor
    func reviewAndAdd(_ format: PropertyListSerialization.PropertyListFormat) async throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url) }
        let rows: [Any] = [
            "malformed", row(type: 2), row(type: 4), row(type: 8), row(type: 3),
            row(host: "127.0.0.1"), row(port: 0), row(port: 65536),
            row(host: "imap.example.org\u{202e}moc"), row(host: "host:password@evil.test"),
            row(), ["type": 6, "hostname": "imap.example.com", "login_name": "test@example.com",
                    "port_number": 1143, "ssl": false] as [String: Any]
        ]
        let bytes = try PropertyListSerialization.data(
            fromPropertyList: ["version": 1, "accounts": rows] as [String: Any], format: format, options: 0)
        try bytes.write(to: url)
        var preview = try await AccountImportPreview.load(.mailMaven(url), catalog: ImportCatalog())
        #expect(try Data(contentsOf: url) == bytes)
        #expect(preview.skipped == rows.count - 2)
        let work = try #require(preview.accounts.first)
        #expect(preview.alreadyAdded(work))
        #expect(work.email == "alex@example.org")
        #expect(work.displayName == "Work")
        #expect(work.senderName == "Alex Example")
        #expect(work.username == "alex")
        #expect(work.security == .tls)
        #expect(work.port == 993)
        #expect(!String(reflecting: work).contains("do-not-import"))

        let other = try #require(preview.accounts.last)
        #expect(!preview.alreadyAdded(other))
        let source = FakeImapAccountSetupSource()
        let first = work.review(using: source)
        first.password = "previous account"
        let retry = work.review(using: source)
        #expect(first.idempotencyKey == retry.idempotencyKey)
        #expect(retry.password.isEmpty)
        let model = other.review(using: source)
        #expect(first.idempotencyKey != model.idempotencyKey)
        #expect(model.password.isEmpty)
        #expect(model.missing == ["the password"])
        await model.submit()
        #expect(source.requests.isEmpty)
        model.password = "fresh"
        model.displayName = "Edited"
        await model.submit()
        let request = try #require(source.requests.first?.request)
        #expect(source.requests.count == 1)
        #expect(request.displayName == "Edited")
        #expect(request.host == "imap.example.com")
        #expect(request.username == "test@example.com")
        #expect(request.password == Data("fresh".utf8))
        #expect(request.imapPort == 1143)
        #expect(request.imapSecurity == .startTls)
        #expect(request.identities.first?.email == "test@example.com")
        #expect(request.identities.first?.sendable == .unavailable)
        #expect(model.password.isEmpty)
        #expect(!preview.hasAnotherAccount(after: model))
        preview.recordAddition(model)
        #expect(preview.alreadyAdded(other))
    }

    @Test @MainActor
    func multipleAccountsKeepSeparateCredentialsAndTrackEditedAddresses() async throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url) }
        func account(_ email: String) -> [String: Any] {
            var entry = row(type: 1)
            entry["email_address_list"] = [["address": email], ["bad_alias": true]] as [Any]
            return entry
        }
        let rows = [account("first@example.org"), account("edited@example.org"), account("last@example.org")]
        try PropertyListSerialization.data(
            fromPropertyList: ["accounts": rows], format: .binary, options: 0).write(to: url)
        var preview = try await AccountImportPreview.load(.mailMaven(url), catalog: ImportCatalog())
        try #require(preview.accounts.count == 3)
        let source = FakeImapAccountSetupSource()
        let first = preview.accounts[0].review(using: source)
        first.email = "Edited@example.org"
        first.password = "only for first"
        await first.submit()
        #expect(preview.hasAnotherAccount(after: first))
        preview.recordAddition(first)
        #expect(preview.alreadyAdded(preview.accounts[0]))
        #expect(preview.alreadyAdded(preview.accounts[1]))
        #expect(!preview.alreadyAdded(preview.accounts[2]))
        let last = preview.accounts[2].review(using: source)
        #expect(last.password.isEmpty)
        last.password = "only for last"
        await last.submit()
        #expect(!preview.hasAnotherAccount(after: last))
        #expect(source.requests.map(\.key) == [first.idempotencyKey, last.idempotencyKey])
        #expect(source.requests.last?.request.password == Data("only for last".utf8))
    }

    @Test func unreadableMalformedOversizeAndEmptyBackup() throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: Failure.unreadableBackup) { try MailMavenBackup.read(url) }
        try Data("not a plist".utf8).write(to: url)
        #expect(throws: Failure.invalidBackup) { try MailMavenBackup.read(url) }
        try Data(count: 4 * 1024 * 1024 + 1).write(to: url)
        #expect(throws: Failure.tooLarge) { try MailMavenBackup.read(url) }
        try PropertyListEncoder().encode(["accounts": [Int]()]).write(to: url)
        #expect(try MailMavenBackup.read(url).isEmpty)
        try PropertyListEncoder().encode(["accounts": Array(0...256)]).write(to: url)
        #expect(throws: Failure.tooLarge) { try MailMavenBackup.read(url) }
    }

    @Test func catalogFailureDoesNotPresentDuplicatesAsNew() async throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url) }
        try PropertyListSerialization.data(
            fromPropertyList: ["accounts": [row(type: 1)]], format: .xml, options: 0).write(to: url)
        await #expect(throws: Failure.catalog) {
            try await AccountImportPreview.load(.mailMaven(url), catalog: ImportCatalog(fail: true))
        }
        #expect(!Failure.catalog.localizedDescription.contains("private detail"))
    }

    @Test func appleMailRequestsOnlyAccountSettings() throws {
        // Synthetic Apple event replies. No app launch or permission request.
        let reference = try #require(Descriptor.record().coerce(toDescriptorType: OSType(typeObjectSpecifier)))
        let accounts = Descriptor.list()
        accounts.insert(reference, at: 1)
        accounts.insert(reference, at: 2)
        accounts.insert(reference, at: 3)
        let emails = Descriptor.list()
        emails.insert(Descriptor(string: "alex@example.org"), at: 1)
        var values: [Descriptor] = [
            accounts, Descriptor(enumCode: 0x6574706f), // POP, skip without reading any fields
            Descriptor(enumCode: 0x6574696d), emails, Descriptor(string: "Work"),
            Descriptor(string: "imap.example.org"), Descriptor(int32: 143),
            Descriptor(boolean: true), Descriptor(string: "alex"), Descriptor(string: "Alex")
        ]
        var requested: [OSType] = []
        var calls = 0
        let result = try AppleMailAccounts.read(processID: 1) { event in
            calls += 1
            // The first account vanished while Mail was answering.
            if calls == 2 { throw NSError(domain: NSOSStatusErrorDomain, code: Int(errAENoSuchObject)) }
            #expect(event.eventID == kAEGetData)
            let object = try #require(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
            let key = try #require(object.forKeyword(AEKeyword(keyAEKeyData)))
            if requested.isEmpty {
                #expect(key.descriptorType == typeAbsoluteOrdinal)
                #expect(key.data == Descriptor(enumCode: OSType(kAEAll)).data)
            }
            requested.append(key.typeCodeValue)
            let reply = Descriptor(eventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEAnswer), targetDescriptor: nil, returnID: -1, transactionID: 0)
            reply.setParam(try #require(values.first), forKeyword: AEKeyword(keyDirectObject))
            values.removeFirst()
            return reply
        }
        #expect(values.isEmpty)
        #expect(Array(requested.dropFirst()) == [
            0x61747970, 0x61747970, 0x656d6164, 0x706e616d, 0x686f7374,
            0x706f7274, 0x75737373, 0x756e6d65, 0x666c6c6e
        ])
        try #require(result.count == 3)
        #expect(result[0] == nil)
        let account = try #require(result.compactMap { $0 }.first)
        #expect(account.security == .startTls)
        #expect(account.senderName == "Alex")
        #expect(account.username == "alex")
        #expect(account.email == "alex@example.org")
    }

    @Test func appleMailPermissionAndTimeout() {
        #expect(throws: Failure.automationDenied) {
            try AppleMailAccounts.read(processID: 1) { _ in
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(errAEEventNotPermitted))
            }
        }
        #expect(throws: Failure.mailUnavailable) {
            try AppleMailAccounts.read(processID: 1) { _ in
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(errAETimeout))
            }
        }
    }
}
