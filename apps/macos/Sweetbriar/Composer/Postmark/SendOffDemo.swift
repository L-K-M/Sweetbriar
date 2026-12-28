// Debug → Send-Off Demo (docs/design/postmark.md): a real compose
// window over three made-up accounts that live in memory, so the
// send-off can be tried without an archive, an account or the network.
// Like the Composer Probe it has no core: nothing is saved to disk and
// nothing is sent. Send holds for the usual undo window and then the
// window closes, exactly as a real send's window does.

import AppKit
import SweetbriarBridge

/// The demo's whole backend: drafts, the identity catalog, appearance,
/// the compose cue and a send queue that only counts down.
actor SendOffDemoSource: DraftStore, RecipientSource, ComposeCatalogSource, SendSource,
    SendSafetySettingsSource, AppearanceSource, ComposeCueSource, ReplyAccountSource
{
    /// `-sendOffDemoCue minimal` (or `standard`, `strong`, `wash`)
    /// opens the demo in that compose appearance.
    static let cueKey = "sendOffDemoCue"

    /// `-sendOffDemoUndoSeconds 20` (or 5, 10, 30) sets the undo delay.
    static let undoSecondsKey = "sendOffDemoUndoSeconds"

    private struct DemoAccount {
        let id: String
        let name: String
        let monogram: String
        let slot: UInt8
        let color: String
        let tokens: AppearanceTokens
        let identityId: String
        let displayName: String
        let email: String
    }

    // The tokens are the core's own for these three palette colors
    // (`SrgbColor::derive_tokens`), copied here because the demo has no
    // core to ask.
    private static let demoAccounts: [DemoAccount] = [
        DemoAccount(
            id: "demo-work", name: "Work", monogram: "W", slot: 0, color: "#0072b2",
            tokens: AppearanceTokens(
                light: AppearanceVariant(
                    markerSrgb: "#0072b2", stripSrgb: "#b7ddfd", foregroundSrgb: "#000000",
                    outlineSrgb: "#005b90", washTopSrgb: "#daeeff", washBottomSrgb: "#f6fbff",
                    markerInkSrgb: "#ffffff"),
                dark: AppearanceVariant(
                    markerSrgb: "#1a7ebe", stripSrgb: "#04314e", foregroundSrgb: "#ffffff",
                    outlineSrgb: "#98d1ff", washTopSrgb: "#142b3d", washBottomSrgb: "#151b21",
                    markerInkSrgb: "#000000")),
            identityId: "demo-work-identity", displayName: "Mara Lindqvist",
            email: "mara.lindqvist@northfieldsurvey.example"),
        DemoAccount(
            id: "demo-personal", name: "Personal", monogram: "P", slot: 2, color: "#009e73",
            tokens: AppearanceTokens(
                light: AppearanceVariant(
                    markerSrgb: "#008b65", stripSrgb: "#b3e5ce", foregroundSrgb: "#000000",
                    outlineSrgb: "#006549", washTopSrgb: "#d3f4e5", washBottomSrgb: "#f3fdf8",
                    markerInkSrgb: "#000000"),
                dark: AppearanceVariant(
                    markerSrgb: "#009e73", stripSrgb: "#003726", foregroundSrgb: "#ffffff",
                    outlineSrgb: "#67e1b2", washTopSrgb: "#0f3023", washBottomSrgb: "#141d19",
                    markerInkSrgb: "#000000")),
            identityId: "demo-personal-identity", displayName: "Mara Lindqvist",
            email: "mara@lindqvist.example"),
        DemoAccount(
            id: "demo-club", name: "Climbing Club", monogram: "C", slot: 5, color: "#d55e00",
            tokens: AppearanceTokens(
                light: AppearanceVariant(
                    markerSrgb: "#c55600", stripSrgb: "#faccb6", foregroundSrgb: "#000000",
                    outlineSrgb: "#903d00", washTopSrgb: "#ffe5d9", washBottomSrgb: "#fff9f6",
                    markerInkSrgb: "#000000"),
                dark: AppearanceVariant(
                    markerSrgb: "#d55e00", stripSrgb: "#49210a", foregroundSrgb: "#ffffff",
                    outlineSrgb: "#ffbb98", washTopSrgb: "#3b2215", washBottomSrgb: "#211915",
                    markerInkSrgb: "#000000")),
            identityId: "demo-club-identity", displayName: "Riverside Climbing Club",
            email: "treasurer@riversideclimbing.example"),
    ]

    /// People the demo's recipient fields complete.
    private static let addressBook: [DraftRecipient] = [
        DraftRecipient(address: "jonas.weber@halvorsen-partners.example", name: "Jonas Weber"),
        DraftRecipient(address: "priya.raman@northfieldsurvey.example", name: "Priya Raman"),
        DraftRecipient(address: "tomas.okafor@northfieldsurvey.example", name: "Tomás Okafor"),
        DraftRecipient(address: "ingrid@lindqvist.example", name: "Ingrid Lindqvist"),
        DraftRecipient(address: "bookings@riversideclimbing.example", name: "Riverside Bookings"),
        DraftRecipient(address: "elif@demir.example", name: "Elif Demir"),
        DraftRecipient(address: "accounts@fernhillgarage.example", name: "Fernhill Garage"),
        DraftRecipient(address: "nadia@brandt.example", name: "Nadia Brandt"),
        // The same colleague at home: the club writes to this one.
        DraftRecipient(address: "tomas@okafor.example", name: "Tomás Okafor"),
    ]

    private static let palette: [PaletteColor] = [
        PaletteColor(slot: 0, name: "Blue", colorSrgb: "#0072b2"),
        PaletteColor(slot: 1, name: "Orange", colorSrgb: "#e69f00"),
        PaletteColor(slot: 2, name: "Bluish green", colorSrgb: "#009e73"),
        PaletteColor(slot: 3, name: "Reddish purple", colorSrgb: "#cc79a7"),
        PaletteColor(slot: 4, name: "Sky blue", colorSrgb: "#56b4e9"),
        PaletteColor(slot: 5, name: "Vermilion", colorSrgb: "#d55e00"),
        PaletteColor(slot: 6, name: "Yellow", colorSrgb: "#f0e442"),
    ]

    /// What Undo Send finds when it reaches the demo's queue.
    enum UndoOutcome: Sendable {
        /// The attempt is still held and is cancelled.
        case cancels
        /// The attempt has already left the hold, as when Undo Send and
        /// the hold's end cross.
        case tooLate
    }

    private var drafts: [String: Draft] = [:]
    private var revisions = 0
    private var cue: ComposeCueMode
    private let undoSeconds: Int
    private let undo: UndoOutcome
    /// How many sends were queued and how many of them Undo Send took
    /// back.
    private(set) var queued = 0
    private(set) var cancelled = 0

    /// Without arguments the launch arguments decide; a test passes its
    /// own. Only the undo delays Settings offers count.
    init(cue: ComposeCueMode? = nil, undoSeconds: Int? = nil, undo: UndoOutcome = .cancels) {
        self.cue =
            cue ?? UserDefaults.standard.string(forKey: Self.cueKey).flatMap(ComposeCueMode.init(rawValue:))
            ?? .wash
        let asked = undoSeconds ?? UserDefaults.standard.integer(forKey: Self.undoSecondsKey)
        self.undoSeconds = SendSafety.undoSecondsChoices.contains(asked) ? asked : SendSafety.fallbackUndoSeconds
        self.undo = undo
    }

    private static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private static func receipt(_ command: String) -> Receipt {
        Receipt(command: command, resultJson: "{}", createdAtMs: now())
    }

    /// One ready-to-send draft per account. Indices are into
    /// `demoAccounts` and `addressBook`.
    private struct DemoLetter {
        let account: Int
        /// A reply to a message received in the same account.
        let isReply: Bool
        let subject: String
        let to: [Int]
        let cc: [Int]
        let body: String
    }

    private static let letters: [DemoLetter] = [
        DemoLetter(
            account: 0, isReply: true, subject: "Re: Site visit on Thursday", to: [0], cc: [1],
            body: """
                Hi Jonas,

                Thursday works. I'll bring the revised drainage drawings and both soil reports, so we can settle the retaining wall on site.

                Could you ask the contractor to have the north gate open by 8:30? Priya will join us around ten.

                Best,
                Mara
                """),
        DemoLetter(
            account: 1, isReply: false, subject: "Dad's seventieth on Saturday", to: [3], cc: [],
            body: """
                Hi Ingrid,

                I've booked the table at the boathouse for one o'clock, twelve of us. Could you bring the photo album from Mum's shelf? I'll collect the cake on the way.

                Mara
                """),
        DemoLetter(
            account: 2, isReply: false, subject: "Hall booking for the spring course", to: [5, 8],
            cc: [4],
            body: """
                Hello all,

                The hall is ours on Tuesday evenings from 3 March, 18:30 to 21:00. The deposit is paid; the balance of 240 francs is due by the end of February.

                Please tell me by Friday how many ropes your group needs.

                Mara
                Treasurer, Riverside Climbing Club
                """),
    ]

    /// A draft that is ready to send. Each `turn` takes the next
    /// account's letter, starting with the account whose name begins
    /// with `first` (Work without one).
    func makeDraft(turn: Int, startingWith first: String?) -> String {
        let offset =
            first.flatMap { wanted in
                Self.demoAccounts.firstIndex { $0.name.lowercased().hasPrefix(wanted.lowercased()) }
            } ?? 0
        let letter = Self.letters[(offset + max(0, turn)) % Self.letters.count]
        let account = Self.demoAccounts[letter.account]
        let id = "demo-\(UUID().uuidString.lowercased())"
        revisions += 1
        let revision = DraftRevision(
            revisionId: "demo-revision-\(revisions)", seq: Int64(revisions), baseRevisionId: nil,
            accountId: account.id, identityId: account.identityId, format: .plain, plainFlowed: true,
            subject: letter.subject, to: letter.to.map { Self.addressBook[$0] },
            cc: letter.cc.map { Self.addressBook[$0] }, bcc: [], bodySource: letter.body, attachments: [],
            createdAtMs: Self.now())
        drafts[id] = Draft(
            draftId: id, state: .editing, replyToOccurrenceId: letter.isReply ? 1 : nil,
            replyAccountId: letter.isReply ? account.id : nil, forwardOfMessageId: nil, revision: revision,
            attempt: nil, createdAtMs: Self.now(), updatedAtMs: Self.now())
        return id
    }

    // MARK: DraftStore

    func draft(id: String) async throws -> Draft {
        guard let draft = drafts[id] else { throw CoreFailure.notFound(what: "draft") }
        return draft
    }

    func saveDraft(
        idempotencyKey: String, draftId: String, baseRevisionId: String?, content: DraftContent
    ) async throws -> DraftSaved {
        guard var draft = drafts[draftId] else { throw CoreFailure.notFound(what: "draft") }
        revisions += 1
        let identity = Self.demoAccounts.first { $0.identityId == content.identityId }
        let kept: [DraftAttachmentRef] = content.attachments.compactMap {
            if case .retained(let reference) = $0 { return reference }
            return nil
        }
        let revision = DraftRevision(
            revisionId: "demo-revision-\(revisions)", seq: Int64(revisions),
            baseRevisionId: draft.revision?.revisionId, accountId: identity?.id,
            identityId: content.identityId, format: content.format, plainFlowed: content.plainFlowed,
            subject: content.subject, to: content.to, cc: content.cc, bcc: content.bcc,
            bodySource: content.bodySource, attachments: kept, createdAtMs: Self.now())
        draft.revision = revision
        draft.updatedAtMs = Self.now()
        drafts[draftId] = draft
        return DraftSaved(receipt: Self.receipt("save_draft"), revisionId: revision.revisionId)
    }

    func discardDraft(idempotencyKey: String, draftId: String) async throws -> Receipt {
        drafts[draftId] = nil
        return Self.receipt("discard_draft")
    }

    func publishDraftAttachment(file: URL) async throws -> DraftAttachmentObject {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo keeps no attachments.")
    }

    func publishDraftAttachment(bytes: Data) async throws -> DraftAttachmentObject {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo keeps no attachments.")
    }

    func republishDraftAttachment(
        draftId: String, revisionId: String, reference: DraftAttachmentRef
    ) async throws -> DraftAttachmentObject {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo keeps no attachments.")
    }

    // MARK: RecipientSource

    /// "Name <address>" or a bare address, separated by commas outside
    /// quotes and angle brackets. Enough for a demo; the core's parser
    /// is the real one.
    func parseDraftRecipients(text: String) async throws -> [DraftRecipient] {
        var pieces: [String] = []
        var current = ""
        var quoted = false
        var bracketed = false
        for character in text {
            switch character {
            case "\"": quoted.toggle()
            case "<" where !quoted: bracketed = true
            case ">" where !quoted: bracketed = false
            case "," where !quoted && !bracketed:
                pieces.append(current)
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        pieces.append(current)
        return try pieces.compactMap { piece in
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            var name: String?
            var address = trimmed
            if let open = trimmed.lastIndex(of: "<"), trimmed.hasSuffix(">") {
                address = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
                let label = trimmed[..<open].trimmingCharacters(
                    in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"")))
                name = label.isEmpty ? nil : label
            }
            let parts = address.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
                !address.contains(where: \.isWhitespace)
            else {
                throw CoreFailure.invalidInput(field: "recipients", message: "\(trimmed) is not an address.")
            }
            return DraftRecipient(address: address, name: name)
        }
    }

    func recipientCompletions(prefix: String, limit: UInt32) async throws -> [DraftRecipient] {
        let wanted = prefix.lowercased()
        guard !wanted.isEmpty else { return [] }
        return Array(
            Self.addressBook.filter {
                $0.address.lowercased().hasPrefix(wanted)
                    || ($0.name ?? "").lowercased().split(separator: " ").contains { $0.hasPrefix(wanted) }
            }.prefix(Int(limit)))
    }

    // MARK: ComposeCatalogSource

    /// Catalog reads waiting for `releaseCatalog()`; nil lets them
    /// through. A test keeps a closing window from finishing with it.
    private var heldCatalogReads: [CheckedContinuation<Void, Never>]?

    func holdCatalog() { heldCatalogReads = [] }

    func releaseCatalog() {
        let waiting = heldCatalogReads ?? []
        heldCatalogReads = nil
        for read in waiting { read.resume() }
    }

    func composeCatalog(preferredAccountId: String?) async throws -> ComposeCatalog {
        if heldCatalogReads != nil {
            await withCheckedContinuation { heldCatalogReads?.append($0) }
        }
        let identities = Self.demoAccounts.map {
            ComposeIdentity(
                identityId: $0.identityId, accountId: $0.id, accountName: $0.name, accountKind: .proton,
                email: $0.email, displayName: $0.displayName, replyTo: nil, signatureSource: nil,
                isDefault: true, sendable: .validated, revision: 1)
        }
        return ComposeCatalog(identities: identities, defaultIdentityId: Self.demoAccounts[0].identityId)
    }

    // MARK: SendSource

    func sendDraft(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String]
    ) async throws -> SendQueued {
        queued += 1
        return SendQueued(receipt: Self.receipt("send_draft"), attemptId: "demo-attempt-\(idempotencyKey)")
    }

    func scheduleSend(
        idempotencyKey: String, draftId: String, revisionId: String, acks: [String],
        sendAtMs: Int64, unlessAnswered: Bool
    ) async throws -> SendQueued {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo cannot schedule messages.")
    }

    func sendScheduledNow(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo has no Out Box.")
    }

    func setReplyReminder(
        idempotencyKey: String, attemptId: String, remindAtMs: Int64?
    ) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo has no reminders.")
    }

    func cancelSend(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        switch undo {
        case .cancels:
            cancelled += 1
            return Self.receipt("cancel_send")
        case .tooLate:
            throw CoreFailure.conflict(detail: "the message is already being sent")
        }
    }

    func resolveUnknownSend(
        idempotencyKey: String, attemptId: String, resolution: UnknownResolution
    ) async throws -> ResolvedUnknown {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo has no Out Box.")
    }

    func confirmSendRoute(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo has no Out Box.")
    }

    func retryRejectedRecipients(idempotencyKey: String, attemptId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo has no Out Box.")
    }

    func outBox() async throws -> OutBox {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo has no Out Box.")
    }

    /// A reply sent from another account than the one that received the
    /// original gets the cross-account notice, as in the core.
    func crossAccountNotice(draftId: String, revisionId: String) async throws -> CrossAccountNotice? {
        guard let draft = drafts[draftId], let source = draft.replyAccountId,
            let route = draft.revision?.accountId, route != source
        else { return nil }
        return CrossAccountNotice(
            sourceAccountId: source, routeAccountId: route,
            ack: "demo-ack-\(draft.revision?.identityId ?? "")")
    }

    // MARK: SendSafetySettingsSource

    func settings() async throws -> [Setting] {
        [
            Setting(
                key: SendSafety.undoSecondsKey, value: String(undoSeconds),
                isDefault: undoSeconds == SendSafety.fallbackUndoSeconds)
        ]
    }

    func setSetting(key: String, value: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo keeps no settings.")
    }

    // MARK: AppearanceSource

    func appearance() async throws -> Appearance {
        Appearance(
            generation: 1,
            accounts: Self.demoAccounts.map {
                AccountAppearance(
                    accountId: $0.id, colorSrgb: $0.color, tokens: $0.tokens, symbol: nil,
                    monogram: $0.monogram, collides: false, assignment: .paletteV1(slot: $0.slot), revision: 1)
            },
            identities: Self.demoAccounts.map {
                IdentityAppearance(
                    identityId: $0.identityId, accountId: $0.id, colorSrgb: $0.color, colorOverrideSrgb: nil,
                    tokens: $0.tokens, symbolOverride: nil, monogram: $0.monogram, revision: nil)
            })
    }

    func appearanceEvents(generation: UInt64) async throws -> any AppearanceEventSource {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo's appearance doesn't change.")
    }

    func setAccountAppearance(
        accountId: String, expectedRevision: Int64, change: AccountAppearanceChange
    ) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo's appearance doesn't change.")
    }

    func setIdentityAppearance(
        identityId: String, expectedRevision: Int64?, change: IdentityAppearanceChange
    ) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "The Send-Off Demo's appearance doesn't change.")
    }

    nonisolated func palette() -> [PaletteColor] { Self.palette }

    // MARK: ComposeCueSource

    func composeCue() async throws -> ComposeCueMode { cue }

    func setComposeCue(_ mode: ComposeCueMode) async throws -> Receipt {
        cue = mode
        return Self.receipt("set_setting")
    }

    // MARK: ReplyAccountSource

    func accounts() async throws -> [Account] {
        Self.demoAccounts.enumerated().map { index, account in
            Account(
                accountId: account.id, kind: .proton, displayName: account.name, state: .active,
                stateReason: nil, sortOrder: Int64(index))
        }
    }
}

