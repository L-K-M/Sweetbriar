import AppKit
import Foundation
import SweetbriarBridge
import Testing

@testable import Sweetbriar

private final class UnusedSheetSource:
    MailAccountSetupSource, AccountSetupSource, ProtonSignInSource, @unchecked Sendable
{
    func addImapAccount(
        idempotencyKey: String, request: ImapAccountRequest
    ) async throws -> BridgeAccountAdded {
        throw CancellationError()
    }

    func composeCatalog(preferredAccountId: String?) async throws -> ComposeCatalog {
        throw CancellationError()
    }

    func connectGraph(
        idempotencyKey: String, tenant: String?, client: String, code: Data, verifier: Data
    ) async throws -> String {
        throw CancellationError()
    }

    func addBridgeAccount(
        idempotencyKey: String, request: BridgeAccountRequest
    ) async throws -> BridgeAccountAdded {
        throw CancellationError()
    }

    func bridgeCertificate(port: UInt16, security: EndpointSecurity) async throws -> String {
        throw CancellationError()
    }

    func certificateFingerprint(pem: Data) throws -> String {
        throw CancellationError()
    }

    func beginProtonSignIn(
        idempotencyKey: String, params: ProtonSignInRequest
    ) async throws -> BeginProtonSignIn {
        throw CancellationError()
    }

    func continueProtonSignIn(
        signInId: String, step: ProtonSignInStep
    ) async throws -> ProtonSignInState {
        throw CancellationError()
    }

    func cancelProtonSignIn(signInId: String) async throws {
        throw CancellationError()
    }

    func disconnectAccount(accountId: String) async throws {
        throw CancellationError()
    }
}

@MainActor
@Suite("account sheet admission")
struct AccountSheetAdmissionTests {
    /// A second account sheet must not be queued behind whichever sheet
    /// already owns the main window.
    @Test func accountSheetsDoNotQueueBehindAnotherSheet() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let sentinel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false)
        sentinel.isReleasedWhenClosed = false
        window.orderFront(nil)
        window.beginSheet(sentinel)
        defer { window.close() }

        let source = UnusedSheetSource()
        let writes = ArchiveWriteTasks()
        let proton = ProtonSignInSheet(
            window: window, source: source, writes: writes, canWrite: { true })
        proton.begin()
        #expect(proton.sheet == nil)
        #expect(window.attachedSheet === sentinel)

        let imap = ImapAccountSheet(
            window: window, source: source, writes: writes, canWrite: { true })
        imap.begin()
        #expect(window.attachedSheet === sentinel)

        let bridge = BridgeAccountSheet(
            window: window, source: source, writes: writes, canWrite: { true })
        bridge.begin()
        #expect(window.attachedSheet === sentinel)

        window.endSheet(sentinel)
        proton.begin()
        let signIn = try #require(proton.sheet)
        #expect(window.attachedSheet === signIn)
        proton.retire()
        #expect(window.attachedSheet == nil)
    }
}
