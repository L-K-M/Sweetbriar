// Separate Accounts on one list (spec/08 "Message list"): its lanes'
// accounts, where each row is on its way into its lane, and the header
// and spines that go with them. `AppKitPrototypeList` owns one and the
// table asks it where each row's cell goes; the window's
// `StrandsCoordinator` makes room for lanes and keeps the user's choice.

import AppKit
import SweetbriarBridge

/// What the lanes ask of the window.
@MainActor
protocol ListLanesDelegate: AnyObject {
    /// At the user's word, before lanes show: make room for them. False
    /// when there is none.
    func lanesNeedRoom(_ lanes: ListLanes) -> Bool
    /// The user separated (true) or joined (false) the lanes.
    func lanes(_ lanes: ListLanes, wanted: Bool)
    /// The rows came back to one list.
    func lanesDidJoin(_ lanes: ListLanes)
    /// A lane's chip was clicked.
    func lanes(_ lanes: ListLanes, openInboxOf accountId: String)
}

@MainActor
final class ListLanes {
    weak var delegate: ListLanesDelegate?
    /// The lanes' accounts in lane order; empty where the list has none.
    private(set) var accounts: [Strands.Account] = []
    /// Whether the user wants lanes here. They show while they fit.
    private(set) var wanted = false
    private(set) var motion: Strands.Motion = .still(0)
    /// The moment the rows were last placed for.
    private(set) var placedAt: CFTimeInterval = 0

    /// Seams for tests: the clock, the system's motion and contrast, and
    /// its scrollers.
    var now: () -> CFTimeInterval = CACurrentMediaTime
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var increaseContrast: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    var scrollerStyle: () -> NSScroller.Style = { NSScroller.preferredScrollerStyle }
    /// What VoiceOver was last told, for tests.
    private(set) var lastAnnouncement: String?

    private weak var table: MessageTableView?
    private let header: StrandsHeaderView
    /// The account of a loaded row.
    private let rowAccount: (Int) -> String?
    /// Frames the header and the scroll view again.
    private let relayout: () -> Void
    /// Where a slide that no pinch began starts.
    private let slideOrigin: () -> Int
    private let appearance: () -> Appearance?
    /// The width the lanes share as the list's last layout had it: the
    /// list's, less `chrome`; nil before one.
    private(set) var room: CGFloat?
    /// The pinch under way: which way it would go, how far it went, from
    /// which row, and whether the window made room for it.
    private var gesture: (separating: Bool, magnification: CGFloat, origin: Int, roomed: Bool)?
    private var link: CADisplayLink?

    init(
        table: MessageTableView, header: StrandsHeaderView, rowAccount: @escaping (Int) -> String?,
        relayout: @escaping () -> Void, slideOrigin: @escaping () -> Int,
        appearance: @escaping () -> Appearance?
    ) {
        self.table = table
        self.header = header
        self.rowAccount = rowAccount
        self.relayout = relayout
        self.slideOrigin = slideOrigin
        self.appearance = appearance
        header.onOpen = { [weak self] accountId in
            guard let self else { return }
            delegate?.lanes(self, openInboxOf: accountId)
        }
        table.laneFrame = { [weak self] row, base in self?.laneFrame(row: row, base: base) }
        table.pinch = { [weak self] event in self?.magnify(event) ?? false }
    }

    // MARK: State

    /// Whether lanes show, or will once the rows are in them.
    var isSeparated: Bool { motion.resting == 1 }

    /// Whether any row is in a lane, or on its way.
    var isActive: Bool { isSeparated || motion.isMoving || gesture != nil }

    /// Whether this list has lanes to offer: two to four accounts.
    var hasLanes: Bool { Strands.accountRange.contains(accounts.count) }

    /// How tall the header is now.
    var headerHeight: CGFloat {
        (Strands.headerHeight * motion.overall(at: placedAt)).rounded()
    }

