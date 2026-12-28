// The message list's table: AppKit's own, except that an arrow pressed
// with nothing selected may continue from where a selection left
// (spec/08 "Keyboard filing": "Afterwards"), Return opens the selected
// message, and Space pages the reader (spec/08 "Message window"). With
// Separate Accounts each row's cell sits in its account's lane: the lane
// alone takes the row's clicks, Left and Right change lanes, a pinch
// separates or joins, and each lane's spine runs under its rows.

import AppKit
import Carbon.HIToolbox

final class MessageTableView: NSTableView {
    enum Step {
        case previous
        case next
    }

    /// What Return and Space ask of the list's window.
    enum Command: Equatable {
        case open
        case page(ReaderPage)
    }

    /// Offered a plain Up or Down while nothing is selected; true when
    /// it was handled.
    var resumeSelection: (@MainActor (Step) -> Bool)?

    /// Offered Return, Enter, Space and ⇧Space; true when handled.
    var perform: (@MainActor (Command) -> Bool)?

    /// Separate Accounts (spec/08): where a row's cell goes, given where
    /// it goes in one list; nil while the row is in one list.
    var laneFrame: (@MainActor (Int, NSRect) -> NSRect?)?

    /// Offered a plain Left (-1) or Right (+1); true when handled.
    var laneStep: (@MainActor (Int) -> Bool)?

    /// Offered every pinch; true when the lanes took it.
    var pinch: (@MainActor (NSEvent) -> Bool)?

    /// One lane's spine: where it runs and its colors in each appearance.
    struct Spine: Equatable {
        var x: CGFloat
        var colors: (light: NSColor, dark: NSColor)

        static func == (lhs: Spine, rhs: Spine) -> Bool {
            lhs.x == rhs.x && lhs.colors.light == rhs.colors.light && lhs.colors.dark == rhs.colors.dark
        }
    }

    var spines: [Spine] = [] {
        didSet { if spines != oldValue { showSpines() } }
    }

    var spineOpacity: CGFloat = 0 {
        didSet { if spineOpacity != oldValue { showSpines() } }
    }

    /// The spines run under the rows, drawn by each row view across the
    /// list's width: a layer-backed table leaves its background to its
    /// clip view, so it never draws them itself.
    private func showSpines() {
        enumerateAvailableRowViews { rowView, _ in showSpines(in: rowView) }
    }

    /// Give a row view the spines, as it is added or they change.
    func showSpines(in rowView: NSTableRowView) {
        (rowView as? HoverRowView)?.spines = (spines, spineOpacity)
    }

    private static let commandModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    override func keyDown(with event: NSEvent) {
        if selectedRowIndexes.isEmpty, let step = Self.step(event), resumeSelection?(step) == true {
            return
        }
        if let lane = Self.laneStep(event), laneStep?(lane) == true {
            return
        }
        if let command = Self.command(event), perform?(command) == true {
            return
        }
        super.keyDown(with: event)
    }

    /// Return or keypad Enter opens, Space pages down and ⇧Space up;
    /// with ⌘, ⌥ or ⌃ held they are left to the menus.
    static func command(_ event: NSEvent) -> Command? {
        let held = event.modifierFlags.intersection(commandModifiers)
        guard held.isDisjoint(with: [.command, .option, .control]) else { return nil }
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            return held.isEmpty ? .open : nil
        case kVK_Space:
            return .page(held.contains(.shift) ? .up : .down)
        default:
            return nil
        }
    }

    private static func laneStep(_ event: NSEvent) -> Int? {
        guard event.modifierFlags.isDisjoint(with: commandModifiers) else { return nil }
        switch Int(event.keyCode) {
        case kVK_LeftArrow: return -1
        case kVK_RightArrow: return 1
        default: return nil
        }
    }

    /// Where a row's cell goes in one list, whatever its lane.
    func baseFrameOfCell(row: Int) -> NSRect {
        super.frameOfCell(atColumn: 0, row: row)
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let base = super.frameOfCell(atColumn: column, row: row)
        return laneFrame?(row, base) ?? base
    }

    /// Whether `event` lands in a row but beside its lane.
    private func besideLane(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        guard row >= 0, let lane = laneFrame?(row, super.frameOfCell(atColumn: 0, row: row)) else {
            return false
        }
        return point.x < lane.minX || point.x >= lane.maxX
    }

    /// A click beside a row's lane acts as one below the last row: it
    /// takes the keyboard and clears the selection, and starts no drag.
    override func mouseDown(with event: NSEvent) {
        guard besideLane(event) else { return super.mouseDown(with: event) }
        window?.makeFirstResponder(self)
        deselectAll(nil)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        besideLane(event) ? nil : super.menu(for: event)
    }

    override func magnify(with event: NSEvent) {
        if pinch?(event) == true { return }
        super.magnify(with: event)
    }

    private static func step(_ event: NSEvent) -> Step? {
        guard event.modifierFlags.isDisjoint(with: commandModifiers) else { return nil }
        switch Int(event.keyCode) {
        case kVK_UpArrow: return .previous
        case kVK_DownArrow: return .next
        default: return nil
        }
    }
}
