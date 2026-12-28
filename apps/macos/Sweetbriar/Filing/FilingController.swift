// One main window's filing (spec/08 "Keyboard filing"): admits the
// commands, captures the list's selection, opens the palette, flies the
// bundles, and shows the toast, its Undo and the refusals.
// `FilingModel` runs them.

import AppKit
import Observation
import SweetbriarBridge

@MainActor
final class FilingController: NSObject {
    let model: FilingModel
    let toastView = FilingToastView()
    /// Edit → Undo in the list. Not the window's: a ⌘Z meant for the
    /// search field or a note would move mail.
    let undoManager = UndoManager()
    private(set) var palette: FilingPalette?

    private weak var window: NSWindow?
    private let list: MessageListViewController
    private let sidebar: SidebarModel
    private let appearance: AppearanceModel
    private let writes: ArchiveWriteTasks
    /// The archive takes writes and the list pane shows messages.
    private let canFile: @MainActor () -> Bool
    private let canWrite: @MainActor () -> Bool
    private let latency: LatencyRecorder
    private var offered: FilingToast.ID?
    private var retired = false

    /// Bundles' picture over the window (spec/08); nil flies nothing.
    var flightView: FilingFlightView?
    /// Where a bundle comes down for a mailbox, from the sidebar, in
    /// window coordinates.
    var landingRects: (@MainActor (Mailbox) -> (row: CGRect?, heading: CGRect?, visible: CGRect?))?
    /// Reduce Motion: no flight at all.
    var reduceMotion: @MainActor () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    init(
        source: any FilingSource, window: NSWindow, list: MessageListViewController,
        sidebar: SidebarModel, appearance: AppearanceModel, writes: ArchiveWriteTasks,
        canWrite: @escaping @MainActor () -> Bool, canFile: @escaping @MainActor () -> Bool,
        latency: LatencyRecorder = .shared
    ) {
        model = FilingModel(source: source)
        self.window = window
        self.list = list
        self.sidebar = sidebar
        self.appearance = appearance
        self.writes = writes
        self.canWrite = canWrite
        self.canFile = canFile
        self.latency = latency
        super.init()
        toastView.onUndo = { [weak self] id in self?.undo(id) }
        observeToast()
    }

    /// The commands act in the key main window on a selection, never
    /// while text is being edited.
    var isEnabled: Bool {
        list.list.map { canAct(on: $0.selectedIDs) } ?? false
    }

    /// The commands' rule for `ids`: the selection, or the rows a
    /// context click targets.
    func canAct(on ids: Set<Int64>) -> Bool {
        guard !ids.isEmpty, !retired, let window, window.isKeyWindow else { return false }
        return window.attachedSheet == nil && !window.isEditingText && canFile()
    }

    /// Archive or Move to Trash, on `ids` or the selection.
    func file(_ action: FilingAction, ids: Set<Int64>? = nil) {
        guard let captured = capture(ids), canAct(on: captured.ids) else {
            NSSound.beep()
            return
        }
        // spec/08 "Latency log": from the command, to the receipt and
        // to the rows leaving the list.
        let spans = Self.latency(of: action).map {
            (visible: latency.begin($0.visible), durable: latency.begin($0.durable))
        }
        // A new filing command ends the flight on screen at once. Its own
        // waits for the selection: only then are the accounts' order and
        // shares known, offscreen rows included.
        let ticket = flightView?.reserve()
        writes.run(revision: writes.revision) { [weak self] in
            guard let self, let selection = await resolve(captured) else { return }
            let flight = beginFlight(ticket, ids: captured.ids, selection: selection, on: captured.model)
            let hidden = hideRows(action, captured)
            if hidden != nil, let spans { list.endWhenGone(spans.visible, ids: captured.ids) }
            let filed = await perform(
                action, on: selection, flight: flight.map { ($0, captured.model) })
            end(hidden, in: captured.model, filed: filed)
            // A retire cancels the rest without a failure: nothing counts.
            guard filed, !retired, !Task.isCancelled, let spans else { return }
            latency.finish(spans.durable)
            if hidden == nil { list.endWhenGone(spans.visible, ids: captured.ids) }
        }
    }

    /// Take the rows out of the list as the command starts, when it is
    /// one that files them out of it (spec/08 "Keyboard filing").
    private func hideRows(
        _ action: FilingAction, _ captured: (model: ListWindowModel, ids: Set<Int64>)
    ) -> ListWindowModel.HiddenRows? {
        let shown = captured.model.mailboxId.flatMap { id in
            sidebar.mailboxes.values.joined().first { $0.mailboxId == id }
        }
        guard action.takesRows(outOf: captured.model.windowSpec, mailbox: shown) else { return nil }
        return captured.model.hide(captured.ids)
    }