    /// The list's lanes, and whether they are wanted: the state at once,
    /// with no motion, as a list opens.
    func configure(accounts: [Strands.Account], wanted: Bool) {
        self.accounts = accounts
        self.wanted = wanted
        gesture = nil
        stopLink()
        motion = .still(fitsNow ? 1 : 0)
        place()
    }

    /// The sidebar named the accounts again. Lanes that no longer fit
    /// join, wanted lanes that fit again separate, and lanes that changed
    /// show at once.
    func update(accounts: [Strands.Account]) {
        guard accounts != self.accounts else { return }
        self.accounts = accounts
        if isSeparated != fitsNow {
            slide(to: fitsNow ? 1 : 0, origin: slideOrigin())
        } else {
            place()
            // The rows didn't move, but their lanes did.
            updateHover()
        }
    }

    /// The user's word, View → Separate Accounts: separate or join.
    /// False when the lanes can't show.
    @discardableResult
    func request(separate: Bool) -> Bool {
        guard separate else {
            wanted = false
            delegate?.lanes(self, wanted: false)
            if isSeparated { slide(to: 0, origin: slideOrigin()) }
            return true
        }
        // Making room lays the list out again, wider.
        guard hasLanes, delegate?.lanesNeedRoom(self) ?? true,
            Strands.fits(accounts: accounts.count, width: room ?? 0)
        else { return false }
        wanted = true
        delegate?.lanes(self, wanted: true)
        if !isSeparated { slide(to: 1, origin: slideOrigin()) }
        return true
    }

    /// The list's width, or the scroller style, changed: lanes join
    /// below their width and separate again once it fits.
    func listDidResize(width: CGFloat) {
        let room = width - chrome
        guard room != self.room else { return }
        let first = self.room == nil
        self.room = room
        guard gesture == nil else { return }
        // A list's first layout shows it as it opens, without motion.
        if first {
            motion = .still(fitsNow ? 1 : 0)
            place()
        } else if isSeparated != fitsNow {
            slide(to: fitsNow ? 1 : 0, origin: slideOrigin())
        } else {
            place()
        }
    }

    /// The appearance changed: the chips and spines take its colors.
    func appearanceDidChange() {
        place()
    }

    private var fitsNow: Bool {
        wanted && Strands.fits(accounts: accounts.count, width: room ?? 0)
    }

    /// What of the list's width the lanes don't get: the cells' insets,
    /// and a legacy scroller's width even while it hides, so lanes don't
    /// come and go as rows load.
    var chrome: CGFloat {
        let scroller =
            scrollerStyle() == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        return (table?.intercellSpacing.width ?? 0) + scroller
    }

    // MARK: Geometry

    /// The lane of a loaded row whose account has one.
    func lane(ofRow row: Int) -> Int? {
        guard let account = rowAccount(row) else { return nil }
        return accounts.firstIndex { sameStoredID($0.id, account) }
    }

    /// How far a row is into its lane now; 0 for a row with none.
    func progress(ofRow row: Int) -> CGFloat {
        lane(ofRow: row) == nil ? 0 : motion.progress(ofRow: row, at: placedAt)
    }

    /// Where a row's cell goes, given where it goes in one list; nil
    /// while the row is in one list.
    func laneFrame(row: Int, base: NSRect) -> NSRect? {
        guard let lane = lane(ofRow: row) else { return nil }
        let progress = motion.progress(ofRow: row, at: placedAt)
        guard progress > 0 else { return nil }
        let whole = Strands.Span(x: base.minX, width: base.width)
        let span = whole.toward(Strands.lanes(count: accounts.count, across: whole)[lane], progress)
        return NSRect(x: span.x, y: base.minY, width: span.width, height: base.height)
    }

    /// The lanes across the table, as one list's cells span it.
    private var laneSpans: [Strands.Span] {
        guard let table else { return [] }
        let base = table.numberOfRows > 0 ? table.baseFrameOfCell(row: 0) : table.rect(ofColumn: 0)
        return Strands.lanes(count: accounts.count, across: Strands.Span(x: base.minX, width: base.width))
    }

