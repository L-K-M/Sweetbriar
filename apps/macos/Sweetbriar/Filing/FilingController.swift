// One main window's filing (spec/08 "Keyboard filing"): admits the
// commands, captures the list's selection, opens the palette, and
// shows the toast, its Undo and the refusals. `FilingModel` runs them.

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
        writes.run(revision: writes.revision) { [weak self] in
            guard let self, let selection = await resolve(captured) else { return }
            let hidden = hideRows(action, captured)
            if hidden != nil, let spans { list.endWhenGone(spans.visible, ids: captured.ids) }
            let filed = await perform(action, on: selection)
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
        _ captured: (model: ListWindowModel, ids: Set<Int64>)
    ) async {
        let hidden = hideRows(action, captured)
        let filed = await perform(action, on: selection)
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

    /// The archive's content is being retired: nothing from it is
    /// offered again.
    func retire() {
        retired = true
        model.retire()
        toastView.show(nil)
        undoManager.removeAllActions()
        palette?.cancel(nil)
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
            // A restore admitted meanwhile refuses this revision.
            writes.run(revision: revision) { [weak self] in
                guard let self else { return }
                await fileAway(choice.action(mailbox), selection, captured)
            }
        }
    }

    fileprivate static let refusedTitle = "Couldn't file the messages"

    /// Whether every part was filed.
    private func perform(_ action: FilingAction, on selection: FilingSelection) async -> Bool {
        let failures = await model.perform(action, on: selection, mailboxes: sidebar.mailboxes)
        let partly = failures.count < selection.parts.count
        explain(
            failures, title: partly ? "Some messages weren't filed" : Self.refusedTitle,
            accountsNamed: selection.parts.count > 1)
        return failures.isEmpty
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
        toastView.show(toast)
        guard toast?.id != offered else { return }
        offered = toast?.id
        undoManager.removeAllActions()
        guard let toast else { return }

        NSAccessibility.post(
            element: NSApplication.shared, notification: .announcementRequested,
            userInfo: [
                .announcement: toast.message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        guard toast.canUndo else { return }
        let id = toast.id
        undoManager.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated { controller.undo(id) }
        }
        undoManager.setActionName("Filing")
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