    /// `perform`, with the rows out of the list meanwhile.
    private func fileAway(
        _ action: FilingAction, _ selection: FilingSelection,
        _ captured: (model: ListWindowModel, ids: Set<Int64>), flight: UUID? = nil
    ) async {
        let hidden = hideRows(action, captured)
        let filed = await perform(action, on: selection, flight: flight.map { ($0, captured.model) })
        end(hidden, in: captured.model, filed: filed)
    }

    /// The rows return when any account refused: the core's own list
    /// then takes out those that were filed.
    private func end(
        _ hidden: ListWindowModel.HiddenRows?, in model: ListWindowModel, filed: Bool
    ) {
        guard let hidden else { return }
        if filed { model.settle(hidden) } else { model.restore(hidden) }
    }

    /// The spans Archive and Move to Trash record; the other filing
    /// commands record none.
    static func latency(
        of action: FilingAction
    ) -> (visible: LatencyInteraction, durable: LatencyInteraction)? {
        switch action {
        case .archive: (.archiveVisible, .archiveDurable)
        case .trash: (.deleteVisible, .deleteDurable)
        case .move, .addLabel, .removeLabel: nil
        }
    }

    /// Move to… or a label command: the palette, then the action on
    /// the selection, or `ids`, as it was when the command was invoked.
    func choose(_ choice: FilingChoice, ids: Set<Int64>? = nil) {
        guard let captured = capture(ids), canAct(on: captured.ids) else {
            NSSound.beep()
            return
        }
        let revision = writes.revision
        writes.run(revision: revision) { [weak self] in
            guard let self, let selection = await resolve(captured) else { return }
            await present(choice, for: selection, captured: captured, revision: revision)
        }
    }

    /// Undo, from the toast or Edit → Undo.
    func undo(_ id: FilingToast.ID) {
        guard !retired, canWrite() else {
            NSSound.beep()
            return
        }
        writes.run(revision: writes.revision) { [weak self] in
            guard let self else { return }
            let failures = await model.undo(id)
            explain(failures, title: "Couldn't undo", accountsNamed: false)
        }
    }

    /// Another list shows, or another pane: the flight over the old
    /// rows ends at once (spec/08).
    func endFlight() {
        flightView?.cancel()
    }

    /// The archive's content is being retired: nothing from it is
    /// offered again.
    func retire() {
        retired = true
        model.retire()
        toastView.show(nil)
        undoManager.removeAllActions()
        palette?.cancel(nil)
        flightView?.cancel()
    }

    private func capture(_ ids: Set<Int64>?) -> (model: ListWindowModel, ids: Set<Int64>)? {
        guard let model = list.model, let ids = ids ?? list.list?.selectedIDs else { return nil }
        return (model, ids)
    }

    private func resolve(
        _ captured: (model: ListWindowModel, ids: Set<Int64>)
    ) async -> FilingSelection? {
        do {
            return try await captured.model.filingSelection(of: captured.ids)
        } catch is CancellationError {
            return nil
        } catch {
            explain([FilingFailure(error: error)], title: Self.refusedTitle, accountsNamed: false)
            return nil
        }
    }

    private func present(
        _ choice: FilingChoice, for selection: FilingSelection,
        captured: (model: ListWindowModel, ids: Set<Int64>), revision: UInt64
    ) async {
        guard let accountId = selection.onlyAccountId else {
            explain(
                [FilingFailure(error: FilingRefusal.severalAccounts)],
                title: Self.refusedTitle, accountsNamed: false)
            return
        }
        guard let mailboxes = sidebar.mailboxes[accountId] else {
            explain(
                [FilingFailure(error: FilingRefusal.mailboxesUnread)],
                title: Self.refusedTitle, accountsNamed: false)
            return
        }
        let candidates = choice.candidates(
            in: mailboxes, shownMailboxId: captured.model.mailboxId)
        let name = accountName(accountId)
        guard !candidates.isEmpty else {
            showExplanation(choice.nothingToChoose(account: name), title: Self.refusedTitle)
            return
        }

        await model.loadRecentMailboxes()
        guard !retired, !Task.isCancelled, let window, window.isVisible, window.attachedSheet == nil
        else { return }
        let palette = FilingPalette(
            choice: choice, mailboxes: candidates, recent: model.recentMailboxIds,
            accountName: name,
            account: appearance.appearance?.accounts.first { sameStoredID($0.accountId, accountId) })
        self.palette = palette
        palette.begin(on: window) { [weak self] mailbox in
            guard let self else { return }
            self.palette = nil
            list.list?.focus()
            guard !retired, let mailbox, canWrite() else { return }
            let action = choice.action(mailbox)
            // Any filing ends the flight on screen; moves fly, labels leave
            // their rows where they are.
            let ticket = flightView?.reserve()
            let flight: UUID? =
                if case .move = action {
                    beginFlight(ticket, ids: captured.ids, selection: selection, on: captured.model)
                } else {
                    nil
                }
            // A restore admitted meanwhile refuses this revision.
            writes.run(revision: revision) { [weak self] in
                guard let self else { return }
                await fileAway(action, selection, captured, flight: flight)
            }
        }
    }

