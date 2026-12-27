import Foundation
import Observation

// `SidebarModel`: what the main window's sidebar lists (spec/08
// "Sidebar"), free of AppKit so the bridge's Linux tests exercise it.
//
//   Unified                      ← fixed: Inbox, Flagged, Drafts, Out
//     Inbox      unified(inbox)    Box, then the saved views in
//     Flagged    flagged           saved_views() order, each opening
//     Drafts (local) drafts        View(id); Drafts is the local list
//     Out Box        outBox
//     <saved view>   view(id)
//   <account>                    ← one section per account, in order
//     <mailbox>  mailbox(id)     ← folders, labels, virtual; a mailbox
//                                  that isn't selectable opens nothing
//
// It reads `accounts()`, then each account's `mailboxes()`, one reload
// at a time; a reload asked for meanwhile runs next. `generation` is
// the oldest list generation the sections show, so a list that saw a
// newer one can ask for a reload with `noteGeneration`.

/// The sidebar queries a model needs from the core (spec/07 "Other
/// queries"). `CoreBridge` adopts it; tests substitute a fake.
public protocol SidebarSource: Sendable {
    func accounts() async throws -> [Account]
    func mailboxes(accountId: String) async throws -> Mailboxes
    func savedViews() async throws -> [SavedView]
    func upsertSavedView(idempotencyKey: String, params: SavedViewParams) async throws -> Receipt
    func deleteSavedView(idempotencyKey: String, viewId: String) async throws -> Receipt
}

extension CoreBridge: SidebarSource {}

@MainActor
@Observable
public final class SidebarModel {
    /// One group of entries under a heading.
    public struct Section: Identifiable, Equatable, Sendable {
        /// `unified`, or the account's id.
        public var id: String
        public var title: String
        /// In display order, each entry directly after its parent or that
        /// parent's other descendants.
        public var entries: [Entry]
        /// The account an account section lists; `nil` for unified.
        public var account: Account?

        public init(id: String, title: String, entries: [Entry], account: Account? = nil) {
            self.id = id
            self.title = title
            self.entries = entries
            self.account = account
        }
    }

    /// One row under a heading.
    public struct Entry: Identifiable, Equatable, Sendable {
        /// Unique across the sidebar: the section's id, then the
        /// entry's.
        public var id: String
        public var title: String
        /// The title with the names of the entries it is nested in, for
        /// places that show it alone.
        public var path: String
        /// The entry of the same section it is nested in.
        public var parentID: String?
        /// Unread messages, for mailboxes; nil where none is shown.
        public var unread: UInt64?
        public var target: Target

        public init(
            id: String, title: String, path: String? = nil, parentID: String? = nil,
            unread: UInt64?, target: Target
        ) {
            self.id = id
            self.title = title
            self.path = path ?? title
            self.parentID = parentID
            self.unread = unread
            self.target = target
        }
    }

    /// What choosing an entry does.
    public enum Target: Equatable, Sendable {
        /// Open a list over this window.
        case window(WindowSpec)
        /// Show the local drafts list (spec/08 "Drafts (local)").
        case drafts
        /// Show the Out Box (spec/08 "Out Box").
        case outBox
        /// Nothing yet: shown disabled, with why.
        case unavailable(note: String)
    }

    /// The unified section's id, also its entries' prefix.
    public static let unifiedSectionID = "unified"
    /// The Unified Inbox entry's id: the main window's first choice.
    public static let unifiedInboxID = "\(unifiedSectionID)/inbox"
    /// The unified Flagged entry's id.
    public static let unifiedFlaggedID = "\(unifiedSectionID)/flagged"
    /// The Drafts (local) entry's id.
    public static let unifiedDraftsID = "\(unifiedSectionID)/drafts"
    /// The Out Box entry's id.
    public static let unifiedOutBoxID = "\(unifiedSectionID)/outbox"
    /// A saved view's entry id, stable across reloads.
    public static func savedViewEntryID(_ viewId: String) -> String {
        "\(unifiedSectionID)/view/\(viewId)"
    }
    /// The note on a mailbox that isn't selectable (spec/08).
    static let notSelectableNote = "This mailbox holds no messages of its own."

    /// The unified section, then one per account.
    public private(set) var sections: [Section] = [SidebarModel.unifiedSection([])]

    /// Account context comes from the loaded section, never by splitting an
    /// opaque entry identifier. Unified, removed and unknown entries have none.
    public func accountId(forEntry entryId: String) -> String? {
        sections.first {
            $0.id != Self.unifiedSectionID && $0.entries.contains { $0.id == entryId }
        }?.id
    }

    /// The Proton account a section heading or entry belongs to, which
    /// "Sign in again" opens the sign-in sheet for (spec/08); `nil` for
    /// every other row.
    public func protonAccount(forRow rowId: String) -> Account? {
        let section = sections.first { section in
            section.id == rowId || section.entries.contains { $0.id == rowId }
        }
        guard let account = section?.account, account.kind == .proton else { return nil }
        return account
    }

