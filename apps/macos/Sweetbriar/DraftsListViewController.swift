// The Drafts (local) list (spec/08 "Drafts (local)"): one row per local
// draft over `DraftListModel`, in the core's order. Double-click or
// Return opens the row's draft through `onOpen`, Delete asks and removes
// it through `onDelete`; a failed reload keeps
// the rows and shows the error with Retry. `ListPaneController` puts it,
// or the Out Box, in the main window's list pane in place of the
// message list.

import AppKit
import SwiftUI
import SweetbriarBridge

@MainActor
final class DraftsListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
    NSMenuItemValidation
{
    let model: DraftListModel
    /// Open the draft with this id.
    var onOpen: (@MainActor (String) -> Void)?
    /// Delete the draft with this id; the user has agreed.
    var onDelete: (@MainActor (String) -> Void)?
    /// Asks before a draft is deleted; tests answer for the user.
    lazy var confirmDelete: @MainActor (DraftListModel.Row) async -> Bool = { [weak self] in
        await self?.askToDelete($0) ?? false
    }
    private var asking: Task<Void, Never>?
    /// The chosen draft. The table's selected row can't stand in for it: a
    /// save moves a draft to the top, and the row number then names another.
    private var selectedID: String?
    private var rendering = false
    let tableView = DraftsTableView()
    let errorLabel = NSTextField(wrappingLabelWithString: "")
    let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private let errorRow = NSStackView()
    private let pane = ErrorTopPane()
    private let emptyLabel = NSTextField(labelWithString: "No local drafts")
    private var reloads: [UUID: Task<Void, Never>] = [:]
    private static let columnID = NSUserInterfaceItemIdentifier("draft")
    private static let cellID = NSUserInterfaceItemIdentifier("draftCell")

    /// The identities' colors for each row's chip; nil keeps them neutral.
    private let appearance: AppearanceModel?

    init(model: DraftListModel, appearance: AppearanceModel? = nil) {
        self.model = model
        self.appearance = appearance
        super.init(nibName: nil, bundle: nil)
        if appearance != nil { observeAppearance() }
    }

    /// Recolor the rows' chips when an identity's appearance changes.
    private func observeAppearance() {
        withObservationTracking {
            _ = appearance?.appearance
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isViewLoaded { self.tableView.reloadData() }
                self.observeAppearance()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("DraftsListViewController is built in code") }

    override func loadView() {
        let column = NSTableColumn(identifier: Self.columnID)
        column.title = "Drafts"
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 74
        tableView.style = .inset
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(openClicked)
        tableView.onReturn = { [weak self] in self?.openChosen() }
        tableView.onDelete = { [weak self] in self?.deleteDraft(at: self?.tableView.selectedRow ?? -1) }
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Draft", action: #selector(openFromMenu), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Delete Draft…", action: #selector(deleteFromMenu), keyEquivalent: "").target = self
        tableView.menu = menu
        tableView.setAccessibilityIdentifier("draftsList")
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true

        errorLabel.textColor = .secondaryLabelColor
        errorLabel.setAccessibilityIdentifier("draftsError")
        retryButton.target = self
        retryButton.action = #selector(retry)
        retryButton.setAccessibilityIdentifier("draftsRetry")
        errorRow.setViews([errorLabel, retryButton], in: .leading)
        errorRow.spacing = 8
        errorRow.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 0, right: 12)
        errorRow.isHidden = true

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        let stack = NSStackView(views: [errorRow, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        for view in [errorRow, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        stack.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        view = pane
        pane.fill(with: stack)
    }

    /// Re-read the list, then show it. Reloads coalesce in the model, so
    /// every caller renders after the latest read.
    func reload() {
        guard !model.isRetired else { return }
        let id = UUID()
        reloads[id] = Task { [weak self] in
            guard let self else { return }
            await model.reload()
            reloads[id] = nil
            render()
        }
    }

    /// The old archive is going away: nothing opens and late reads are
    /// dropped.
    func retire() {
        onOpen = nil
        onDelete = nil
        asking?.cancel()
        model.retire()
        render()
    }

    func waitForRetirement() async {
        for task in Array(reloads.values) { await task.value }
    }

    func render() {
        guard isViewLoaded else { return }
        rendering = true
        tableView.reloadData()
        let row = model.rows.firstIndex { $0.id == selectedID }
        tableView.selectRowIndexes(row.map { [$0] } ?? [], byExtendingSelection: false)
        rendering = false
        if let error = model.lastError {
            errorLabel.stringValue = "Couldn't load drafts: \(error.localizedDescription)"
            errorRow.isHidden = false
        } else {
            errorRow.isHidden = true
        }
        pane.showsError = !errorRow.isHidden
        emptyLabel.isHidden = !model.rows.isEmpty || model.lastError != nil || model.isRetired
    }

    @objc private func retry() { reload() }

    /// Return and the tests open the selection; only a double-click
    /// opens the clicked row, so Return never reopens an earlier click.
    func openChosen() { open(row: tableView.selectedRow) }

    /// A double-click opens the row it hit; one below the last row hits
    /// none and opens nothing, whatever is selected.
    @objc private func openClicked() {
        let row = tableView.clickedRow
        guard row >= 0 else { return }
        open(row: row)
    }

    private func open(row: Int) {
        guard model.rows.indices.contains(row), let id = model.draftId(forRow: model.rows[row].id) else {
            return
        }
        onOpen?(id)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !rendering else { return }
        let row = tableView.selectedRow
        selectedID = model.rows.indices.contains(row) ? model.rows[row].id : nil
    }

    // MARK: Deleting

    @objc private func openFromMenu() { open(row: tableView.clickedRow) }
    @objc private func deleteFromMenu() { deleteDraft(at: tableView.clickedRow) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let row = tableView.clickedRow
        guard model.rows.indices.contains(row) else { return false }
        return menuItem.action != #selector(deleteFromMenu) || canDelete(model.rows[row])
    }

    /// A queued draft belongs to the Out Box, which cancels its send first.
    private func canDelete(_ row: DraftListModel.Row) -> Bool { onDelete != nil && !row.isQueued }

    /// Ask, then delete the draft at `row`; its neighbour is chosen next.
    func deleteDraft(at row: Int) {
        guard asking == nil, model.rows.indices.contains(row), canDelete(model.rows[row]) else {
            return NSSound.beep()
        }
        let draft = model.rows[row]
        asking = Task { [weak self] in
            guard let self else { return }
            defer { asking = nil }
            guard await confirmDelete(draft), !Task.isCancelled else { return }
            if let index = model.rows.firstIndex(where: { $0.id == draft.id }) {
                let rest = model.rows[(index + 1)...].first ?? model.rows[..<index].last
                if selectedID == draft.id { selectedID = rest?.id }
            }
            onDelete?(draft.id)
        }
    }

    private func askToDelete(_ draft: DraftListModel.Row) async -> Bool {
        guard let window = view.window, window.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "Delete the draft “\(draft.subject)”?"
        alert.informativeText = "You can't undo this."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard model.rows.indices.contains(row) else { return nil }
        let cell =
            tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? DraftRowView
            ?? DraftRowView(identifier: Self.cellID)
        cell.configure(model.rows[row], appearance: appearance?.appearance)
        return cell
    }
}

/// A list with an error row above it. The window's content reaches under
/// its toolbar: a scroll view insets its rows by itself, but an error row
/// at the top would be covered, so the list starts below it meanwhile.
@MainActor
final class ErrorTopPane: NSView {
    private var underToolbar: NSLayoutConstraint?
    private var belowToolbar: NSLayoutConstraint?

    var showsError = false {
        didSet {
            guard showsError != oldValue else { return }
            (showsError ? underToolbar : belowToolbar)?.isActive = false
            (showsError ? belowToolbar : underToolbar)?.isActive = true
        }
    }

    func fill(with list: NSView) {
        list.translatesAutoresizingMaskIntoConstraints = false
        addSubview(list)
        underToolbar = list.topAnchor.constraint(equalTo: topAnchor)
        belowToolbar = list.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor)
        underToolbar?.isActive = true
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: leadingAnchor),
            list.trailingAnchor.constraint(equalTo: trailingAnchor),
            list.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

/// A table that opens its selection on Return and deletes it on Delete.
@MainActor
final class DraftsTableView: NSTableView {
    var onReturn: (@MainActor () -> Void)?
    var onDelete: (@MainActor () -> Void)?

    override func keyDown(with event: NSEvent) {
        // Return, or Enter on the keypad.
        if ["\r", "\u{3}"].contains(event.charactersIgnoringModifiers), let onReturn {
            onReturn()
            return
        }
        // Delete, or the forward one, without a modifier.
        if ["\u{7F}", "\u{F728}"].contains(event.charactersIgnoringModifiers),
            event.modifierFlags.isDisjoint(with: [.command, .option, .control]), let onDelete
        {
            onDelete()
            return
        }
        super.keyDown(with: event)
    }
}

/// One draft: subject, its From identity, recipients, then "Queued" and
/// the update time.
@MainActor
final class DraftRowView: NSTableCellView {
    private let subject = NSTextField(labelWithString: "")
    /// The From identity's chip (spec/08 "Drafts (local)").
    private let from = NSHostingView(rootView: AccountChip(label: "", accountId: "", appearance: nil))
    private let recipients = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private static let updated = Date.FormatStyle(date: .abbreviated, time: .shortened)

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        subject.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        for label in [subject, recipients, detail] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        recipients.textColor = .secondaryLabelColor
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        from.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [subject, from, recipients, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("DraftRowView is built in code") }

    func configure(_ row: DraftListModel.Row, appearance: Appearance?) {
        subject.stringValue = row.subject
        let (label, owner) = Self.from(row.from)
        from.rootView = AccountChip(
            label: label, owner: owner ?? .account(""), appearance: owner == nil ? nil : appearance,
            identifier: "draftFrom-\(row.id)")
        recipients.stringValue = row.recipients
        recipients.isHidden = row.recipients.isEmpty
        let updated = row.updated.formatted(Self.updated)
        detail.stringValue = row.isQueued ? "Queued · \(updated)" : updated
        setAccessibilityIdentifier("draftRow-\(row.id)")
        setAccessibilityLabel(
            [row.subject, Self.spokenFrom(row.from), row.recipients, detail.stringValue]
                .filter { !$0.isEmpty }
                .joined(separator: ", "))
    }

    /// What VoiceOver reads for the From line: "From" and the identity,
    /// or the row's own words when there is none (spec/08 "Drafts
    /// (local)"), never "From No sending identity".
    static func spokenFrom(_ from: DraftListModel.From) -> String {
        let (label, owner) = Self.from(from)
        return owner == nil ? label : "From \(label)"
    }

    /// A row's From label, and the identity whose chip it is: none when
    /// the draft has no identity or its identity is unavailable.
    static func from(_ from: DraftListModel.From) -> (label: String, owner: AccountChip.Owner?) {
        switch from {
        case .none:
            ("No sending identity", nil)
        case .unavailable:
            ("Sending identity unavailable", nil)
        case .identity(let identity):
            (
                IdentityStripContent.label(for: identity),
                .identity(id: identity.identityId, accountId: identity.accountId)
            )
        }
    }
}

/// The main window's list pane: the message list, or the drafts list,
/// or the Out Box, in its place (spec/08).
@MainActor
final class ListPaneController: NSViewController {
    enum Pane {
        case messages
        case drafts
        case outBox
    }

    let messages: NSViewController
    let drafts: DraftsListViewController
    let outBox: OutBoxViewController
    private(set) var pane: Pane = .messages
    /// Another pane is about to show.
    var onShow: (@MainActor (Pane) -> Void)?

    init(messages: NSViewController, drafts: DraftsListViewController, outBox: OutBoxViewController) {
        self.messages = messages
        self.drafts = drafts
        self.outBox = outBox
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("ListPaneController is built in code") }

    override func loadView() {
        let container = NSView()
        for child in [messages, drafts, outBox] {
            addChild(child)
            child.view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child.view)
            NSLayoutConstraint.activate([
                child.view.topAnchor.constraint(equalTo: container.topAnchor),
                child.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                child.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                child.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            ])
        }
        view = container
        show(pane)
    }

    func show(_ pane: Pane) {
        if pane != self.pane { onShow?(pane) }
        self.pane = pane
        guard isViewLoaded else { return }
        messages.view.isHidden = pane != .messages
        drafts.view.isHidden = pane != .drafts
        outBox.view.isHidden = pane != .outBox
        outBox.setShown(pane == .outBox)
    }
}
