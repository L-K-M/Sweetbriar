import Foundation
import Observation

/// Sending metadata and safe local route/signature decisions. The native shell
/// supplies synchronous input admission and renders each transition atomically;
/// no sending, appearance derivation or native text editing lives here.
@MainActor @Observable
public final class ComposeIdentityModel {
    public enum ReadState {
        case unloaded, loading, loaded
        case failed(any Error)
        case stopped
    }
    public enum Change: Sendable, Equatable { case applied, unchanged, needsSignatureChoice, refused }
    public enum SignatureChoice: Sendable { case keepText, append }
    public struct Decision: Sendable {
        public let id: UUID
        public let identity: ComposeIdentity
    }
    public struct Transition: Sendable {
        public let previousIdentityId: String?
        public let identityId: String?
        public let previousBody: String
        public let body: String
        public let format: ComposeFormat
    }

    public private(set) var catalog: ComposeCatalog?
    public private(set) var readState = ReadState.unloaded
    public private(set) var pendingDecision: Decision?
    public private(set) var problem: String?
    /// Synchronous: the shell must not leave an event-loop gap between route,
    /// native body, strip and title publication. Called only after canApply.
    public var onTransition: (@MainActor (Transition) -> Void)?

    private let draft: DraftModel
    private let source: any ComposeCatalogSource
    private let preferredAccountId: String?
    private let appliesNewMessageDefault: Bool
    private let canApply: @MainActor (Transition) -> Bool
    private var stopped = false
    private var explicitChoice = false
    private var defaultDecided = false
    private var catalogEpoch: UInt64 = 0
    private var readTicket: UInt64 = 0
    @ObservationIgnored private var loading: (id: UInt64, task: Task<Void, Never>)?
    private var decisionSnapshot:
        (
            version: UInt64, catalog: UInt64, body: String, format: ComposeFormat, identityId: String?
        )?
    /// The signature this editor or the core put in: the body is
    /// `prefix`, the signature two line breaks below it, and `suffix`.
    private var ownedSignature: (prefix: String, suffix: String, body: String, version: UInt64)?
    /// Whether the core just wrote this draft's quote (spec/05 "Reply and
    /// forward drafts"), and the draft as it was when the window opened.
    private let quotesOriginal: Bool
    private var opened: (body: String, version: UInt64)?
    /// The quote as the core wrote it, with the line breaks above it.
    private var quote: String?

    public init(
        draft: DraftModel, source: any ComposeCatalogSource, preferredAccountId: String? = nil,
        quotesOriginal: Bool = false,
        appliesNewMessageDefault: Bool = false,
        canApply: @escaping @MainActor (Transition) -> Bool = { _ in true }
    ) {
        self.draft = draft
        self.source = source
        self.preferredAccountId = preferredAccountId
        self.appliesNewMessageDefault = appliesNewMessageDefault
        self.quotesOriginal = quotesOriginal
        self.canApply = canApply
    }

    deinit { loading?.task.cancel() }

    public var choices: [ComposeIdentity] { catalog?.identities.filter(Self.isSelectable) ?? [] }
    public var selectedIdentity: ComposeIdentity? {
        guard let id = draft.content?.identityId else { return nil }
        return catalog?.identities.first { Self.same($0.identityId, id) }
    }
    public var isReady: Bool {
        if case .loaded = readState { return !stopped }
        return false
    }

    /// A query waiter is owned even if its caller is cancelled. Replacement and
    /// retirement cancel and await the entire old chain before opening another.
    public func reload() async {
        guard !stopped else { return }
        // Before the user can type: the catalog may take a while.
        if quotesOriginal, opened == nil, let body = draft.content?.bodySource {
            opened = (body, draft.editVersion)
        }
        let previous = loading
        previous?.task.cancel()
        readTicket &+= 1
        let ticket = readTicket
        readState = .loading
        let source = source
        let preferred = preferredAccountId
        let task = Task { [weak self] in
            await previous?.task.value
            guard !Task.isCancelled else { return }
            do {
                let answer = try await source.composeCatalog(preferredAccountId: preferred)
                guard let self, !self.stopped, self.readTicket == ticket, !Task.isCancelled else { return }
                guard Set(answer.identities.map { Data($0.identityId.utf8) }).count == answer.identities.count
                else {
                    throw CoreFailure.unavailable(
                        reason: "The sending identity catalog contains duplicate identifiers.")
                }
                self.catalog = answer
                self.catalogEpoch &+= 1
                self.readState = .loaded
                self.recognizeQuoteIfNeeded()
                self.applyDefaultIfNeeded()
            } catch {
                guard let self, !self.stopped, self.readTicket == ticket, !Task.isCancelled else { return }
                // The last complete catalog stays explicitly stale, never a
                // successful empty list that silently hides the saved route.
                self.readState = .failed(error)
            }
        }
        loading = (ticket, task)
        await task.value
        if loading?.id == ticket { loading = nil }
    }