    /// The oldest list generation the account sections show; 0 before
    /// the first reload.
    public private(set) var generation: UInt64 = 0

    /// True until the archive holds anything beyond the implicit local
    /// archive: no other account and no imported mailboxes yet. The
    /// shell shows its first-run welcome over an empty Unified Inbox.
    public var isFreshArchive: Bool {
        sections.dropFirst().allSatisfy { section in
            section.account?.kind == .local && section.entries.isEmpty
        }
    }

    /// The first selectable mailbox in the local archive, for an empty
    /// Unified Inbox to lead to after an import. Imported mailboxes have
    /// no inferred role, so their mail is not in Unified Inbox.
    public var localArchiveEntry: Entry? {
        for section in sections where section.account?.kind == .local {
            if let entry = section.entries.first(where: {
                if case .window(.mailbox) = $0.target { return true }
                return false
            }) {
                return entry
            }
        }
        return nil
    }

    /// The unread messages in every account's Inbox mailbox, counted
    /// once each. This is the app's Dock badge total; it excludes the
    /// other roles (Sent, Archive, Trash, labels) so filing mail does
    /// not leave a badge behind.
    ///
    /// `mailboxes` is keyed by account id alone, never by the unified
    /// section, so no Inbox is counted twice. The key is still checked
    /// rather than assumed, since its keys come from the core.
    public var inboxUnread: UInt64 {
        var total: UInt64 = 0
        for (sectionId, list) in mailboxes where sectionId != Self.unifiedSectionID {
            for mailbox in list where mailbox.role == .inbox {
                total += mailbox.unread
            }
        }
        return total
    }

    /// The saved views the unified section lists, in `saved_views()`
    /// order.
    public private(set) var savedViews: [SavedView] = []

    /// Each account's mailboxes as the sections show them, for filing
    /// (spec/08 "Keyboard filing").
    public private(set) var mailboxes: [String: [Mailbox]] = [:]

    /// Why the last reload failed, if it did; the sections keep what
    /// they showed before.
    public private(set) var lastError: (any Error)?

    private let source: any SidebarSource
    @ObservationIgnored
    private var reloading = false
    @ObservationIgnored
    private var reloadAgain = false

    public init(source: any SidebarSource) {
        self.source = source
    }

    /// The entry with `id`, if listed.
    public func entry(id: String) -> Entry? {
        for section in sections {
            if let entry = section.entries.first(where: { $0.id == id }) {
                return entry
            }
        }
        return nil
    }

    /// The mailbox an account section's entry lists; nil for any other.
    public func mailbox(forEntry entryId: String) -> Mailbox? {
        guard let account = accountId(forEntry: entryId) else { return nil }
        return mailboxes[account]?.first {
            Self.mailboxEntryID(account: account, mailbox: $0.mailboxId) == entryId
        }
    }

    /// The entry id of an account's Inbox, falling back to its first
    /// selectable mailbox; nil when the account or no listed destination
    /// is present. A notification tap uses this to land where its
    /// messages live (spec/10 "Notifications").
    public func inboxEntryID(accountId: String) -> String? {
        guard let section = sections.first(where: { $0.id == accountId }) else { return nil }
        func entryID(for mailbox: Mailbox) -> String? {
            let id = Self.mailboxEntryID(account: accountId, mailbox: mailbox.mailboxId)
            return section.entries.contains { $0.id == id } ? id : nil
        }
        let mailboxes = mailboxes[accountId] ?? []
        if let inbox = mailboxes.first(where: { $0.role == .inbox }),
            let id = entryID(for: inbox) {
            return id
        }
        for mailbox in mailboxes where mailbox.selectable {
            if let id = entryID(for: mailbox) { return id }
        }
        return nil
    }

    private static func mailboxEntryID(account: String, mailbox: Int64) -> String {
        "\(account)/\(mailbox)"
    }

    /// The saved view `id` names, if listed.
    public func savedView(id: String) -> SavedView? {
        savedViews.first { $0.viewId == id }
    }

    /// Create a view from a search (spec/08 Search): the query and sort
    /// are stored, the scope is not part of a saved view (07 Views).
    @discardableResult
    public func saveView(
        name: String, queryJSON: String, sort: SavedViewSort
    ) async throws -> SavedView {
        let receipt = try await source.upsertSavedView(
            idempotencyKey: UUID().uuidString,
            params: SavedViewParams(viewId: nil, name: name, queryJson: queryJSON, sort: sort)
        )
        guard let viewId = receipt.savedViewID else {
            throw CoreFailure.internalError(detail: "The saved view's receipt named no view id.")
        }
        try await reloadSavedViews()
        guard let view = savedView(id: viewId) else {
            throw CoreFailure.internalError(detail: "The saved view vanished after writing.")
        }
        return view
    }

