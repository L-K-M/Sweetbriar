import AppKit
import AuthenticationServices
import CryptoKit
import Security
import SwiftUI
import SweetbriarBridge

enum GraphAuthError: LocalizedError, Equatable {
    case malformedCallback, stateMismatch, administrator, denied, refused, busy, cancelled, unavailable
    var errorDescription: String? {
        switch self {
        case .malformedCallback: "Microsoft returned an invalid sign-in code. Try signing in again."
        case .stateMismatch: "Microsoft's reply didn't match this sign-in attempt. Start sign-in again."
        case .administrator: "Only an administrator can allow this app. Ask yours to approve it, then sign in again."
        case .denied: "Access wasn't granted. If you asked an administrator for approval, sign in again once you have it."
        case .refused: "Microsoft refused the sign-in. Ask your administrator to allow Sweetbriar, or check the IDs if you entered your own."
        case .busy: "Microsoft's sign-in isn't available right now. Try again in a few minutes."
        case .cancelled: "Sign-in was cancelled. Nothing was connected."
        case .unavailable: "The sign-in page couldn't open. Try again."
        }
    }
}

/// Why a sign-in that already reached Microsoft could not connect its
/// mailbox. These are not user cancellations and must say what to do.
enum GraphSetupError: LocalizedError, Equatable {
    case archiveReadOnly, archiveChanged

    var errorDescription: String? {
        switch self {
        case .archiveReadOnly:
            "The archive is read-only or closed, so nothing was connected. Reopen it for writing, then try again."
        case .archiveChanged:
            "The archive changed while Microsoft sign-in was in progress, so nothing was connected. Close this sheet and try again."
        }
    }
}

/// The flow's rules, free of windows and sessions so tests can check them.
enum GraphAuth {
    /// Sweetbriar's registration with Microsoft for work and school
    /// accounts of any organization. It names the app and is no secret.
    static let client = "b27154b6-7506-48c5-896c-29df2a123f97"
    static let redirectScheme = "ch.lkmc.sweetbriar"
    static let redirectURI = "ch.lkmc.sweetbriar://auth"
    static let scopes = [
        "offline_access", "https://graph.microsoft.com/User.Read",
        "https://graph.microsoft.com/Mail.ReadWrite", "https://graph.microsoft.com/Mail.Send",
    ]
    /// What an administrator needs to know when the account uses the
    /// organization's own Entra registration instead of Sweetbriar's.
    static let ownRegistrationHelp =
        "The registration must allow the delegated permissions User.Read, "
        + "Mail.ReadWrite, Mail.Send and offline_access. It needs no client secret."

