// Microsoft 365 sign-in rules (spec/04 "Sign-in and credentials"): the
// authorize URL, the S256 challenge, fresh randomness and strict
// callback validation, checked without a browser or a system session.

import AppKit
import AuthenticationServices
import Foundation
import Testing

#if canImport(Sweetbriar)
    @testable import Sweetbriar
#endif

@Suite("Microsoft 365 sign-in")
struct GraphAccountTests {
    /// RFC 7636 appendix B: this verifier's S256 challenge.
    private static let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    private static let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    private static let state = "state-1"
    private static let tenant = "3f2b1a0c-1111-2222-3333-444455556666"
    private static let client = "9a8b7c6d-5555-6666-7777-888899990000"

    private func callback(_ query: String) -> URL { URL(string: "ch.lkmc.sweetbriar://auth?\(query)")! }

    @Test func uuidsAreCanonicalAndLowercased() {
        #expect(GraphAuth.canonicalUUID("  3F2B1A0C-1111-2222-3333-444455556666 ") == Self.tenant)
        #expect(GraphAuth.canonicalUUID("{3f2b1a0c-1111-2222-3333-444455556666}") == nil)
        #expect(GraphAuth.canonicalUUID("3f2b1a0c111122223333444455556666") == nil)
        #expect(GraphAuth.canonicalUUID("not-a-uuid") == nil)
        #expect(GraphAuth.canonicalUUID("") == nil)
    }

    @Test func reauthorizationNamesTheExistingMailboxFlow() {
        #expect(GraphAccountSheet.title(signingInAgain: false) == "Add Microsoft 365 Account")
        #expect(GraphAccountSheet.title(signingInAgain: true) == "Sign In to Microsoft 365")
    }

