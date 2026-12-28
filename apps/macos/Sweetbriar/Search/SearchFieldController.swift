// Search entry and AST chips (spec/08). The native editor keeps live text
// and composition; the bridge owns parsing and the parent owns windows.
// The field itself sits in the main window's toolbar; this controller's
// strip below it holds scope, sort, Save as View…, chips and status, and
// shows only while a search is under way, as Mail's search bar does.

import AppKit
import Observation
import SweetbriarBridge

@MainActor
final class SearchFieldController: NSViewController {
    private let model: SearchFieldModel
    /// Sidebar names can arrive after the strip.
    private let scopes: @MainActor () -> [(label: String, scope: SearchScope)]

    private let field = NSSearchField()
    private let scopePopup = NSPopUpButton()
    private let sortPopup = NSPopUpButton()
    private let saveButton = NSButton(title: "Save as View…", target: nil, action: nil)
    private let chipScroll = NSScrollView()
    private let chipRow = NSStackView()
    private let statusLabel = NSTextField(labelWithString: "")

    private var chipTopSpace: NSLayoutConstraint!
    private var chipHeight: NSLayoutConstraint!
    /// The strip's edges while it shows, and its zero height while no
    /// search is under way.
    private var expanded: [NSLayoutConstraint] = []
    private var collapsed: NSLayoutConstraint!
    private var statusTopSpace: NSLayoutConstraint!
    private var statusHeight: NSLayoutConstraint!
    /// Display sync must not become user input.
    private var applyingModelText = false
    /// Retain ownership of the temporary error marking across editor changes.
    private weak var lastEditor: NSTextView?
    private var underlinedRange: NSRange?
    private var scopeMenuTracking = false
    /// The last failed Save as View write, shown in the status line.
    private var saveError: (any Error)?
    /// One save at a time; a second name cannot duplicate the view.
    private var saveInFlight = false
    private var savedQueryJSON: String?
    private var savedSort: SearchSort?

    /// The app's save: the search's current query and sort cross the
    /// bridge, and the new view is selected in the sidebar (spec/08).
    var onSaveAsView: (@MainActor (String) async throws -> Void)?
    /// Asks for a view name; tests substitute a direct answer.
    var promptForName: (@MainActor (_ confirm: @escaping (String?) -> Void) -> Void)?