    /// Rename a view, keeping its stored query and sort (spec/08).
    @discardableResult
    public func renameView(id: String, to name: String) async throws -> SavedView {
        guard let view = savedView(id: id) else {
            throw CoreFailure.notFound(what: "saved view \(id)")
        }
        _ = try await source.upsertSavedView(
            idempotencyKey: UUID().uuidString,
            params: SavedViewParams(
                viewId: id, name: name, queryJson: view.queryJson, sort: view.sort
            )
        )
        try await reloadSavedViews()
        guard let renamed = savedView(id: id) else {
            throw CoreFailure.internalError(detail: "The renamed view vanished after writing.")
        }
        return renamed
    }

    /// Delete a view; an unknown id is `NotFound` (spec/07 Views).
    public func deleteView(id: String) async throws {
        _ = try await source.deleteSavedView(idempotencyKey: UUID().uuidString, viewId: id)
        try await reloadSavedViews()
    }

    /// Re-read the saved views after a write (spec/08); a reload in
    /// flight runs again, as it may have listed before the write.
    private func reloadSavedViews() async throws {
        if reloading { reloadAgain = true }
        updateSavedViews(try await source.savedViews())
    }

    /// Re-read every account and its mailboxes. One reload runs at a
    /// time: a call during one makes it run again once it ends, and
    /// returns at once.
    public func reload() async {
        guard !reloading else {
            reloadAgain = true
            return
        }
        reloading = true
        defer { reloading = false }
        repeat {
            reloadAgain = false
            await readOnce()
        } while reloadAgain
    }

    /// A list saw `listGeneration`: reload if the sections show an
    /// older one.
    public func noteGeneration(_ listGeneration: UInt64) async {
        guard listGeneration > generation else { return }
        await reload()
    }

    /// Called after every read, successful or not. `sections` is
    /// replaced on each list-generation change, so a caller that
    /// observes it directly re-reads whenever mail arrives; this
    /// callback lets a caller re-read only what it draws and decide
    /// for itself whether anything changed.
    public var onSectionsRead: (@MainActor () -> Void)?

    private func readOnce() async {
        do {
            let accounts = try await source.accounts()
            var accountSections: [Section] = []
            var oldest: UInt64?
            var byAccount: [String: [Mailbox]] = [:]
            for account in accounts {
                let list = try await source.mailboxes(accountId: account.accountId)
                oldest = min(oldest ?? list.generation, list.generation)
                accountSections.append(Self.section(for: account, list.mailboxes))
                byAccount[account.accountId] = list.mailboxes
            }
            let views = try await source.savedViews()
            updateSavedViews(views)
            sections = [Self.unifiedSection(views)] + accountSections
            mailboxes = byAccount
            generation = oldest ?? generation
            lastError = nil
            onSectionsRead?()
        } catch {
            lastError = error
            onSectionsRead?()
        }
    }
    /// Relist the saved views after a write, without re-reading accounts.
    private func updateSavedViews(_ views: [SavedView]) {
        savedViews = views
        guard !sections.isEmpty else { return }
        sections[0] = Self.unifiedSection(views)
    }

    /// The unified section: Inbox and Flagged open windows, Drafts
    /// (local) the drafts list, Out Box the Out Box (spec/08); each
    /// saved view opens `View(id)` (07).
    private static func unifiedSection(_ views: [SavedView]) -> Section {
        let fixed: [Entry] = [
            Entry(
                id: unifiedInboxID,
                title: "Inbox",
                unread: nil,
                target: .window(.unified(.inbox))
            ),
            Entry(
                id: unifiedFlaggedID,
                title: "Flagged",
                unread: nil,
                target: .window(.flagged)
            ),
            Entry(
                id: unifiedDraftsID,
                title: "Drafts (local)",
                unread: nil,
                target: .drafts
            ),
            Entry(
                id: unifiedOutBoxID,
                title: "Out Box",
                unread: nil,
                target: .outBox
            ),
        ]
        var entries = fixed
        for view in views {
            entries.append(
                Entry(
                    id: savedViewEntryID(view.viewId),
                    title: view.name,
                    unread: nil,
                    target: .window(.view(view.viewId))
                )
            )
        }
        return Section(id: unifiedSectionID, title: "Unified", entries: entries)
    }

    /// One account's section: its mailboxes, nested as the server names
    /// them (spec/08: imported mailboxes are flat).
    private static func section(for account: Account, _ mailboxes: [Mailbox]) -> Section {
        Section(
            id: account.accountId,
            title: account.displayName,
            entries: MailboxTree.places(mailboxes).map { place in
                let mailbox = place.mailbox
                return Entry(
                    id: mailboxEntryID(account: account.accountId, mailbox: mailbox.mailboxId),
                    title: place.title,
                    path: mailbox.name,
                    parentID: place.parent.map {
                        mailboxEntryID(account: account.accountId, mailbox: $0)
                    },
                    unread: mailbox.unread,
                    target: mailbox.selectable
                        ? .window(.mailbox(mailbox.mailboxId))
                        : .unavailable(note: notSelectableNote)
                )
            },
            account: account
        )
    }
}
