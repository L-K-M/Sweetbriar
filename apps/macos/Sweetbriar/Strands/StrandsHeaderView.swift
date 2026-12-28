// The lanes' header (spec/08 "Separate Accounts"): over each lane, its
// account's chip. Clicking a chip opens that account's Inbox.

import AppKit
import SwiftUI
import SweetbriarBridge

final class StrandsHeaderView: NSView {
    /// A chip was clicked: open that account's Inbox.
    var onOpen: ((String) -> Void)?

    /// A chip's inset from its lane's edges, and its height.
    private static let inset: CGFloat = 8
    private static let chipHeight: CGFloat = 22

    private var chips: [NSHostingView<LaneChip>] = []
    private var shown: [Strands.Account] = []
    private var shownAppearance: Appearance?

    /// The chips' accounts, for tests.
    var chipAccounts: [String] { shown.map(\.id) }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Account lanes")
        setAccessibilityIdentifier("laneHeader")
    }

    required init?(coder: NSCoder) {
        fatalError("StrandsHeaderView is built in code")
    }

    /// A chip over each lane. Chips are made again only when the
    /// accounts or their colors change; otherwise they just move.
    func show(_ accounts: [Strands.Account], lanes: [Strands.Span], appearance: Appearance?) {
        if accounts != shown || appearance != shownAppearance {
            chips.forEach { $0.removeFromSuperview() }
            chips = accounts.map { account in
                let chip = NSHostingView(
                    rootView: LaneChip(account: account, appearance: appearance) { [weak self] in
                        self?.onOpen?(account.id)
                    })
                addSubview(chip)
                return chip
            }
            shown = accounts
            shownAppearance = appearance
        }
        for (chip, lane) in zip(chips, lanes) {
            let frame = NSRect(
                x: lane.x + Self.inset, y: ((Strands.headerHeight - Self.chipHeight) / 2).rounded(),
                width: max(0, lane.width - 2 * Self.inset), height: Self.chipHeight)
            if chip.frame != frame { chip.frame = frame }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }
}

/// A lane's chip: the account chip, as a button that opens its Inbox.
struct LaneChip: View {
    let account: Strands.Account
    let appearance: Appearance?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            AccountChip(label: account.name, accountId: account.id, appearance: appearance, truncates: true)
        }
        .buttonStyle(.plain)
        .help("Show the Inbox of \(account.name)")
        .accessibilityHint("Shows the account's Inbox.")
        .accessibilityIdentifier("laneChip")
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}