    // MARK: Placing

    /// Put every row on screen, the header and the spines where `motion`
    /// has them now.
    func place() {
        place(at: now())
    }

    private func place(at time: CFTimeInterval) {
        placedAt = time
        guard let table else { return }
        table.enumerateAvailableRowViews { rowView, row in
            self.place(rowView, row: row)
        }
        let overall = hasLanes ? motion.overall(at: time) : 0
        let spans = hasLanes ? laneSpans : []
        let look = appearance()
        table.spines = zip(accounts, spans).map { account, span in
            MessageTableView.Spine(x: Strands.spineX(lane: span), colors: Self.colors(of: account.id, in: look))
        }
        table.spineOpacity = overall * Strands.spineOpacity(increaseContrast: increaseContrast())
        header.show(hasLanes ? accounts : [], lanes: spans, appearance: look)
        header.alphaValue = overall
        header.isHidden = overall == 0
        relayout()
    }

    /// Put one row where `motion` has it: its cell in its lane, the row
    /// view's selection and hover with it.
    func place(_ rowView: NSTableRowView, row: Int) {
        guard let table else { return }
        let base = table.baseFrameOfCell(row: row)
        let lane = laneFrame(row: row, base: base)
        let frame = rowView.convert(lane ?? base, from: table)
        if let hover = rowView as? HoverRowView {
            let span = lane == nil ? nil : Strands.Span(x: frame.minX, width: frame.width)
            if hover.lane != span {
                hover.lane = span
                // A row that takes a lane at rest, as when its page lands,
                // answers over it at once; moving rows do once they stop.
                if !motion.isMoving { hover.updateTrackingAreas() }
            }
        }
        guard let cell = rowView.view(atColumn: 0) as? MessageRowCellView else { return }
        // Progress first, so a moved cell lays out once.
        cell.laneProgress = progress(ofRow: row)
        if cell.frame != frame { cell.frame = frame }
    }

    /// The marker colors of an account's spine, light and dark.
    private static func colors(of accountId: String, in look: Appearance?) -> (light: NSColor, dark: NSColor) {
        if let tokens = look?.accounts.first(where: { sameStoredID($0.accountId, accountId) })?.tokens {
            return (appearanceColor(tokens.light.markerSrgb), appearanceColor(tokens.dark.markerSrgb))
        }
        let color = AppKitPrototypeList.accountColor(at: MessageRowFormatter.accountColorIndex(for: accountId))
        return (color, color)
    }

    // MARK: Motion

    /// Separate or join, telling VoiceOver where the rows go.
    private func slide(to target: CGFloat, origin: Int) {
        announce(target == 1 ? Strands.separated(accounts.map(\.name)) : Strands.joined)
        move(to: target, origin: origin)
    }

    /// Slide every row to `target`, row `origin` first, or under Reduce
    /// Motion cross-fade to the rows at rest. Rows already there, as
    /// after a pinch that never moved them, only settle.
    private func move(to target: CGFloat, origin: Int) {
        let time = now()
        let from = motion.settled(at: time)
        let arrived = from.rests(at: target)
        guard !arrived, !reduceMotion() else {
            stopLink()
            if !arrived, let layer = table?.enclosingScrollView?.superview?.layer {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = Strands.Timing.dissolve
                layer.add(fade, forKey: "strands")
            }
            motion = .still(target)
            place(at: time)
            finished()
            return
        }
        motion = .slide(from: from, to: target, start: time, origin: origin)
        startLink()
        place(at: time)
    }

    /// One frame: place the rows, and stop once all of them arrived.
    func step() {
        let time = now()
        let settled = motion.settled(at: time)
        let arrived = settled != motion
        if arrived {
            motion = settled
            stopLink()
        }
        place(at: time)
        if arrived { finished() }
    }

