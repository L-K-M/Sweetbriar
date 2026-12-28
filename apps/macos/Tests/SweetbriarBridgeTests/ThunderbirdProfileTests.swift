import Foundation
import Testing
@testable import SweetbriarBridge

private actor ThunderbirdCatalog: ComposeCatalogSource {
    func composeCatalog(preferredAccountId: String?) async throws -> ComposeCatalog {
        ComposeCatalog(identities: [], defaultIdentityId: nil)
    }
}

@Suite
struct ThunderbirdProfileTests {
    private typealias Failure = AccountImportPreview.Failure

    /// A fresh folder standing in for ~/Library/Thunderbird.
    private func base() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "thunderbird-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// A profile whose single account answers to `host`.
    @discardableResult
    private func profile(_ root: URL, _ name: String, host: String) throws -> URL {
        let folder = root.appending(path: name)
        try write("""
        user_pref("mail.accountmanager.accounts", "account1");
        user_pref("mail.account.account1.server", "server1");
        user_pref("mail.account.account1.identities", "id1");
        user_pref("mail.server.server1.type", "imap");
        user_pref("mail.server.server1.hostname", "\(host)");
        user_pref("mail.server.server1.socketType", 3);
        user_pref("mail.server.server1.userName", "owner@example.org");
        user_pref("mail.identity.id1.useremail", "owner@example.org");
        """, to: folder.appending(path: "prefs.js"))
        return folder
    }

    private func host(of rows: [ImportedImapAccount?]) throws -> String {
        try #require(rows.compactMap { $0 }.first).host
    }

    /// The host of the default profile's first account under `root`.
    private func defaultHost(_ root: URL) throws -> String {
        try host(of: ThunderbirdProfile.read(profile: nil, base: root))
    }

    @Test func preferencesReadEscapesAndValueKinds() {
        let text = """
        // a line comment
        user_pref("plain", "value");
        user_pref("escapes", "q\\" b\\\\ n\\n r\\r t\\t u\\u00e9 x\\x41");
        user_pref("port", 993);
        user_pref("negative", -1);
        user_pref("yes", true);
        user_pref("no", false);
        /* a block
           comment */
        user_pref("spaced" ,   "x"  ) ;
        user_pref("port", 143);
        """
        let prefs = ThunderbirdProfile.preferences(in: Data(text.utf8))
        #expect(prefs["plain"] == .string("value"))
        #expect(prefs["escapes"] == .string("q\" b\\ n\n r\r t\t u\u{00e9} xA"))
        #expect(prefs["port"] == .integer(143))
        #expect(prefs["negative"] == .integer(-1))
        #expect(prefs["yes"] == .boolean(true))
        #expect(prefs["no"] == .boolean(false))
        #expect(prefs["spaced"] == .string("x"))
        #expect(prefs.count == 7)
    }

    @Test func malformedLinesAreIgnored() {
        let text = """
        user_pref("kept", "yes");
        user_pref("no value", );
        user_pref("unterminated", "abc
        user_pref("kept too", "yes");
        pref("another call", "no");
        user_pref("no close", "x";
        user_pref("bad escape", "a\\qb");
        user_pref("lone surrogate", "\\ud800");
        user_pref("fraction", 1.5);
        user_pref("bare word", value);
        """
        let prefs = ThunderbirdProfile.preferences(in: Data(text.utf8))
        #expect(prefs == ["kept": .string("yes"), "kept too": .string("yes")])
    }

    @Test func readsSeveralAccountsAndIdentities() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Profiles/work.default")
        try write("""
        user_pref("mail.accountmanager.accounts", "account1,account2");
        user_pref("mail.account.account1.server", "server1");
        user_pref("mail.account.account1.identities", "id1,id2");
        user_pref("mail.server.server1.type", "imap");
        user_pref("mail.server.server1.name", " Work ");
        user_pref("mail.server.server1.hostname", "imap.example.org");
        user_pref("mail.server.server1.port", 993);
        user_pref("mail.server.server1.socketType", 3);
        user_pref("mail.server.server1.userName", "owner@example.org");
        user_pref("mail.identity.id1.useremail", "owner@example.org");
        user_pref("mail.identity.id1.fullName", "Owner");
        user_pref("mail.identity.id2.useremail", "alias@example.org");
        user_pref("mail.identity.id2.fullName", "Alias");
        user_pref("mail.account.account2.server", "server2");
        user_pref("mail.account.account2.identities", "id3");
        user_pref("mail.server.server2.type", "imap");
        user_pref("mail.server.server2.hostname", "imap.example.net");
        user_pref("mail.server.server2.socketType", 3);
        user_pref("mail.server.server2.userName", "alex");
        user_pref("mail.server.server2.authMethod", 10);
        user_pref("mail.identity.id3.useremail", "alex@example.net");
        user_pref("mail.identity.id3.fullName", "Alex");
        """, to: folder.appending(path: "prefs.js"))

