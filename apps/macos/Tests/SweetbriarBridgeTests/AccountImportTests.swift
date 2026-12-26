import CoreServices
import Foundation
import Testing
@testable import SweetbriarBridge

private actor ImportCatalog: ComposeCatalogSource {
    let fail: Bool
    /// Microsoft 365 mailboxes by account ID, primary address last.
    let connected: [(id: String, email: String)]
    init(fail: Bool = false, connected: [(id: String, email: String)] = []) {
        self.fail = fail
        self.connected = connected
    }

    func composeCatalog(preferredAccountId: String?) async throws -> ComposeCatalog {
        if fail { throw CoreFailure.unavailable(reason: "private detail") }
        let existing = ComposeIdentity(
            identityId: "1", accountId: "work", accountName: "Renamed", accountKind: .imap,
            email: "ALEX@example.org", displayName: "", replyTo: nil, signatureSource: nil,
            isDefault: true, sendable: .unavailable, revision: 1)
        let mailboxes = connected.enumerated().map { index, mailbox in
            ComposeIdentity(
                identityId: "m\(index)", accountId: mailbox.id, accountName: "", accountKind: .graph,
                email: mailbox.email, displayName: "", replyTo: nil, signatureSource: nil,
                isDefault: !connected[(index + 1)...].contains { $0.id == mailbox.id },
                sendable: .validated, revision: 1)
        }
        return ComposeCatalog(identities: [existing] + mailboxes, defaultIdentityId: nil)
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
            "malformed", row(type: 2), row(type: 5),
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

    /// An Exchange entry as MailMaven saves it: no server name or login
    /// unless it has one, and the service addresses one per line.
    private func exchange(
        type: Int, email: String?, login: String? = nil, service: String? = nil, host: String? = nil
    ) -> [String: Any] {
        var entry: [String: Any] = [
            "type": type, "name": " Office ", "port_number": 0, "ssl": true, "provider_type": 4,
            "authentication_method": "oauth", "properties": "private detail"
        ]
        entry["login_name"] = login
        entry["hostname"] = host
        entry["ews_service_url"] = service
        entry["email_address_list"] = email.map { [["address": $0, "address_comment": "Alex"]] }
        return entry
    }

    @Test @MainActor
    func exchangeAccountsLeadToMicrosoft365() async throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url) }
        let cloud = "https://outlook.office365.com/EWS/Exchange.asmx"
        let rows: [[String: Any]] = [
            exchange(type: 8, email: "graph@example.org"),
            exchange(type: 4, email: "ews@example.org", login: "ews@example.org", service: cloud + "\nhttps://old.example.org/"),
            // MailMaven itself uses Microsoft's server when none is saved.
            exchange(type: 9, email: nil, login: "login@example.org"),
            exchange(type: 8, email: "Alex@example.org"),
            exchange(type: 4, email: "own@example.org", login: #"OFFICE\alex"#,
                     service: "https://Mail.example.org/EWS/Exchange.asmx"),
            exchange(type: 4, email: "host@example.org", host: "exchange.example.org"),
            exchange(type: 4, email: "fake@example.org", service: "https://office365.com.example.org/"),
            // Without an address there is nothing to sign in as.
            exchange(type: 8, email: nil, login: #"OFFICE\alex"#),
            exchange(type: 8, email: "graph@example.org\u{202e}moc"),
            // MailMaven's own local store isn't an account.
            ["type": 3, "name": "Maven Local"], ["type": 10, "name": "Maven Local"]
        ]
        try PropertyListSerialization.data(
            fromPropertyList: ["accounts": rows], format: .binary, options: 0).write(to: url)
        var preview = try await AccountImportPreview.load(.mailMaven(url), catalog: ImportCatalog())
        #expect(preview.accounts.isEmpty)
        #expect(!preview.isEmpty)
        #expect(preview.skipped == 2)
        try #require(preview.exchange.count == 7)
        #expect(preview.exchange.map(\.email) == [
            "graph@example.org", "ews@example.org", "login@example.org", "Alex@example.org",
            "own@example.org", "host@example.org", "fake@example.org"
        ])
        #expect(preview.exchange.map(\.server) == [
            .microsoft365, .microsoft365, .microsoft365, .microsoft365,
            .own("mail.example.org"), .own("exchange.example.org"), .own("office365.com.example.org")
        ])
        #expect(preview.exchange.allSatisfy { $0.displayName == "Office" })
        #expect(!String(reflecting: preview.exchange).contains("private detail"))

        // The archive holds alex@example.org already.
        #expect(preview.exchange.map(preview.alreadyAdded) == [false, false, false, true, false, false, false])
        let archive = ImportCatalog(connected: [
            ("a", "Graph@example.org"), ("b", "old@example.org"), ("b", "other@example.org"), ("c", "ews@example.org")
        ])
        let graph = preview.exchange[0], ews = preview.exchange[1], login = preview.exchange[2]
        #expect(await preview.recordSignIn(graph, connected: "a", catalog: archive) == nil)
        #expect(preview.alreadyAdded(graph))
        // Microsoft's page signed in another mailbox than the one asked for.
        #expect(await preview.recordSignIn(ews, connected: "b", catalog: archive) == "other@example.org")
        #expect(!preview.alreadyAdded(ews))
        #expect(await preview.recordSignIn(ews, connected: "c", catalog: archive) == nil)
        #expect(preview.alreadyAdded(ews))
        // The account is connected even if the archive can't name it now.
        #expect(preview.hasAnotherAccount)
        #expect(await preview.recordSignIn(login, connected: "d", catalog: ImportCatalog(fail: true)) == nil)
        #expect(preview.alreadyAdded(login))
        // What is left can't be added, so there is nothing to go back for.
        #expect(!preview.hasAnotherAccount)
    }

    @Test @MainActor
    func anImapAccountLeavesExchangeOnesToAdd() async throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url) }
        var imap = row(type: 1)
        imap["email_address_list"] = [["address": "imap@example.org"]]
        let rows = [imap, exchange(type: 8, email: "graph@example.org")]
        try PropertyListSerialization.data(
            fromPropertyList: ["accounts": rows], format: .binary, options: 0).write(to: url)
        var preview = try await AccountImportPreview.load(.mailMaven(url), catalog: ImportCatalog())
        let source = FakeImapAccountSetupSource()
        let model = try #require(preview.accounts.first).review(using: source)
        model.password = "fresh"
        await model.submit()
        #expect(preview.hasAnotherAccount(after: model))
        preview.recordAddition(model)
        #expect(preview.hasAnotherAccount)
        let mailbox = try #require(preview.exchange.first)
        let archive = ImportCatalog(connected: [("a", "graph@example.org")])
        #expect(await preview.recordSignIn(mailbox, connected: "a", catalog: archive) == nil)
        #expect(!preview.hasAnotherAccount)
    }

    /// Microsoft's own addresses are personal accounts, which need
    /// another sign-in than an organization's.
    @Test(arguments: [
        ("alex@outlook.com", true), ("alex@Hotmail.co.uk", true), ("alex@live.nl", true), ("alex@msn.com", true),
        ("alex@outlook.com.au", true), ("alex@live.example.com", false), ("alex@myoutlook.com", false),
        ("alex@example.org", false)
    ])
    func personalAccountsAreToldApart(_ email: String, _ personal: Bool) throws {
        let account = try #require(ImportedExchangeAccount(name: "", host: "outlook.com", username: "", email: email))
        #expect(account.server == (personal ? .personal : .microsoft365))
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