    static func canonicalUUID(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: trimmed), uuid.uuidString.lowercased() == trimmed.lowercased() else { return nil }
        return uuid.uuidString.lowercased()
    }

    /// 32 system-random bytes as base64url without padding: long enough
    /// for a state, and a valid PKCE verifier.
    static func randomString() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// The S256 challenge for `verifier` (RFC 7636).
    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// Without a `tenant` the page takes a work or school account of any
    /// organization. `loginHint` is the address it offers first; without
    /// one it asks, rather than taking the account last used in the browser.
    static func authorizeURL(
        tenant: String?, client: String, state: String, challenge: String, loginHint: String? = nil
    ) -> URL? {
        var components = URLComponents(string: "https://login.microsoftonline.com/\(tenant ?? "organizations")/oauth2/v2.0/authorize")
        components?.queryItems = [
            "client_id": client, "response_type": "code", "response_mode": "query", "redirect_uri": redirectURI,
            "scope": scopes.joined(separator: " "), "state": state, "code_challenge": challenge,
            "code_challenge_method": "S256",
        ].map { URLQueryItem(name: $0.key, value: $0.value) }
        components?.queryItems?.append(
            loginHint.map { URLQueryItem(name: "login_hint", value: $0) }
                ?? URLQueryItem(name: "prompt", value: "select_account"))
        // `URLComponents` leaves a plus sign as it is, and a server reads
        // that as a space.
        let query = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components?.percentEncodedQuery = query
        return components?.url
    }

    /// Whether the page must open as an ordinary link to reach the default
    /// browser, whose Info.plist is `browser`. macOS runs its
    /// authentication session in Safari when that browser doesn't declare
    /// support, and a browser chooser doesn't. The reply to a link is a URL
    /// that macOS opens with `replyHandler`. Unless that is `app`, this copy
    /// of Sweetbriar, only the session can bring the reply back.
    static func opensAsLink(browser: [String: Any]?, replyHandler: URL?, app: URL) -> Bool {
        guard let browser, replyHandler?.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path
        else { return false }
        let support = browser["ASWebAuthenticationSessionWebBrowserSupportCapabilities"] as? [String: Any]
        return support?["IsSupported"] as? Bool != true
    }

    /// The state a callback carries, to find its sign-in. `code` then
    /// checks the whole callback.
    static func state(of callback: URL) -> String? {
        URLComponents(url: callback, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "state" }?.value
    }

    /// The authorization code from a callback, or a refusal. The
    /// callback must be ours (Microsoft puts a slash after the registered
    /// address), repeat no parameter, carry the state this
    /// attempt sent, and carry exactly one of `code` and `error`.
    static func code(from url: URL, expectedState: String) throws -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == redirectScheme, components.host?.lowercased() == "auth",
              components.port == nil, components.user == nil, components.password == nil, components.fragment == nil,
              ["", "/"].contains(components.path), let items = components.queryItems,
              Set(items.map(\.name)).count == items.count
        else { throw GraphAuthError.malformedCallback }
        func single(_ name: String) -> String? {
            let value = items.first { $0.name == name }?.value
            return value?.isEmpty == false ? value : nil
        }
        guard let state = single("state") else { throw GraphAuthError.malformedCallback }
        guard matches(state, expectedState) else { throw GraphAuthError.stateMismatch }
        let code = single("code")
        if items.contains(where: { $0.name == "error" }) {
            throw code == nil
                ? refusal(single("error") ?? "", description: single("error_description") ?? "")
                : GraphAuthError.malformedCallback
        }
        guard let code, code.utf8.count <= 65536 else { throw GraphAuthError.malformedCallback }
        return code
    }

    /// The sign-in codes that only an administrator can resolve, as
    /// `sb-graph` reads them from the token endpoint.
    private static let administratorCodes: Set<Int> = [50105, 90093, 90094, 90095, 900_941]

    /// What an error callback means. Its description starts with a code,
    /// `AADSTS` and digits; the rest is server text and is never shown.
    private static func refusal(_ error: String, description: String) -> GraphAuthError {
        let prefix = "AADSTS"
        if description.hasPrefix(prefix),
            let code = Int(description.dropFirst(prefix.count).prefix { $0.isASCII && $0.isNumber }),
            administratorCodes.contains(code)
        {
            return .administrator
        }
        switch error {
        case "access_denied", "consent_required", "interaction_required": return .denied
        case "server_error", "temporarily_unavailable": return .busy
        default: return .refused
        }
    }

    /// Compares without stopping at the first difference.
    static func matches(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// Own a single pending reply. Cancellation by the parent window can
/// race a browser callback, including one already queued on the main actor.
@MainActor
final class GraphAuthSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// The sign-ins whose page opened as a link, by the state each sent.
    private static var awaitingReply: [String: GraphAuthSession] = [:]

    /// Whether the page opens as a link (`GraphAuth.opensAsLink`). The
    /// browser then doesn't tell when the user closes it.
    let opensAsLink: Bool
    private var session: ASWebAuthenticationSession?
    private var pending: CheckedContinuation<URL, Error>?
    private let anchor: NSWindow
    private let page: URL
    private let state: String
    private let openLink: @MainActor (URL) -> Bool

    /// `state` is the one `page` sends.
    init(
        anchor: NSWindow, page: URL, state: String, opensAsLink: Bool? = nil,
        openLink: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) {
        self.anchor = anchor
        self.page = page
        self.state = state
        self.opensAsLink = opensAsLink ?? Self.defaultBrowserNeedsLink(for: page)
        self.openLink = openLink
    }

    private static func defaultBrowserNeedsLink(for page: URL) -> Bool {
        let workspace = NSWorkspace.shared
        return GraphAuth.opensAsLink(
            browser: workspace.urlForApplication(toOpen: page).flatMap { Bundle(url: $0)?.infoDictionary },
            replyHandler: URL(string: GraphAuth.redirectURI).flatMap { workspace.urlForApplication(toOpen: $0) },
            app: Bundle.main.bundleURL)
    }

    /// Hands a callback opened with Sweetbriar to the sign-in that sent its
    /// state. Any website or app can open one, so others are ignored and
    /// end no sign-in.
    static func receive(_ callback: URL) {
        guard let state = GraphAuth.state(of: callback) else { return }
        awaitingReply[state]?.finish(.success(callback))
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            if opensAsLink {
                Self.awaitingReply[state] = self
                openPage()
                return
            }
            let session = ASWebAuthenticationSession(
                url: page, callback: .customScheme(GraphAuth.redirectScheme),
                completionHandler: Self.completion { [weak self] in self?.finish($0) }
            )
            session.presentationContextProvider = self
            self.session = session
            if !session.start() { finish(.failure(GraphAuthError.unavailable)) }
        }
    }

    /// Opens the page as a link, again if the user closed it: the same
    /// address, so a reply from either page counts.
    func openPage() {
        if !openLink(page) { finish(.failure(GraphAuthError.unavailable)) }
    }

    /// What to hand the system session. It answers on a queue of its own,
    /// so the handler must be `@Sendable`: one that belonged to the main
    /// actor would stop the app there.
    nonisolated static func completion(
        _ finish: @escaping @MainActor @Sendable (Result<URL, any Error>) -> Void
    ) -> @Sendable (URL?, (any Error)?) -> Void {
        { reply, error in
            let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
            Task { @MainActor in
                if let reply, error == nil {
                    finish(.success(reply))
                } else {
                    finish(.failure(cancelled ? GraphAuthError.cancelled : GraphAuthError.unavailable))
                }
            }
        }
    }

    func cancel() {
        session?.cancel()
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<URL, Error>) {
        session = nil
        Self.awaitingReply[state] = nil
        pending?.resume(with: result)
        pending = nil
    }
}