    private func finished() {
        updateHover()
        if motion.resting == 0 { delegate?.lanesDidJoin(self) }
    }

    /// Each row answers the pointer over its lane, once rows stop
    /// moving.
    private func updateHover() {
        table?.enumerateAvailableRowViews { rowView, _ in rowView.updateTrackingAreas() }
    }

    /// The list is going: rows on their way arrive at once, so a join
    /// still gives the reader back the width it lent.
    func settle() {
        guard motion.isMoving || gesture != nil else { return }
        gesture = nil
        stopLink()
        motion = .still(motion.resting)
        place()
        finished()
    }

    private func startLink() {
        guard link == nil, let table else { return }
        let link = table.displayLink(target: LinkTarget(self), selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    private func announce(_ text: String) {
        lastAnnouncement = text
        guard let element = table?.window ?? NSApp.mainWindow else { return }
        NSAccessibility.post(
            element: element, notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
    }

    // MARK: Pinch

    /// A pinch over the list (spec/08): out separates, in joins, the
    /// rows following the fingers. True when the lanes took the event.
    func magnify(_ event: NSEvent) -> Bool {
        guard let table else { return false }
        return pinch(
            event.phase, magnification: event.magnification,
            at: table.convert(event.locationInWindow, from: nil))
    }

    /// One step of a pinch: its phase, how much it magnified since the
    /// last, and where it is in the table.
    func pinch(_ phase: NSEvent.Phase, magnification: CGFloat, at point: NSPoint) -> Bool {
        guard let table else { return false }
        switch phase {
        case .began:
            guard hasLanes else { return false }
            stopLink()
            motion = .still(motion.resting)
            let row = table.row(at: point)
            // Which way waits for the fingers: a pinch in over one list,
            // or out over lanes, asks for nothing.
            gesture = (!isSeparated, 0, row >= 0 ? row : slideOrigin(), false)
            return true
        case .changed:
            guard var pinch = gesture else { return false }
            pinch.magnification += magnification
            // The first move toward lanes makes room for them. The gesture
            // stays set meanwhile: the room made widens the list, and a
            // wanted list must not separate by itself under the fingers.
            if pinch.separating, !pinch.roomed, pinch.magnification > 0 {
                guard delegate?.lanesNeedRoom(self) ?? true,
                    Strands.fits(accounts: accounts.count, width: room ?? 0)
                else {
                    // The rows settle where the pinch found them, and a
                    // join it interrupted finishes.
                    gesture = nil
                    motion = .still(motion.resting)
                    place()
                    finished()
                    NSSound.beep()
                    return true
                }
                pinch.roomed = true
            }
            gesture = pinch
            guard !reduceMotion() else { return true }
            let way = Strands.pinchWay(magnification: pinch.magnification, separating: pinch.separating)
            motion = .pinch(way: way, to: pinch.separating ? 1 : 0, origin: pinch.origin)
            place()
            return true
        case .ended, .cancelled:
            guard let pinch = gesture else { return false }
            gesture = nil
            let way = Strands.pinchWay(magnification: pinch.magnification, separating: pinch.separating)
            let commits = phase == .ended && way >= Strands.springBack
            let to: CGFloat = pinch.separating == commits ? 1 : 0
            if commits {
                wanted = pinch.separating
                delegate?.lanes(self, wanted: wanted)
                slide(to: to, origin: pinch.origin)
            } else {
                // Springing back says nothing: nothing changed.
                move(to: to, origin: pinch.origin)
            }
            return true
        default:
            return false
        }
    }
}

/// The display link's target: it holds the lanes weakly, so a list that
/// goes while its rows slide doesn't stay alive for the link.
@MainActor
private final class LinkTarget: NSObject {
    private weak var lanes: ListLanes?

    init(_ lanes: ListLanes) {
        self.lanes = lanes
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let lanes else { return link.invalidate() }
        lanes.step()
    }
}