    @discardableResult
    public func choose(identityId: String?) -> Change {
        guard editable else { return refuse("This draft cannot change its sending identity.") }
        explicitChoice = true
        pendingDecision = nil
        decisionSnapshot = nil
        if Self.same(draft.content?.identityId, identityId) {
            problem = nil
            return .unchanged
        }
        let identity: ComposeIdentity?
        if let identityId {
            guard isReady, let found = choices.first(where: { Self.same($0.identityId, identityId) }) else {
                return refuse("Choose an available sending identity, or keep this draft without one.")
            }
            identity = found
        } else {
            identity = nil
        }
        return propose(identity)
    }

    @discardableResult
    public func resolve(decisionId: UUID, choice: SignatureChoice) -> Change {
        guard let decision = pendingDecision, decision.id == decisionId, let snapshot = decisionSnapshot
        else {
            return refuse("Choose the sending identity again; this signature decision is no longer current.")
        }
        pendingDecision = nil
        decisionSnapshot = nil
        // A clean load/receipt can replace content without being a user edit.
        // Consent belongs to the body, format and route the editor displayed.
        guard editable, snapshot.version == draft.editVersion, snapshot.catalog == catalogEpoch,
            let content = draft.content, content.bodySource.utf8.elementsEqual(snapshot.body.utf8),
            content.format == snapshot.format, Self.same(content.identityId, snapshot.identityId),
            isReady, choices.contains(where: { Self.same($0.identityId, decision.identity.identityId) })
        else {
            return refuse(
                "The draft or its sending identities changed. Choose From again without replacing your text.")
        }
        switch choice {
        case .keepText:
            return apply(identity: decision.identity, body: content.bodySource)
        case .append:
            // Above the quote, unless the user changed it.
            let suffix = quote.flatMap { Self.text(content.bodySource, endsWith: $0) ? $0 : nil } ?? ""
            let prefix = String(decoding: content.bodySource.utf8.dropLast(suffix.utf8.count), as: UTF8.self)
            return apply(identity: decision.identity, signingBetween: prefix, and: suffix)
        }
    }

    public func cancelDecision() {
        pendingDecision = nil
        decisionSnapshot = nil
    }

    /// Native undo restores only the route; the native text undo restores body.
    /// Keep every later recipient/attachment edit and relinquish signature ownership.
    @discardableResult
    public func restoreRoute(identityId: String?) -> Bool {
        guard let previous = draft.content else { return false }
        let transition = Transition(
            previousIdentityId: previous.identityId, identityId: identityId,
            previousBody: previous.bodySource, body: previous.bodySource, format: previous.format)
        guard admitsChange(transition), var content = draft.content else { return false }
        explicitChoice = true
        cancelDecision()
        ownedSignature = nil
        content.identityId = identityId
        draft.update(content)
        return true
    }

    public func stopAndWait() async {
        stopped = true
        readTicket &+= 1
        cancelDecision()
        let previous = loading
        loading = nil
        previous?.task.cancel()
        await previous?.task.value
        readState = .stopped
    }

    private var editable: Bool {
        !stopped && !draft.isStopped && !draft.isDiscarded && draft.draft?.state == .editing
            && draft.content != nil
    }

    /// Find the signature the core put above a new reply's quote, or that
    /// it put none, so that a From change replaces exactly that. Text the
    /// core didn't write this way is left to the user's choice.
    private func recognizeQuoteIfNeeded() {
        guard quote == nil, let opened, let content = draft.content else { return }
        let signature = catalog?.identities.first { Self.same($0.identityId, content.identityId) }?
            .signatureSource
        let written = Self.signed(signature, between: "", and: "")
        let rest = opened.body.utf8.dropFirst(written.utf8.count)
        guard opened.body.utf8.starts(with: written.utf8), rest.starts(with: "\n\n".utf8) else { return }
        let quote = String(decoding: rest, as: UTF8.self)
        self.quote = quote
        ownedSignature = ("", quote, opened.body, opened.version)
    }

    /// Whether the draft holds nothing its author put there: no recipient,
    /// subject or file, and no text besides the signature added here.
    public var isBlank: Bool {
        guard let content = draft.content else { return false }
        let isOwnSignature = ownedSignature.map {
            $0.prefix.isEmpty && $0.suffix.isEmpty
                && $0.body.utf8.elementsEqual(content.bodySource.utf8)
        }
        return content.to.isEmpty && content.cc.isEmpty && content.bcc.isEmpty
            && content.attachments.isEmpty
            && content.subject.allSatisfy(\.isWhitespace)
            && (content.bodySource.isEmpty || isOwnSignature == true)
    }