@MainActor
enum SendOffDemo {
    /// `-sendOffDemo YES` opens the demo at launch.
    static let launchKey = "sendOffDemo"

    /// `-sendOffDemoReduceMotion YES` shows the Reduce Motion send-off
    /// without changing the system setting.
    static let reduceMotionKey = "sendOffDemoReduceMotion"

    /// `-sendOffDemoAccount personal` (or `work`, `climbing`) picks the
    /// first window's account; each further window takes the next.
    static let accountKey = "sendOffDemoAccount"

    private static var opened = 0

    /// A compose window over the demo's accounts, holding a draft that
    /// is ready to send. Its content is editable like any draft's.
    /// Without arguments the launch arguments decide and each window
    /// takes the next account's letter; a test names its own `turn` and
    /// hears the announcements through `announce`.
    static func makeWindow(
        source: SendOffDemoSource = SendOffDemoSource(), turn: Int? = nil,
        announce: (@MainActor (String) -> Void)? = nil
    ) async -> ComposeWindowController {
        let appearance = AppearanceModel(source: source)
        await appearance.refresh()
        let cue = ComposeCueModel(source: source)
        await cue.reload()
        let draftId = await source.makeDraft(
            turn: turn ?? opened, startingWith: UserDefaults.standard.string(forKey: accountKey))
        if turn == nil { opened += 1 }
        let controller: ComposeWindowController
        if let announce {
            controller = ComposeWindowController(
                source: source, draftId: draftId, appearance: appearance, cue: cue, sendSource: source,
                settingsSource: source, replyAccountSource: source, announceRoute: announce)
        } else {
            controller = ComposeWindowController(
                source: source, draftId: draftId, appearance: appearance, cue: cue, sendSource: source,
                settingsSource: source, replyAccountSource: source)
        }
        // A demo draft exists only in memory: nothing to restore later.
        controller.window?.isRestorable = false
        if UserDefaults.standard.object(forKey: reduceMotionKey) != nil {
            let reduce = UserDefaults.standard.bool(forKey: reduceMotionKey)
            controller.reduceMotion = { reduce }
        }
        return controller
    }
}