        let rows = try ThunderbirdProfile.read(profile: folder)
        try #require(rows.count == 2)
        let work = try #require(rows[0])
        #expect(work.email == "owner@example.org")
        #expect(work.displayName == "Work")
        #expect(work.senderName == "Owner")
        #expect(work.username == "owner@example.org")
        #expect(work.host == "imap.example.org")
        #expect(work.port == 993)
        #expect(work.security == .tls)

        // An OAuth account is offered like any other; no port means the
        // default of its socket type.
        let alex = try #require(rows[1])
        #expect(alex.email == "alex@example.net")
        #expect(alex.senderName == "Alex")
        #expect(alex.username == "alex")
        #expect(alex.port == 993)
        #expect(alex.security == .tls)
    }

    @Test func portDefaultsFollowTheSocketType() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Profiles/ports.default")
        try write("""
        user_pref("mail.accountmanager.accounts", "a1,a2,a3,a4");
        user_pref("mail.account.a1.server", "s1");
        user_pref("mail.account.a2.server", "s2");
        user_pref("mail.account.a3.server", "s3");
        user_pref("mail.account.a4.server", "s4");
        user_pref("mail.server.s1.type", "imap");
        user_pref("mail.server.s1.hostname", "one.example.org");
        user_pref("mail.server.s1.socketType", 3);
        user_pref("mail.server.s1.userName", "owner@example.org");
        user_pref("mail.server.s2.type", "imap");
        user_pref("mail.server.s2.hostname", "two.example.org");
        user_pref("mail.server.s2.socketType", 2);
        user_pref("mail.server.s2.userName", "owner@example.org");
        user_pref("mail.server.s3.type", "imap");
        user_pref("mail.server.s3.hostname", "three.example.org");
        user_pref("mail.server.s3.socketType", 0);
        user_pref("mail.server.s3.userName", "owner@example.org");
        user_pref("mail.server.s4.type", "imap");
        user_pref("mail.server.s4.hostname", "four.example.org");
        user_pref("mail.server.s4.port", 1143);
        user_pref("mail.server.s4.socketType", 3);
        user_pref("mail.server.s4.userName", "owner@example.org");
        """, to: folder.appending(path: "prefs.js"))

        let rows = try ThunderbirdProfile.read(profile: folder).compactMap { $0 }
        try #require(rows.count == 4)
        #expect(rows.map(\.port) == [993, 143, 143, 1143])
        #expect(rows.map(\.security) == [.tls, .startTls, .startTls, .tls])
        #expect(rows.allSatisfy { $0.email == "owner@example.org" })
    }

    @Test func skipsEverythingThatIsNotAnImportableImapAccount() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Profiles/mixed.default")
        try write("""
        user_pref("mail.accountmanager.accounts", "a1,a2,a3,a4,a5,a6,a7,a8");
        user_pref("mail.account.a1.server", "s1");
        user_pref("mail.account.a2.server", "s2");
        user_pref("mail.account.a3.server", "s3");
        user_pref("mail.account.a4.server", "s4");
        user_pref("mail.account.a5.server", "s5");
        user_pref("mail.account.a6.server", "s6");
        user_pref("mail.account.a7.server", "s7");
        user_pref("mail.account.a8.server", "s8");
        user_pref("mail.server.s1.type", "pop3");
        user_pref("mail.server.s1.hostname", "pop.example.org");
        user_pref("mail.server.s1.userName", "owner@example.org");
        user_pref("mail.server.s2.type", "nntp");
        user_pref("mail.server.s2.hostname", "news.example.org");
        user_pref("mail.server.s2.userName", "owner@example.org");
        user_pref("mail.server.s3.type", "none");
        user_pref("mail.server.s3.hostname", "Local Folders");
        user_pref("mail.server.s3.userName", "owner@example.org");
        user_pref("mail.server.s4.type", "imap");
        user_pref("mail.server.s4.hostname", "127.0.0.1");
        user_pref("mail.server.s4.userName", "owner@example.org");
        user_pref("mail.server.s5.type", "imap");
        user_pref("mail.server.s5.hostname", "localhost");
        user_pref("mail.server.s5.userName", "owner@example.org");
        user_pref("mail.server.s6.type", "imap");
        user_pref("mail.server.s6.userName", "owner@example.org");
        user_pref("mail.server.s7.type", "imap");
        user_pref("mail.server.s7.hostname", "imap.example.org");
        user_pref("mail.server.s8.type", "imap");
        user_pref("mail.server.s8.hostname", "imap.example.org");
        user_pref("mail.server.s8.userName", "owner@example.org");
        user_pref("mail.identity.id8.useremail", "owner@example.org");
        """, to: folder.appending(path: "prefs.js"))

        let rows = try ThunderbirdProfile.read(profile: folder)
        try #require(rows.count == 8)
        #expect(rows.compactMap { $0 }.count == 1)
        #expect(rows[7]?.email == "owner@example.org")
        // The account list decides the rows, so a server nothing points at
        // is not counted.
        #expect(rows[0] == nil)
    }

    @Test func previewCountsSkippedEntries() async throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try profile(root, "Profiles/one.default", host: "imap.example.org")
        try write("""
        user_pref("mail.accountmanager.accounts", "account1,account2");
        user_pref("mail.account.account1.server", "server1");
        user_pref("mail.account.account1.identities", "id1");
        user_pref("mail.server.server1.type", "imap");
        user_pref("mail.server.server1.hostname", "imap.example.org");
        user_pref("mail.server.server1.socketType", 3);
        user_pref("mail.server.server1.userName", "owner@example.org");
        user_pref("mail.identity.id1.useremail", "owner@example.org");
        user_pref("mail.account.account2.server", "server2");
        user_pref("mail.server.server2.type", "pop3");
        user_pref("mail.server.server2.hostname", "pop.example.org");
        """, to: folder.appending(path: "prefs.js"))

        let preview = try await AccountImportPreview.load(
            .thunderbird(profile: folder), catalog: ThunderbirdCatalog())
        #expect(preview.accounts.count == 1)
        #expect(preview.skipped == 1)
        #expect(preview.accounts[0].email == "owner@example.org")
    }

    @Test(arguments: ["\n", "\r\n"])
    func profileSelectionAcceptsBothLineEndings(_ newline: String) throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        try profile(root, "Profiles/work", host: "work.example.org")
        try profile(root, "Profiles/home", host: "home.example.org")
        let ini = root.appending(path: "profiles.ini")
        let profiles = [
            "[Profile0]", "Path=Profiles/home", "Default=1",
            "[Profile1]", "Path=Profiles/work",
        ].joined(separator: newline)
        try write(profiles, to: ini)
        #expect(try defaultHost(root) == "home.example.org")

        // profiles.ini can also have been edited on another platform.
        try write(profiles + "\n[InstallABC]\r\nDefault=Profiles/work\r\n", to: ini)
        #expect(try defaultHost(root) == "work.example.org")
    }

    @Test func defaultProfilePrefersTheInstallSection() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        try profile(root, "Profiles/first.default", host: "first.example.org")
        try profile(root, "Profiles/second.default", host: "second.example.org")
        try write("""
        [Profile0]
        Name=first
        IsRelative=1
        Path=Profiles/first.default
        Default=1

        [Profile1]
        Name=second
        IsRelative=1
        Path=Profiles/second.default

        [Install4F96B7C1B7A4E4C0]
        Default=Profiles/second.default
        Locked=1
        """, to: root.appending(path: "profiles.ini"))
        #expect(try defaultHost(root) == "second.example.org")
    }

    @Test func defaultProfileFallsBackToTheMarkedThenTheOnlyProfile() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        try profile(root, "Profiles/first.default", host: "first.example.org")
        try profile(root, "Profiles/second.default", host: "second.example.org")
        let ini = root.appending(path: "profiles.ini")

        try write("""
        [Profile0]
        Name=first
        IsRelative=1
        Path=Profiles/first.default

        [Profile1]
        Name=second
        IsRelative=1
        Path=Profiles/second.default
        Default=1
        """, to: ini)
        #expect(try defaultHost(root) == "second.example.org")

        // Two profiles and nothing to choose between them is an error, not
        // a guess.
        try write("""
        [Profile0]
        Name=first
        IsRelative=1
        Path=Profiles/first.default

        [Profile1]
        Name=second
        IsRelative=1
        Path=Profiles/second.default
        """, to: ini)
        #expect(throws: Failure.unreadableProfile) {
            try ThunderbirdProfile.read(profile: nil, base: root)
        }

        try write("""
        ; a comment
        [Profile0]
        Name=only
        IsRelative=1
        Path=Profiles/first.default
        """, to: ini)
        #expect(try defaultHost(root) == "first.example.org")
    }

    @Test func readsRelativeAndAbsoluteProfilePaths() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = try base()
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        try profile(root, "Profiles/relative.default", host: "relative.example.org")
        let absolute = try profile(elsewhere, "absolute.default", host: "absolute.example.org")
        let ini = root.appending(path: "profiles.ini")

        try write("""
        [Profile0]
        Name=relative
        IsRelative=1
        Path=Profiles/relative.default
        """, to: ini)
        #expect(try defaultHost(root) == "relative.example.org")

        try write("""
        [Profile0]
        Name=absolute
        IsRelative=0
        Path=\(absolute.path(percentEncoded: false))
        """, to: ini)
        #expect(try defaultHost(root) == "absolute.example.org")
    }

    @Test func profilePathCannotEscapeTheThunderbirdFolder() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try base()
        defer { try? FileManager.default.removeItem(at: outside) }
        try profile(outside, "escape.default", host: "escape.example.org")
        let ini = root.appending(path: "profiles.ini")

        for path in ["../\(outside.lastPathComponent)/escape.default",
                     "Profiles/../../\(outside.lastPathComponent)/escape.default"] {
            try write("""
            [Profile0]
            Name=escape
            IsRelative=1
            Path=\(path)
            """, to: ini)
            #expect(throws: Failure.unreadableProfile) {
                try ThunderbirdProfile.read(profile: nil, base: root)
            }
        }

        // A symlink inside the folder is no way out either.
        try FileManager.default.createDirectory(
            at: root.appending(path: "Profiles"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "Profiles/link.default"),
            withDestinationURL: outside.appending(path: "escape.default"))
        try write("""
        [Profile0]
        Name=link
        IsRelative=1
        Path=Profiles/link.default
        """, to: ini)
        #expect(throws: Failure.unreadableProfile) {
            try ThunderbirdProfile.read(profile: nil, base: root)
        }
    }

    @Test func missingUnreadableAndUnsafeFiles() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Profiles/empty.default")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // No prefs.js at all.
        #expect(throws: Failure.unreadableProfile) { try ThunderbirdProfile.read(profile: folder) }
        // No profiles.ini at all.
        #expect(throws: Failure.unreadableProfile) {
            try ThunderbirdProfile.read(profile: nil, base: root)
        }
        // A profile that is not a folder.
        let file = root.appending(path: "not-a-folder")
        try Data("x".utf8).write(to: file)
        #expect(throws: Failure.unreadableProfile) { try ThunderbirdProfile.read(profile: file) }

        // A directory where prefs.js should be.
        try FileManager.default.createDirectory(
            at: folder.appending(path: "prefs.js"), withIntermediateDirectories: true)
        #expect(throws: Failure.unreadableProfile) { try ThunderbirdProfile.read(profile: folder) }
        try FileManager.default.removeItem(at: folder.appending(path: "prefs.js"))

        // A symlinked prefs.js, whatever it points at.
        let real = root.appending(path: "elsewhere.js")
        try Data("user_pref(\"a\", 1);".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "prefs.js"), withDestinationURL: real)
        #expect(throws: Failure.unreadableProfile) { try ThunderbirdProfile.read(profile: folder) }
        try FileManager.default.removeItem(at: folder.appending(path: "prefs.js"))

        // A named pipe must not hold up the read.
        #expect(mkfifo(folder.appending(path: "prefs.js").path(percentEncoded: false), 0o600) == 0)
        #expect(throws: Failure.unreadableProfile) { try ThunderbirdProfile.read(profile: folder) }
        try FileManager.default.removeItem(at: folder.appending(path: "prefs.js"))
    }

    @Test func oversizedFilesAreRefused() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Profiles/big.default")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 16 * 1024 * 1024 + 1).write(to: folder.appending(path: "prefs.js"))
        #expect(throws: Failure.profileTooLarge) { try ThunderbirdProfile.read(profile: folder) }

        try Data("user_pref(\"a\", 1);".utf8).write(to: folder.appending(path: "prefs.js"))
        try Data(count: 1024 * 1024 + 1).write(to: root.appending(path: "profiles.ini"))
        #expect(throws: Failure.profileTooLarge) {
            try ThunderbirdProfile.read(profile: nil, base: root)
        }
    }

    @Test func anEmptyOrUnrelatedProfileHasNoAccounts() throws {
        let root = try base()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Profiles/other.default")
        try write("user_pref(\"mail.server.server1.type\", \"imap\");",
                  to: folder.appending(path: "prefs.js"))
        #expect(try ThunderbirdProfile.read(profile: folder).isEmpty)
    }
}