    @Test func theAuthorizeURLAsksForDelegatedMailAccess() throws {
        let url = try #require(GraphAuth.authorizeURL(
            tenant: Self.tenant, client: Self.client, state: Self.state, challenge: GraphAuth.challenge(for: Self.verifier)
        ))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "login.microsoftonline.com")
        #expect(components.path == "/\(Self.tenant)/oauth2/v2.0/authorize")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["client_id"] == Self.client)
        #expect(query["response_type"] == "code")
        #expect(query["redirect_uri"] == "ch.lkmc.sweetbriar://auth")
        #expect(query["scope"] == "offline_access https://graph.microsoft.com/User.Read https://graph.microsoft.com/Mail.ReadWrite https://graph.microsoft.com/Mail.Send")
        #expect(query["state"] == Self.state)
        #expect(query["code_challenge"] == Self.challenge)
        #expect(query["code_challenge_method"] == "S256")
        #expect(query["client_secret"] == nil)
        #expect(query["login_hint"] == nil)
        #expect(query["prompt"] == "select_account")
    }

    /// Without IDs of the user's own, Sweetbriar's registration takes a
    /// work or school account of any organization, not a personal one.
    @Test func theAuthorizeURLNeedsNoIDsOfTheUser() throws {
        #expect(GraphAuth.canonicalUUID(GraphAuth.client) == GraphAuth.client)
        let url = try #require(GraphAuth.authorizeURL(
            tenant: nil, client: GraphAuth.client, state: Self.state, challenge: Self.challenge))
        #expect(url.host() == "login.microsoftonline.com")
        #expect(url.path() == "/organizations/oauth2/v2.0/authorize")
        #expect(url.query()?.contains("client_id=\(GraphAuth.client)&") == true)
    }

    @Test func ownRegistrationHelpNamesEveryRequiredGrant() {
        let help = GraphAuth.ownRegistrationHelp
        for permission in ["User.Read", "Mail.ReadWrite", "Mail.Send", "offline_access"] {
            #expect(help.contains(permission))
        }
        #expect(help.localizedCaseInsensitiveContains("no client secret"))
        #expect(GraphAuth.redirectURI == "ch.lkmc.sweetbriar://auth")
    }

    /// An imported account's address reaches Microsoft whole: a plus
    /// sign left as it is would arrive as a space.
    @Test func theAuthorizeURLNamesAnImportedAddress() throws {
        let url = try #require(GraphAuth.authorizeURL(
            tenant: Self.tenant, client: Self.client, state: Self.state,
            challenge: GraphAuth.challenge(for: Self.verifier), loginHint: "alex+mail&x=1@example.org"
        ))
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query.split(separator: "&").contains("login_hint=alex%2Bmail%26x%3D1@example.org"))
        #expect(!query.contains("+"))
        #expect(!query.contains("prompt="))
    }

    @Test func theChallengeIsTheS256HashOfTheVerifier() {
        #expect(GraphAuth.challenge(for: Self.verifier) == Self.challenge)
        #expect(GraphAuth.challenge(for: Self.verifier + "x") != Self.challenge)
        #expect(!GraphAuth.challenge(for: Self.verifier).contains(where: { "+/=".contains($0) }))
    }

    @Test func stateAndVerifierAreFreshAndUnpadded() throws {
        let first = try #require(GraphAuth.randomString())
        let second = try #require(GraphAuth.randomString())
        #expect(first != second)
        #expect(first.count == 43)
        #expect(!first.contains(where: { "+/=".contains($0) }))
    }

    @Test func onlyOurCallbackWithThisStateYieldsACode() throws {
        #expect(try GraphAuth.code(from: callback("code=abc&state=state-1"), expectedState: Self.state) == "abc")
        // Microsoft answers with a slash after the registered address.
        let answer = try #require(URL(string: "ch.lkmc.sweetbriar://auth/?code=abc&state=state-1"))
        #expect(try GraphAuth.code(from: answer, expectedState: Self.state) == "abc")
        let refused = [
            "ch.lkmc.sweetbriar://auth:1234?code=abc&state=state-1",
            "ch.lkmc.sweetbriar://auth?code=abc&state=state-1&error=",
            "https://auth?code=abc&state=state-1",
            "ch.lkmc.sweetbriar://evil?code=abc&state=state-1",
            "ch.lkmc.sweetbriar://auth/x?code=abc&state=state-1",
            "ch.lkmc.sweetbriar://auth//?code=abc&state=state-1",
            "ch.lkmc.sweetbriar://auth?code=abc",
            "ch.lkmc.sweetbriar://auth?state=state-1",
            "ch.lkmc.sweetbriar://auth?code=&state=state-1",
            "ch.lkmc.sweetbriar://auth?code=abc&state=other",
            "ch.lkmc.sweetbriar://auth?code=abc&state=state-1&state=state-1",
            "ch.lkmc.sweetbriar://auth?code=abc&code=abc&state=state-1",
            "ch.lkmc.sweetbriar://auth?code=abc&state=state-1#fragment",
            "ch.lkmc.sweetbriar://auth?code=abc&state=state-1&error=access_denied",
        ]
        for address in refused {
            let url = try #require(URL(string: address))
            #expect(throws: (any Error).self) { try GraphAuth.code(from: url, expectedState: Self.state) }
        }
    }

    /// macOS calls back on a queue of its own, not on the main thread.
    /// This doesn't compile unless the handler may be called there.
    @Test(.timeLimit(.minutes(1))) @MainActor
    func theAnswerMayArriveOnAnyThread() async throws {
        func answer(_ reply: URL?, _ error: (any Error)?) async -> Result<URL, any Error> {
            await withCheckedContinuation { continuation in
                let handler = GraphAuthSession.completion { result in
                    MainActor.assertIsolated()
                    continuation.resume(returning: result)
                }
                DispatchQueue.global().async { handler(reply, error) }
            }
        }
        let reply = callback("code=abc&state=state-1")
        #expect(try await answer(reply, nil).get() == reply)
        let cancelled = await answer(nil, ASWebAuthenticationSessionError(.canceledLogin))
        #expect(throws: GraphAuthError.cancelled) { try cancelled.get() }
        let failed = await answer(nil, ASWebAuthenticationSessionError(.presentationContextInvalid))
        #expect(throws: GraphAuthError.unavailable) { try failed.get() }
    }

    /// macOS would run its session in Safari for a default browser that
    /// doesn't declare support, as a browser chooser doesn't.
    @Test func onlyABrowserWithoutSessionSupportGetsALink() {
        let app = URL(filePath: "/Applications/Sweetbriar.app")
        func opensAsLink(_ browser: [String: Any]?, replyHandler: URL?) -> Bool {
            GraphAuth.opensAsLink(browser: browser, replyHandler: replyHandler, app: app)
        }
        let key = "ASWebAuthenticationSessionWebBrowserSupportCapabilities"
        #expect(opensAsLink([:], replyHandler: app))
        #expect(opensAsLink([key: ["IsSupported": false]], replyHandler: app))
        #expect(!opensAsLink([key: ["IsSupported": true]], replyHandler: app))
        #expect(!opensAsLink(nil, replyHandler: app))
        // The reply to a link would reach another copy of the app, or none.
        #expect(!opensAsLink([:], replyHandler: URL(filePath: "/Applications/Other/Sweetbriar.app")))
        #expect(!opensAsLink([:], replyHandler: nil))
    }

    /// Any website can open a callback with Sweetbriar. Only the one with
    /// this attempt's state answers it, and the others don't end it.
    @Test(.timeLimit(.minutes(1))) @MainActor
    func aLinkIsAnsweredThroughTheAppByItsOwnState() async throws {
        let page = try #require(URL(string: "https://login.example.test/authorize"))
        let own = callback("code=abc&state=state-1")
        let strangers = [callback("code=evil&state=other"), callback("code=evil"), callback("")]
        var opened: [URL] = []
        let session = GraphAuthSession(anchor: NSWindow(), page: page, state: Self.state, opensAsLink: true) {
            opened.append($0)
            AppDelegate().application(NSApplication.shared, open: strangers + [own])
            return true
        }
        #expect(try await session.start() == own)
        #expect(opened == [page])
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func aLinkCanOpenAgainFailOrBeCancelled() async throws {
        let page = try #require(URL(string: "https://login.example.test/authorize"))
        let own = callback("code=abc&state=state-1")
        var opened: [URL] = []
        var session: GraphAuthSession?
        func attempt(_ openLink: @escaping @MainActor (URL) -> Bool) async throws -> URL {
            let attempt = GraphAuthSession(
                anchor: NSWindow(), page: page, state: Self.state, opensAsLink: true, openLink: openLink)
            session = attempt
            defer { session = nil }
            return try await attempt.start()
        }
        // The first page is closed; the second one answers.
        #expect(try await attempt { link in
            opened.append(link)
            if opened.count == 1 { session?.openPage() } else { GraphAuthSession.receive(own) }
            return true
        } == own)
        #expect(opened == [page, page])
        await #expect(throws: GraphAuthError.unavailable) { try await attempt { _ in false } }
        await #expect(throws: CancellationError.self) {
            try await attempt { _ in
                session?.cancel()
                // Too late: nothing waits for it any more.
                GraphAuthSession.receive(own)
                return true
            }
        }
    }

    @Test func anErrorCallbackIsRefusedAndNeverEchoed() {
        let denied = ["error=access_denied&error_description=nope&state=state-1", "error=interaction_required&state=state-1"]
        for query in denied {
            #expect(throws: GraphAuthError.denied) { try GraphAuth.code(from: callback(query), expectedState: Self.state) }
        }
        #expect(throws: GraphAuthError.stateMismatch) {
            try GraphAuth.code(from: callback("error=access_denied&state=other"), expectedState: Self.state)
        }
        #expect(GraphAuthError.denied.localizedDescription.contains("administrator"))
        #expect(!GraphAuthError.denied.localizedDescription.contains("nope"))
    }

    @Test func anErrorCallbackSaysWhoCanResolveIt() {
        let expected: [(String, GraphAuthError)] = [
            ("error=access_denied&error_description=AADSTS90094%3A+nope", .administrator),
            ("error=consent_required&error_description=AADSTS90095%3A+nope", .administrator),
            ("error=access_denied&error_description=AADSTS65004%3A+nope", .denied),
            ("error=access_denied&error_description=nope+AADSTS90094", .denied),
            ("error=unauthorized_client&error_description=AADSTS700016%3A+nope", .refused),
            ("error=temporarily_unavailable", .busy),
        ]
        for (query, error) in expected {
            #expect(throws: error) {
                try GraphAuth.code(from: callback(query + "&state=state-1"), expectedState: Self.state)
            }
            #expect(!error.localizedDescription.contains("nope"))
        }
    }

    @Test func aConnectRefusalExplainsWhyNothingConnected() {
        #expect(
            GraphSetupError.archiveReadOnly.localizedDescription
                == "The archive is read-only or closed, so nothing was connected. Reopen it for writing, then try again.")
        #expect(
            GraphSetupError.archiveChanged.localizedDescription
                == "The archive changed while Microsoft sign-in was in progress, so nothing was connected. Close this sheet and try again.")
        #expect(
            GraphAccountSheet.connectFailureMessage(GraphSetupError.archiveChanged)
                .contains("Close this sheet and try again."))
        #expect(
            GraphAccountSheet.connectFailureMessage(CancellationError())
                == "Sign-in stopped before the mailbox connected. Close this sheet and try again.")
        let keychain = NSError(
            domain: "test", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The login keychain is locked."])
        #expect(GraphAccountSheet.connectFailureMessage(keychain) == "The login keychain is locked.")
    }
}
