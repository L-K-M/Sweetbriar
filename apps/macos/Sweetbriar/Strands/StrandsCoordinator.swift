// Separate Accounts at the main window's level (spec/08 "Message
// list"): which accounts the Unified Inbox's lanes are for, room for
// them in the reader's width and that width given back, the choice kept
// across launches, and the View menu's item.

import AppKit
import SweetbriarBridge

@MainActor
final class StrandsCoordinator {
    /// Where the choice and the width lent by the reader are kept.
    private static let wantedKey = "SeparateAccounts"
    private static let borrowedKey = "SeparateAccountsBorrowedWidth"

    private let defaults: UserDefaults
    private let sidebar: SidebarModel
    /// Opens a sidebar entry, as a click on it would.
    private let choose: (String) -> Void
    /// The main window's panes: sidebar, list and reader.
    weak var split: NSSplitViewController?

    init(defaults: UserDefaults = .standard, sidebar: SidebarModel, choose: @escaping (String) -> Void) {
        self.defaults = defaults
        self.sidebar = sidebar
        self.choose = choose
    }

    /// Whether the user wants lanes.
    var wanted: Bool { defaults.bool(forKey: Self.wantedKey) }

    /// The lanes of a list showing `spec`: the accounts whose Inbox the
    /// Unified Inbox gathers, in the sidebar's order; none for any
    /// other list.
    func accounts(for spec: WindowSpec?) -> [Strands.Account] {
        guard spec == .unified(.inbox) else { return [] }
        let sections = sidebar.sections
        return sections.compactMap { section in
            guard section.account != nil,
                sidebar.mailboxes[section.id]?.contains(where: { $0.role == .inbox }) == true
            else { return nil }
            return Strands.Account(id: section.id, name: SidebarViewController.accountLabel(section, among: sections))
        }
    }

    /// The View menu's Separate Accounts for the list the window shows:
    /// enabled, checked while lanes show, and why not when disabled.
    func menuState(for lanes: ListLanes?, spec: WindowSpec?) -> (enabled: Bool, on: Bool, help: String?) {
        guard let lanes, spec == .unified(.inbox) else { return (false, false, Strands.help(.otherList)) }
        if lanes.isSeparated { return (true, true, nil) }
        if case .unavailable(let reason) = room(for: lanes) { return (false, false, Strands.help(reason)) }
        return (true, false, nil)
    }

    private func room(for lanes: ListLanes) -> Strands.Room {
        guard let panes = panes else { return .unavailable(.otherList) }
        return Strands.room(
            accounts: lanes.accounts.count, listWidth: panes.list.frame.width - lanes.chrome,
            readerSpare: max(0, panes.reader.frame.width - panes.readerMinimum))
    }

    /// The list and reader panes, and the reader's least width. Read
    /// from the items: the split view may wrap their views.
    private var panes: (split: NSSplitView, list: NSView, reader: NSView, readerMinimum: CGFloat)? {
        guard let split, split.splitViewItems.count == 3 else { return nil }
        let items = split.splitViewItems
        return (split.splitView, items[1].viewController.view, items[2].viewController.view, items[2].minimumThickness)
    }

    /// The width the reader lent the list: the list's width before and
    /// after.
    private var borrowed: (before: CGFloat, after: CGFloat)? {
        get {
            guard let widths = defaults.array(forKey: Self.borrowedKey) as? [Double], widths.count == 2 else {
                return nil
            }
            return (CGFloat(widths[0]), CGFloat(widths[1]))
        }
        set {
            if let newValue {
                defaults.set([Double(newValue.before), Double(newValue.after)], forKey: Self.borrowedKey)
            } else {
                defaults.removeObject(forKey: Self.borrowedKey)
            }
        }
    }

    /// Move the divider between list and reader so the list is `width`.
    private func setListWidth(_ width: CGFloat) {
        guard let panes else { return }
        let leading = panes.list.convert(panes.list.bounds, to: panes.split).minX
        panes.split.setPosition(leading + width, ofDividerAt: 1)
        panes.split.window?.layoutIfNeeded()
    }
}

extension StrandsCoordinator: ListLanesDelegate {
    func lanesNeedRoom(_ lanes: ListLanes) -> Bool {
        switch room(for: lanes) {
        case .fits:
            return true
        case .unavailable:
            return false
        case .borrow(let width):
            guard let before = panes?.list.frame.width else { return false }
            setListWidth(before + width)
            // Kept only once the list widened, so joining never moves a
            // divider it didn't move.
            if let after = panes?.list.frame.width, after > before { borrowed = (before, after) }
            return true
        }
    }

    func lanes(_ lanes: ListLanes, wanted: Bool) {
        defaults.set(wanted, forKey: Self.wantedKey)
    }

    /// The reader takes its width back, unless the panes were resized
    /// since it lent it.
    func lanesDidJoin(_ lanes: ListLanes) {
        guard let borrowed else { return }
        self.borrowed = nil
        guard let width = panes?.list.frame.width, abs(width - borrowed.after) < 1 else { return }
        setListWidth(borrowed.before)
    }

    func lanes(_ lanes: ListLanes, openInboxOf accountId: String) {
        guard let entry = sidebar.inboxEntryID(accountId: accountId) else { return NSSound.beep() }
        choose(entry)
    }
}