    init(
        model: SearchFieldModel,
        scopes: @escaping @MainActor () -> [(label: String, scope: SearchScope)]
    ) {
        self.model = model
        self.scopes = scopes
        super.init(nibName: nil, bundle: nil)
        model.hasMarkedText = { [weak self] in
            (self?.field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
        }
    }

    required init?(coder: NSCoder) {
        fatalError("SearchFieldController is built in code")
    }

    /// The native field the keystroke benchmark types into (plan M1.6q2).
    var fieldForBenchmark: NSSearchField { field }

    /// The field the main window's toolbar search item shows.
    var searchField: NSSearchField { field }

    /// Escape cleared the search: the parent returns focus to its list.
    var onCancel: (@MainActor () -> Void)?

    /// Whether a search is under way: text, a parse failure or a failed
    /// save to show. The strip collapses otherwise.
    var isSearching: Bool {
        !model.text.isEmpty || model.isComposing || model.failure != nil || saveError != nil
    }

    override func loadView() {
        let strip = NSView()
        field.placeholderString = "Search mail"
        field.delegate = self
        field.target = self
        field.action = #selector(submitField(_:))
        field.sendsWholeSearchString = true // The model owns incremental debounce.
        field.setAccessibilityIdentifier("search.field")
        field.setAccessibilityLabel("Search mail")

        let scopeMenu = NSMenu()
        scopeMenu.delegate = self
        scopePopup.menu = scopeMenu
        scopePopup.setAccessibilityIdentifier("search.scope")
        scopePopup.setAccessibilityLabel("Search scope")
        scopePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopePopup.cell?.lineBreakMode = .byTruncatingTail

        sortPopup.addItems(withTitles: SortItem.allCases.map(\.title))
        sortPopup.target = self
        sortPopup.action = #selector(sortChanged(_:))
        sortPopup.setAccessibilityIdentifier("search.sort")
        sortPopup.setAccessibilityLabel("Sort search results")

        saveButton.bezelStyle = .rounded
        saveButton.controlSize = .small
        saveButton.target = self
        saveButton.action = #selector(saveAsView(_:))
        saveButton.setAccessibilityIdentifier("search.saveView")
        saveButton.setAccessibilityLabel("Save as View")
        saveButton.isEnabled = false

        chipRow.orientation = .horizontal
        chipRow.spacing = 4
        chipRow.alignment = .centerY
        chipRow.setAccessibilityIdentifier("search.chips")
        chipScroll.documentView = chipRow
        chipScroll.hasHorizontalScroller = true
        chipScroll.hasVerticalScroller = false
        chipScroll.autohidesScrollers = true
        chipScroll.borderType = .noBorder
        chipScroll.isHidden = true

        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setAccessibilityIdentifier("search.status")
        statusLabel.isHidden = true

        scopePopup.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        sortPopup.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        for subview in [scopePopup, sortPopup, saveButton, chipScroll, statusLabel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            strip.addSubview(subview)
        }
        chipRow.translatesAutoresizingMaskIntoConstraints = false
        chipTopSpace = chipScroll.topAnchor.constraint(equalTo: scopePopup.bottomAnchor)
        chipHeight = chipScroll.heightAnchor.constraint(equalToConstant: 0)
        statusTopSpace = statusLabel.topAnchor.constraint(equalTo: chipScroll.bottomAnchor)
        statusHeight = statusLabel.heightAnchor.constraint(equalToConstant: 0)
        expanded = [
            scopePopup.topAnchor.constraint(equalTo: strip.topAnchor, constant: 6),
            statusLabel.bottomAnchor.constraint(equalTo: strip.bottomAnchor, constant: -6),
        ]
        collapsed = strip.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            scopePopup.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 8),
            scopePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            scopePopup.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
            sortPopup.leadingAnchor.constraint(equalTo: scopePopup.trailingAnchor, constant: 8),
            sortPopup.centerYAnchor.constraint(equalTo: scopePopup.centerYAnchor),
            saveButton.leadingAnchor.constraint(
                greaterThanOrEqualTo: sortPopup.trailingAnchor, constant: 8),
            saveButton.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -8),
            saveButton.centerYAnchor.constraint(equalTo: scopePopup.centerYAnchor),
            chipTopSpace, chipHeight, statusTopSpace, statusHeight,
            chipScroll.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 8),
            chipScroll.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -8),
            chipRow.leadingAnchor.constraint(equalTo: chipScroll.contentView.leadingAnchor),
            chipRow.topAnchor.constraint(equalTo: chipScroll.contentView.topAnchor),
            chipRow.bottomAnchor.constraint(equalTo: chipScroll.contentView.bottomAnchor),
            chipRow.trailingAnchor.constraint(
                greaterThanOrEqualTo: chipScroll.contentView.trailingAnchor
            ),
            statusLabel.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 8),
            statusLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: strip.trailingAnchor, constant: -8
            ),
        ])
        view = strip
        observeScopes()
        applyModel()
        observeModel()
    }

    // MARK: - Model to view

    /// Retire the editor buffer as well as its parser ticket on list navigation.
    func navigated(to spec: WindowSpec) {
        if case .search = spec { return }
        applyingModelText = true
        _ = field.abortEditing()
        field.stringValue = ""
        model.navigated(to: spec)
        applyingModelText = false
        if isViewLoaded { applyModel() }
    }

    private func observeModel() {
        withObservationTracking {
            _ = model.text
            _ = model.clauses
            _ = model.sort
            _ = model.failure
            _ = model.errorRange
            _ = model.lastValidText
            _ = model.queryJSON
            _ = model.isParsing
            _ = model.canEditClauses
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.applyModel()
                self?.observeModel()
            }
        }
    }

    func applyModel() {
        updateChipEnablement()
        // Native composition owns its text and presentation until commit.
        guard !model.isComposing else { return }
        syncText()
        sortPopup.selectItem(at: (model.sort == .date ? SortItem.date : .relevance).rawValue)
        saveButton.isEnabled = model.queryJSON != nil && !saveInFlight
        // A different query or sort replaces the last failed save's
        // message; unrelated model updates leave it visible.
        if savedQueryJSON != model.queryJSON || savedSort != model.sort {
            saveError = nil
            savedQueryJSON = model.queryJSON
            savedSort = model.sort
        }
        rebuildChips()
        refreshStatus()
        refreshErrorMarking()
        refreshVisibility()
    }

    /// Show the strip while a search is under way; collapse it, and
    /// hide its controls, otherwise.
    private func refreshVisibility() {
        guard isViewLoaded else { return }
        let searching = isSearching
        view.isHidden = !searching
        if searching {
            collapsed.isActive = false
            NSLayoutConstraint.activate(expanded)
        } else {
            NSLayoutConstraint.deactivate(expanded)
            collapsed.isActive = true
        }
    }

    /// Compare live bytes before writing; rewriting equal text drops the caret.
    private func syncText() {
        let editor = field.currentEditor() as? NSTextView
        lastEditor = editor ?? lastEditor
        let live = editor?.string ?? field.stringValue
        guard editor?.hasMarkedText() != true,
              !live.utf8.elementsEqual(model.text.utf8) else { return }
        setFieldText(model.text, editor: editor)
    }

    private func setFieldText(_ text: String, editor: NSTextView?) {
        applyingModelText = true
        defer { applyingModelText = false }
        if let editor {
            editor.string = text
        } else {
            field.stringValue = text
        }
    }

    private func updateChipEnablement() {
        for subview in chipRow.arrangedSubviews {
            (subview as? NSButton)?.isEnabled = model.canEditClauses
        }
    }

    // MARK: - Scope and sort

    /// Enumerating all mailboxes belongs to sidebar and scope changes,
    /// independent of text edits and parser replies.
    private func observeScopes() {
        let entries = withObservationTracking {
            _ = model.scope
            return scopes()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeScopes() }
        }
        refreshScopeMenu(entries)
    }

    /// Missing display names must not silently broaden a chosen scope.
    private func refreshScopeMenu(_ entries: [(label: String, scope: SearchScope)]) {
        guard !scopeMenuTracking else { return }
        guard let menu = scopePopup.menu else { return }
        menu.removeAllItems()
        var options: [(String, SearchScope)] = [("All accounts", .all)]
        var seen: Set<SearchScope> = [.all]
        for entry in entries where seen.insert(entry.scope).inserted {
            options.append((entry.label, entry.scope))
        }
        if !seen.contains(model.scope) {
            switch model.scope {
            case .all: break
            case .account(let id): options.append(("Account \(id)", model.scope))
            case .mailbox(let id): options.append(("Mailbox \(id)", model.scope))
            }
        }
        for (title, scope) in options {
            let item = NSMenuItem(
                title: title, action: #selector(scopeChosen(_:)), keyEquivalent: ""
            )
            item.target = self
            item.representedObject = scope
            item.state = scope == model.scope ? .on : .off
            menu.addItem(item)
        }
        if let current = menu.items.first(where: {
            ($0.representedObject as? SearchScope) == model.scope
        }) {
            scopePopup.select(current)
        } else {
            scopePopup.selectItem(at: 0)
        }
    }

    @objc
    private func scopeChosen(_ sender: NSMenuItem) {
        guard let scope = sender.representedObject as? SearchScope else { return }
        model.chooseScope(scope)
    }

    @objc
    private func sortChanged(_ sender: NSPopUpButton) {
        model.chooseSort(SortItem(rawValue: sender.indexOfSelectedItem)?.sort ?? .relevance)
    }

    // MARK: - Clause chips

    private func rebuildChips() {
        chipRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for clause in model.clauses where clause.isChip {
            let button = ClauseChipButton(
                title: clause.label, target: self, action: #selector(editClause(_:))
            )
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.clauseID = clause.id
            button.menu = clauseMenu(for: clause)
            button.isEnabled = model.canEditClauses
            button.setAccessibilityIdentifier("search.clause.\(clause.id.uuidString)")
            button.setAccessibilityLabel("Search clause \(clause.label)")
            chipRow.addArrangedSubview(button)
        }
        let hasChips = !chipRow.arrangedSubviews.isEmpty
        chipScroll.isHidden = !hasChips
        chipTopSpace.constant = hasChips ? 6 : 0
        chipHeight.constant = hasChips ? 24 : 0
    }

    /// Expiring UUIDs prevent a stale menu action from editing another clause.
    private func clauseMenu(for clause: SearchClause) -> NSMenu {
        let menu = NSMenu(title: clause.label)
        for (title, action, command) in [
            ("Edit", #selector(editClauseItem(_:)), "search.editClause"),
            ("Remove", #selector(removeClauseItem(_:)), "search.removeClause"),
            ("Move earlier", #selector(moveClauseItem(_:)), "search.moveClauseEarlier"),
            ("Move later", #selector(moveClauseItem(_:)), "search.moveClauseLater"),
        ] as [(String, Selector, String)] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.identifier = MainMenuBuilder.ItemID.command(command)
            item.representedObject = clause.id
            item.isEnabled = model.canEditClauses
            menu.addItem(item)
        }
        return menu
    }

    @objc
    private func editClause(_ sender: ClauseChipButton) {
        if let id = sender.clauseID { editClause(id: id) }
    }

    @objc
    private func editClauseItem(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { editClause(id: id) }
    }

    /// Select the clause within core-canonical text, retaining groups and ids.
    private func editClause(id: UUID) {
        guard let selection = model.selection(for: id) else { return }
        model.updateText(selection.text, composition: .committed)
        setFieldText(selection.text, editor: field.currentEditor() as? NSTextView)
        guard let window = view.window,
              window.makeFirstResponder(field),
              let editor = field.currentEditor() as? NSTextView else { return }
        editor.setSelectedRange(selection.range)
    }

    @objc
    private func removeClauseItem(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID { model.removeClause(id) }
    }

    @objc
    private func moveClauseItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        model.moveClause(id, toward: sender.title == "Move earlier" ? .earlier : .later)
    }

    // MARK: - Status and error marking

    private func refreshStatus() {
        var text = ""
        if let saveError {
            text = saveError.localizedDescription
        } else if let failure = model.failure {
            text = failure.localizedDescription
            if model.queryJSON != nil, !model.lastValidText.isEmpty {
                text += " Showing results for: \(model.lastValidText)"
            }
        }
        statusLabel.stringValue = text
        statusLabel.isHidden = text.isEmpty
        statusTopSpace.constant = text.isEmpty ? 0 : 4
        statusHeight.isActive = text.isEmpty
        refreshVisibility()
    }

    /// EOF errors stay visible in the label; ordinary errors do not move the caret.
    private func refreshErrorMarking() {
        let editor = field.currentEditor() as? NSTextView
        if let applied = underlinedRange,
           let old = lastEditor ?? editor, !old.hasMarkedText(),
           let manager = old.layoutManager {
            let end = min(NSMaxRange(applied), old.string.utf16.count)
            if end > applied.location {
                let clear = NSRange(location: applied.location, length: end - applied.location)
                manager.removeTemporaryAttribute(.underlineColor, forCharacterRange: clear)
                manager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: clear)
            }
        }
        underlinedRange = nil
        lastEditor = editor
        guard let editor, let range = model.errorRange,
              range.length > 0,
              !editor.hasMarkedText(),
              NSMaxRange(range) <= editor.string.utf16.count
        else { return }
        editor.layoutManager?.addTemporaryAttributes([
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: NSColor.systemRed,
        ], forCharacterRange: range)
        underlinedRange = range
    }

    @objc private func submitField(_ sender: NSSearchField) {
        guard !model.isComposing else { return }
        model.updateText(sender.stringValue)
    }

    // MARK: - Save as view

    /// Ask for a name, then hand it to the app's save (spec/08 Search).
    @objc private func saveAsView(_ sender: NSButton) {
        guard model.queryJSON != nil, !saveInFlight else { return }
        saveError = nil
        refreshStatus()
        let confirm: (@MainActor (String?) -> Void) = { [weak self] name in
            guard let self,
                let name,
                !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !self.saveInFlight
            else { return }
            self.saveInFlight = true
            self.saveButton.isEnabled = false
            self.saveError = nil
            self.refreshStatus()
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.saveInFlight = false
                    self.saveButton.isEnabled = self.model.queryJSON != nil
                    self.refreshStatus()
                }
                do {
                    try await self.onSaveAsView?(name)
                } catch {
                    self.saveError = error
                    self.refreshStatus()
                }
            }
        }
        if let promptForName {
            promptForName(confirm)
        } else {
            presentNameSheet(confirm)
        }
    }

    /// The name sheet: an alert with a text field.
    private func presentNameSheet(_ confirm: @escaping @MainActor (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Save as View"
        alert.informativeText = "Name this search."
        let save = alert.addButton(withTitle: "Save")
        save.isEnabled = false
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Name"
        let validator = SavedViewNameValidator(save: save)
        field.delegate = validator
        alert.accessoryView = field
        let answer = { (response: NSApplication.ModalResponse) in
            // The field's delegate is weak; retain it until the sheet ends.
            withExtendedLifetime(validator) {
                confirm(response == .alertFirstButtonReturn ? field.stringValue : nil)
            }
        }
        if let window = view.window {
            alert.beginSheetModal(for: window) { answer($0) }
        } else {
            answer(alert.runModal())
        }
    }
}