    fileprivate static let refusedTitle = "Couldn't file the messages"

    /// Whether every part was filed. A `flight` over the list it began
    /// on flies or drops each account's bundle as its call is answered.
    @discardableResult
    private func perform(
        _ action: FilingAction, on selection: FilingSelection,
        flight: (id: UUID, list: ListWindowModel)? = nil
    ) async -> Bool {
        let failures = await model.perform(action, on: selection, mailboxes: sidebar.mailboxes) {
            [weak self] outcome in
            guard let self, let flight else { return }
            answered(outcome, action: action, flight: flight)
        }
        // Refused before any account's call: no bundle goes anywhere.
        if let flight, failures.contains(where: { $0.accountId == nil }) {
            flightView?.dropAll(flight: flight.id)
        }
        let partly = failures.count < selection.parts.count
        explain(
            failures, title: partly ? "Some messages weren't filed" : Self.refusedTitle,
            accountsNamed: selection.parts.count > 1)
        return failures.isEmpty
    }

    // MARK: Bundles

    /// Lift the rows of `ids` that are on screen into bundles, in the
    /// order `selection` names their accounts; nil when none is on
    /// screen, there is no overlay, Reduce Motion is on, `model` is no
    /// longer the list shown, or the command's claim `ticket` ended.
    private func beginFlight(
        _ ticket: FilingFlightView.Ticket?, ids: Set<Int64>, selection: FilingSelection, on model: ListWindowModel
    ) -> UUID? {
        guard let ticket, let flightView, !retired, !reduceMotion(), list.model === model,
            let shown = list.list, flightView.window != nil, flightView.window === shown.window
        else { return nil }
        let cards = shown.flightCards(for: ids).map { card in
            var card = card
            card.frame = flightView.convert(card.frame, from: nil)
            return card
        }
        guard !cards.isEmpty else { return nil }
        let rows = shown.listView
        let area = flightView.convert(rows.convert(rows.bounds, to: nil), from: nil)
        return flightView.begin(
            ticket, cards: cards, order: selection.parts.map(\.accountId),
            looks: looks(for: Set(cards.map(\.accountId))), counts: Self.counts(of: selection), area: area)
    }

    private func answered(
        _ outcome: FilingPartOutcome, action: FilingAction, flight: (id: UUID, list: ListWindowModel)
    ) {
        guard let flightView else { return }
        // Another list shown meanwhile: its rows aren't these.
        guard list.model === flight.list else {
            flightView.cancel(flight: flight.id)
            return
        }
        switch outcome {
        case .refused(let account):
            flightView.fall(account, flight: flight.id)
        case .filed(let account, _):
            flightView.land(account, flight: flight.id) { [weak self] in
                self?.landing(for: action, account: account) ?? .edge(.zero)
            }
        }
    }

    /// Where `account`'s bundle comes down, looked up as it leaves.
    private func landing(for action: FilingAction, account: String) -> FilingFlight.Landing {
        let mailboxes = sidebar.mailboxes[account] ?? []
        let destination: Mailbox? =
            switch action {
            case .archive: FilingDestinations.archive(in: mailboxes)
            case .trash: mailboxes.first { $0.role == .trash }
            case .move(let mailbox): mailbox
            case .addLabel, .removeLabel: nil
            }
        let rects = destination.flatMap { landingRects?($0) }
        func local(_ rect: CGRect?) -> CGRect? { rect.flatMap { flightView?.convert($0, from: nil) } }
        let rows = list.list?.listView
        let listEdge = rows.flatMap { rows in flightView?.convert(rows.convert(rows.bounds, to: nil), from: nil) }
            .map { CGPoint(x: $0.minX + 8, y: $0.midY) } ?? .zero
        return FilingFlight.landing(
            row: local(rects?.row), heading: local(rects?.heading), sidebar: local(rects?.visible),
            listEdge: listEdge)
    }

    /// Each account's share of `selection`, offscreen rows included.
    private static func counts(of selection: FilingSelection) -> [String: Int] {
        selection.parts.reduce(into: [:]) { $0[$1.accountId, default: 0] += $1.count }
    }