/// The app registration to sign in with: Sweetbriar's, or one of the
/// user's organization, whose IDs stay as typed until sign-in.
struct GraphRegistration: Equatable {
    var isOwn = false
    var tenant = ""
    var client = ""
}

struct GraphAccountSheet: View {
    let writes: ArchiveWriteTasks
    let revision: UInt64
    let connected: @MainActor (_ accountId: String, _ tenant: String?, _ client: String) async -> Void
    let dismiss: @MainActor () -> Void
    /// The address of an account that is imported or signs in again.
    var address: String?
    /// Whether this sheet is reauthorizing an existing mailbox.
    var signingInAgain = false
    /// Leaves the form with the registration as it stands.
    var back: ((GraphRegistration) -> Void)?
    @State private var registration: GraphRegistration
    @State private var model: GraphAccountSetupModel
    @State private var message: String?
    @State private var session: GraphAuthSession?
    @State private var connecting = false

    init(
        source: any GraphAccountSetupSource,
        writes: ArchiveWriteTasks,
        revision: UInt64,
        connected: @escaping @MainActor (_ accountId: String, _ tenant: String?, _ client: String) async -> Void,
        dismiss: @escaping @MainActor () -> Void,
        address: String? = nil,
        signingInAgain: Bool = false,
        back: ((GraphRegistration) -> Void)? = nil,
        registration: GraphRegistration = GraphRegistration(),
        prepare: @escaping @MainActor () throws -> Void = {}
    ) {
        self.writes = writes
        self.revision = revision
        self.connected = connected
        self.dismiss = dismiss
        self.address = address
        self.signingInAgain = signingInAgain
        self.back = back
        _registration = State(initialValue: registration)
        _model = State(initialValue: GraphAccountSetupModel(source: source, prepare: prepare))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(Self.title(signingInAgain: signingInAgain)).font(.headline)
            if let address {
                Text(verbatim: address).fontWeight(.medium).textSelection(.enabled)
            }
            Text("Use a work or school account. Sweetbriar reads your profile, downloads mail for offline use and sends mail from your Microsoft 365 address. Moves, read status and stars also change in Microsoft 365. Your sign-in token is saved in this Mac’s login keychain.")
                .fixedSize(horizontal: false, vertical: true)
            Text("An administrator of your organization may have to approve Sweetbriar first.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Group {
                Toggle("Use my organization’s own app registration", isOn: $registration.isOwn)
                    .onChange(of: registration.isOwn) { message = nil }
                if registration.isOwn {
                    Form {
                        TextField("Directory (tenant) ID", text: $registration.tenant)
                        TextField("Application (client) ID", text: $registration.client)
                    }
                    Text("Ask your administrator for these IDs from the app registration in Microsoft Entra.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text("Redirect URI")
                        Text(verbatim: GraphAuth.redirectURI)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .accessibilityLabel("Required redirect URI: \(GraphAuth.redirectURI)")
                        Spacer()
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(GraphAuth.redirectURI, forType: .string)
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Copy redirect URI")
                    }
                    Text(GraphAuth.ownRegistrationHelp)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(session != nil || connecting)
            if let message {
                Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if waitsForLink {
                Text("Continue in your browser. If it asks whether to open Sweetbriar, allow it.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let back, session == nil, !connecting {
                    Button("Back") { back(registration) }
                }
                if session != nil || connecting {
                    ProgressView().controlSize(.small)
                    Text(connecting ? "Connecting mailbox…" : "Waiting for Microsoft…")
                }
                Spacer()
                Button("Cancel") {
                    session?.cancel()
                    session = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(connecting)
                if waitsForLink {
                    Button("Open Page Again") { session?.openPage() }
                } else {
                    Button("Sign In", action: signIn)
                        .keyboardShortcut(.defaultAction)
                        .disabled(session != nil || connecting)
                }
            }
        }
        .padding(20).frame(width: 510)
        .onDisappear {
            session?.cancel()
            session = nil
        }
    }

    /// The page is open in a browser that won't tell when it closes.
    private var waitsForLink: Bool { session?.opensAsLink == true && !connecting }

    /// Keep a setup refusal actionable, and give an unexpected cancellation
    /// a human recovery path rather than a raw Cocoa error string.
    nonisolated static func connectFailureMessage(_ error: any Error) -> String {
        if error is CancellationError {
            return "Sign-in stopped before the mailbox connected. Close this sheet and try again."
        }
        return error.localizedDescription
    }

    private func signIn() {
        var tenantID: String?
        var clientID = GraphAuth.client
        if registration.isOwn {
            guard let tenant = GraphAuth.canonicalUUID(registration.tenant) else {
                message = "Enter the directory ID as a UUID."
                return
            }
            guard let client = GraphAuth.canonicalUUID(registration.client) else {
                message = "Enter the application ID as a UUID."
                return
            }
            (tenantID, clientID) = (tenant, client)
        }
        guard let verifier = GraphAuth.randomString(), let state = GraphAuth.randomString(),
              let url = GraphAuth.authorizeURL(
                tenant: tenantID, client: clientID, state: state, challenge: GraphAuth.challenge(for: verifier),
                loginHint: address
              ), let window = NSApp.keyWindow else {
            message = GraphAuthError.unavailable.localizedDescription
            return
        }
        message = nil
        let (tenant, client) = (tenantID, clientID)
        let browser = GraphAuthSession(anchor: window, page: url, state: state)
        session = browser
        Task {
            guard session === browser else { return }
            defer { session = nil }
            do {
                let reply = try await browser.start()
                guard session === browser else { return }
                let code = try GraphAuth.code(from: reply, expectedState: state)
                connecting = true
                if !writes.run(revision: revision, {
                    defer { connecting = false }
                    do {
                        let accountId = try await model.connect(
                            tenant: tenant, client: client,
                            code: Data(code.utf8), verifier: Data(verifier.utf8)
                        )
                        await connected(accountId, tenant, client)
                        dismiss()
                    } catch {
                        message = Self.connectFailureMessage(error)
                    }
                }) {
                    connecting = false
                    message = "The archive changed. Close this window and try again."
                }
            } catch is CancellationError {
                return
            } catch {
                message = error.localizedDescription
            }
        }
    }

    nonisolated static func title(signingInAgain: Bool) -> String {
        signingInAgain ? "Sign In to Microsoft 365" : "Add Microsoft 365 Account"
    }
}