/// Keep Save unavailable while the name field is blank, including edits
/// that have not yet been committed from its field editor.
@MainActor
private final class SavedViewNameValidator: NSObject, NSTextFieldDelegate {
    private weak var save: NSButton?

    init(save: NSButton) {
        self.save = save
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        let text = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
        save?.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension SearchFieldController: NSSearchFieldDelegate {
    /// The live field editor carries marked text, unlike the cell's stored value.
    func controlTextDidChange(_ notification: Notification) {
        guard !applyingModelText else { return }
        let editor = field.currentEditor() as? NSTextView
        let value = editor?.string ?? field.stringValue
        model.updateText(
            value,
            composition: editor?.hasMarkedText() == true ? .marked : .committed
        )
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard !applyingModelText else { return }
        if model.isComposing || !field.stringValue.utf8.elementsEqual(model.text.utf8) {
            model.updateText(field.stringValue, composition: .committed)
        }
    }

    /// Return submits the actual current value, cancellation clears;
    /// while a composition is live, both belong to the input method.
    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            model.updateText(textView.string, composition: .committed)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            model.clear()
            onCancel?()
            return true
        default:
            break
        }
        return false
    }
}

extension SearchFieldController: NSMenuDelegate {
    /// Sidebar scopes can arrive after the strip: rebuild on open.
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === scopePopup.menu { refreshScopeMenu(scopes()) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === scopePopup.menu { scopeMenuTracking = true }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === scopePopup.menu else { return }
        scopeMenuTracking = false
        refreshScopeMenu(scopes())
    }
}

/// Native context menus expose clause actions to keyboard and VoiceOver users.
@MainActor
private final class ClauseChipButton: NSButton {
    var clauseID: UUID?
}

/// The sort popup defaults to Relevance.
private enum SortItem: Int, CaseIterable {
    case relevance
    case date

    var title: String {
        self == .relevance ? "Relevance" : "Date"
    }

    var sort: SearchSort {
        self == .relevance ? .relevance : .date
    }
}