    private func applyDefaultIfNeeded() {
        guard !defaultDecided, !explicitChoice, editable else { return }
        defaultDecided = true
        // A saved nil route on a stored draft is intentional, including a
        // receipt arriving while the catalog was loading. A new-message
        // window (including a mailto link's first revision) still takes the
        // catalog's default once; browsing never reroutes a resumed draft.
        guard draft.baseRevisionId == nil || appliesNewMessageDefault,
            draft.content?.identityId == nil,
            let id = catalog?.defaultIdentityId,
            let identity = choices.first(where: { Self.same($0.identityId, id) })
        else { return }
        // A late default never appends to text typed while metadata was loading.
        guard let content = draft.content else { return }
        if content.bodySource.isEmpty {
            _ = propose(identity)
        } else {
            _ = apply(identity: identity, body: content.bodySource)
        }
    }

    private func propose(_ identity: ComposeIdentity?) -> Change {
        guard let content = draft.content else { return .refused }
        if let owned = ownedSignature, owned.version == draft.editVersion,
            owned.body.utf8.elementsEqual(content.bodySource.utf8)
        {
            return apply(identity: identity, signingBetween: owned.prefix, and: owned.suffix)
        }
        ownedSignature = nil
        if content.bodySource.isEmpty {
            return apply(identity: identity, signingBetween: "", and: "")
        }
        guard let identity, let signature = identity.signatureSource, !signature.isEmpty else {
            return apply(identity: identity, body: content.bodySource)
        }
        let decision = Decision(id: UUID(), identity: identity)
        pendingDecision = decision
        decisionSnapshot = (
            draft.editVersion, catalogEpoch, content.bodySource, content.format, content.identityId
        )
        problem = nil
        return .needsSignatureChoice
    }

    private func admitsChange(_ transition: Transition) -> Bool {
        guard editable else { return false }
        let version = draft.editVersion
        // A native admission callback can commit input reentrantly. Never
        // overwrite that newer source with the already-computed proposal.
        return canApply(transition) && editable && draft.editVersion == version
    }

    /// Change the route and put its signature between `prefix` and
    /// `suffix`, owned from then on. A quote stays owned without one, so
    /// the next route's signature finds its place.
    private func apply(
        identity: ComposeIdentity?, signingBetween prefix: String, and suffix: String
    ) -> Change {
        let isSigned = identity?.signatureSource?.isEmpty == false
        return apply(
            identity: identity,
            body: Self.signed(identity?.signatureSource, between: prefix, and: suffix),
            owned: isSigned || !suffix.isEmpty ? (prefix, suffix) : nil)
    }

    private func apply(
        identity: ComposeIdentity?, body: String, owned: (prefix: String, suffix: String)? = nil
    ) -> Change {
        guard let previous = draft.content else { return .refused }
        let transition = Transition(
            previousIdentityId: previous.identityId, identityId: identity?.identityId,
            previousBody: previous.bodySource, body: body, format: previous.format)
        guard admitsChange(transition), var content = draft.content else {
            return refuse("Finish the current native input before changing From.")
        }
        content.identityId = identity?.identityId
        content.bodySource = body
        draft.update(content)
        ownedSignature = owned.map { ($0.prefix, $0.suffix, body, draft.editVersion) }
        problem = nil
        onTransition?(transition)
        return .applied
    }

    private func refuse(_ message: String) -> Change {
        problem = message
        return .refused
    }
    /// IMAP, Proton and Microsoft 365 identities that can send (spec/05, M4.4b); a
    /// local account never does. Settings → Sending's signature editor
    /// lists the same identities.
    public static func isSelectable(_ identity: ComposeIdentity) -> Bool {
        (identity.accountKind == .imap || identity.accountKind == .proton || identity.accountKind == .graph)
            && identity.sendable != .unavailable
    }
    private static func signed(
        _ signature: String?, between prefix: String, and suffix: String
    ) -> String {
        guard let signature, !signature.isEmpty else { return prefix + suffix }
        return prefix + "\n\n" + signature + suffix
    }
    private static func text(_ text: String, endsWith suffix: String) -> Bool {
        text.utf8.count >= suffix.utf8.count
            && text.utf8.suffix(suffix.utf8.count).elementsEqual(suffix.utf8)
    }
    private static func same(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none): return true
        case (.some(let a), .some(let b)): return a.utf8.elementsEqual(b.utf8)
        default: return false
        }
    }
}