    /// The accounts' tokens as bundles and stubs show them: the band in
    /// the strip's fill, the label in the marker, and the outline under
    /// Increase Contrast or Differentiate Without Color.
    private func looks(for accounts: Set<String>) -> [String: FilingFlightView.Look] {
        let base: NSView = flightView.map { $0 as NSView } ?? toastView
        let dark = base.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let workspace = NSWorkspace.shared
        let edged = workspace.accessibilityDisplayShouldIncreaseContrast
            || workspace.accessibilityDisplayShouldDifferentiateWithoutColor
        var looks: [String: FilingFlightView.Look] = [:]
        for account in accounts {
            guard let found = appearance.appearance?.accounts.first(where: { sameStoredID($0.accountId, account) })
            else { continue }
            let variant = dark ? found.tokens.dark : found.tokens.light
            looks[account] = FilingFlightView.Look(
                monogram: found.monogram, band: appearanceColor(variant.stripSrgb),
                marker: appearanceColor(variant.markerSrgb), markerInk: appearanceColor(variant.markerInkSrgb),
                outline: edged ? appearanceColor(variant.outlineSrgb) : nil)
        }
        return looks
    }

    private func accountName(_ id: String) -> String {
        guard let section = sidebar.sections.first(where: { $0.id == id }) else { return id }
        return SidebarViewController.accountLabel(section, among: sidebar.sections)
    }

    private func explain(_ failures: [FilingFailure], title: String, accountsNamed: Bool) {
        guard !failures.isEmpty else { return }
        let lines = failures.map { failure in
            guard accountsNamed, let account = failure.accountId else { return failure.explanation }
            return "\(accountName(account)): \(failure.explanation)"
        }
        showExplanation(lines.joined(separator: "\n"), title: title)
    }

    private func showExplanation(_ text: String, title: String) {
        guard !retired, let window, window.isVisible else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.beginSheetModal(for: window) { _ in }
    }

    private func observeToast() {
        withObservationTracking {
            _ = model.toast
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !retired else { return }
                toastDidChange()
                observeToast()
            }
        }
    }

    /// Show the toast, announce a new one, and keep Edit → Undo to it.
    private func toastDidChange() {
        let toast = model.toast
        toastView.show(toast, stubs: toast.map(stubs(for:)) ?? [])
        guard toast?.id != offered else { return }
        offered = toast?.id
        undoManager.removeAllActions()
        guard let toast else { return }

        let shares = toast.parts.map { (name: accountName($0.accountId), count: $0.count) }
        NSAccessibility.post(
            element: NSApplication.shared, notification: .announcementRequested,
            userInfo: [
                .announcement: FilingFlight.announcement(toast.message, shares: shares),
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        guard toast.canUndo else { return }
        let id = toast.id
        undoManager.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated { controller.undo(id) }
        }
        undoManager.setActionName("Filing")
    }

    /// One stub per filed account when there were several (spec/08).
    private func stubs(for toast: FilingToast) -> [FilingToastView.Stub] {
        guard toast.parts.count > 1 else { return [] }
        let looks = looks(for: Set(toast.parts.map(\.accountId)))
        return toast.parts.map { part in
            let look = looks[part.accountId] ?? .neutral
            return FilingToastView.Stub(
                words: FilingFlight.band(monogram: look.monogram, count: part.count),
                spoken: "\(part.count.formatted(.number)) from \(accountName(part.accountId))",
                fill: look.marker, ink: look.markerInk, outline: look.outline)
        }
    }
}

// MARK: - Drops on the sidebar

extension FilingController: MessageDropTarget {
    func takesDrop(from source: Any?) -> Bool {
        guard !retired, canFile(), let window, window.attachedSheet == nil else { return false }
        return list.list?.isDragSource(source) == true
    }

    func drop(from source: Any?, onto mailbox: Mailbox) -> Bool {
        guard takesDrop(from: source), let captured = capture(list.list?.draggedIDs),
            !captured.ids.isEmpty
        else { return false }
        // A drop files too: the flight on screen ends. Drags carry their
        // own image, so it flies nothing.
        endFlight()
        return writes.run(revision: writes.revision) { [weak self] in
            guard let self, let selection = await resolve(captured) else { return }
            do {
                let action = try FilingDestinations.dropAction(
                    onto: mailbox, shownMailboxId: captured.model.mailboxId)
                await fileAway(action, selection, captured)
            } catch {
                explain(
                    [FilingFailure(error: error)], title: Self.refusedTitle, accountsNamed: false)
            }
        }
    }
}
