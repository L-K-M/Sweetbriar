#if canImport(Sweetbriar)
@testable import Sweetbriar
#endif
import AppKit
import SwiftUI
import SweetbriarBridge
import Testing

@Suite("List appearance")
@MainActor
struct ListAppearanceTests {
    private let account = AccountAppearance(
        accountId: "one", colorSrgb: "#ff0000",
        tokens: AppearanceTokens(
            light: AppearanceVariant(markerSrgb: "#ff0000", stripSrgb: "#ffffff", foregroundSrgb: "#000000", outlineSrgb: "#000000", washTopSrgb: "#eef2f6", washBottomSrgb: "#fafbfc", markerInkSrgb: "#ffffff"),
            dark: AppearanceVariant(markerSrgb: "#00ff00", stripSrgb: "#000000", foregroundSrgb: "#ffffff", outlineSrgb: "#ffffff", washTopSrgb: "#eef2f6", washBottomSrgb: "#fafbfc", markerInkSrgb: "#ffffff")
        ), symbol: nil, monogram: "W", collides: true, assignment: .custom, revision: 0
    )

    private var content: MessageRowContent {
        MessageRowFormatter().present(sender: "Sender", subject: "Subject", snippet: "Snippet",
                                      dateMilliseconds: 0, unread: false, flagged: false,
                                      hasAttachments: false, tags: [], accountID: "one")
    }

    @Test func mixedAccountWindowsShowMarkersAndMailboxesStayPlain() {
        #expect(WindowSpec.flagged.showsAccountMarker)
        #expect(WindowSpec.unified(.inbox).showsAccountMarker)
        #expect(WindowSpec.thread(1).showsAccountMarker)
        #expect(!WindowSpec.mailbox(1).showsAccountMarker)
    }

    /// The reserved date width fits the label, not just its glyphs: an
    /// `NSTextField` label insets its text by a few points, so a field
    /// sized to the string's own width truncated every date ("14:…" for
    /// 14:00, "30 N…" for 30 Nov). AppKit's expansion frame, the one its
    /// expansion tooltips use, is empty exactly when the text fits.
    /// Twelve- and 24-hour times, day-month in either order and numeric
    /// dates must all draw whole.
    @Test func theTrailingDateDrawsWithoutTruncation() throws {
        for date in ["14:00", "2:34 PM", "30 Nov", "Nov 30", "26.11.2024", "11/26/2024", "Yesterday", "Wed"] {
            var row = content
            row.date = date
            let cell = MessageRowCellView(showsAccountMarker: false)
            cell.frame = NSRect(x: 0, y: 0, width: 320, height: 56)
            cell.configure(content: row, account: nil, accountLabel: nil, usesAppearance: false)
            cell.layoutSubtreeIfNeeded()
            let field = try #require(
                cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == date })
            let expansion = try #require(field.cell).expansionFrame(withFrame: field.bounds, in: field)
            #expect(expansion == .zero, "\(date) needs \(expansion.width) pt, has \(field.frame.width)")
            // The column stays as narrow as before for short dates.
            #expect(field.frame.width <= 84, "\(date)")
        }
    }

    /// Every line has the height its font needs, inside the row: the
    /// snippet's descenders were cut off by the row's edge.
    @Test func everyLineOfARowDrawsWhole() throws {
        var row = content
        (row.sender, row.subject, row.snippet) = ("Sender gjpqy", "Subject gjpqy", "Snippet gjpqy")
        let cell = MessageRowCellView(showsAccountMarker: false)
        // The table leaves its intercell spacing out of the row's pitch.
        cell.frame = NSRect(
            x: 0, y: 0, width: 320,
            height: MessageRowMetrics.pitch - NSTableView().intercellSpacing.height)
        cell.configure(content: row, account: nil, accountLabel: nil, usesAppearance: false)
        cell.layoutSubtreeIfNeeded()
        var end: CGFloat = 0
        for text in [row.sender, row.subject, row.snippet] {
            let field = try #require(
                cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == text })
            let needed = try #require(field.cell).cellSize.height
            #expect(field.frame.height >= needed, "\(text) needs \(needed) pt")
            #expect(field.frame.minY >= end, "\(text) overlaps the line above")
            end = field.frame.maxY
        }
        #expect(end < cell.bounds.maxY)
    }

    /// The dot has a column of its own, so the text of every row starts
    /// at one edge and a message keeps its place when it is read.
    @Test(arguments: [true, false]) func readingAMessageMovesNoText(marker: Bool) throws {
        func edges(unread: Bool) -> [CGFloat] {
            var row = content
            (row.sender, row.subject, row.snippet) = ("Sender", "Subject", "Snippet")
            row.unread = unread
            let cell = MessageRowCellView(showsAccountMarker: marker)
            cell.frame = NSRect(x: 0, y: 0, width: 320, height: MessageRowMetrics.pitch)
            cell.configure(content: row, account: nil, accountLabel: nil, usesAppearance: false)
            cell.layoutSubtreeIfNeeded()
            return cell.subviews.compactMap { $0 as? NSTextField }
                .filter { [row.sender, row.subject, row.snippet].contains($0.stringValue) }
                .map(\.frame.minX)
        }
        let read = edges(unread: false)
        #expect(read.count == 3 && Set(read).count == 1, "\(read)")
        #expect(edges(unread: true) == read)
    }

    /// A day or time-zone change re-labels the visible rows: a date
    /// shown as a time while it was today becomes a day-and-month after
    /// midnight (spec/08 "Message list").
    @Test func aCalendarChangeReformatsTheVisibleDates() async throws {
        let dayOne = Date(timeIntervalSince1970: 1_700_000_000)
        let dayTwo = dayOne.addingTimeInterval(24 * 60 * 60)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let formatter = MessageRowFormatter(currentCalendar: { calendar })
        formatter.now = { dayOne }
        let model = ListWindowModel(
            source: OneRowSource(sortDate: Int64(dayOne.timeIntervalSince1970 * 1000)),
            spec: .debugSynthetic, clock: ImmediateClock())
        let list = AppKitPrototypeList(model: model, formatter: formatter)
        try await model.open()
        for _ in 0..<200 where model.row(at: 0) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        defer { window.close() }
        list.layoutSubtreeIfNeeded()
        let table = try #require((list.listView as? NSScrollView)?.documentView as? NSTableView)
        table.reloadData()
        list.layoutSubtreeIfNeeded()
        let first = try #require(
            table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? MessageRowCellView)
        first.layoutSubtreeIfNeeded()
        let before = try #require(dateText(in: first))
        func shownDate() -> String? {
            let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? MessageRowCellView
            cell?.layoutSubtreeIfNeeded()
            return cell.flatMap(dateText(in:))
        }

        formatter.now = { dayTwo }
        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        for _ in 0..<200 where shownDate() == before {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(shownDate() == "Yesterday")

        formatter.now = { dayOne }
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 7_200))
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        for _ in 0..<200 where shownDate() == "Yesterday" {
            try await Task.sleep(for: .milliseconds(10))
        }
        let localTime = DateFormatter()
        localTime.timeZone = calendar.timeZone
        localTime.setLocalizedDateFormatFromTemplate("jmm")
        #expect(shownDate() == localTime.string(from: dayOne))
    }

    @Test func theDateColumnGrowsBeforeItReachesItsCap() {
        let font = NSFont.systemFont(ofSize: 12)
        let time = MessageRowCellView.dateColumnWidth(for: "12:34", font: font)
        let dayAndMonth = MessageRowCellView.dateColumnWidth(for: "26 Nov", font: font)
        let fullDate = MessageRowCellView.dateColumnWidth(for: "2024-11-26", font: font)
        #expect(time <= dayAndMonth)
        #expect(dayAndMonth < fullDate)
        #expect(fullDate <= 84)
    }

    @Test func swipeActionsOfferTheContextMenuCommandsForTheClickTarget() async throws {
        let model = ListWindowModel(
            source: OneRowSource(), spec: .debugSynthetic, clock: ImmediateClock())
        let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter())
        var targets: Set<Int64> = []
        list.contextActions = { ids in
            targets = ids
            func item(
                _ id: NSUserInterfaceItemIdentifier, _ title: String, enabled: Bool = true
            ) -> MessageContextAction {
                MessageContextAction(title: title, identifier: id, enabled: enabled) {}
            }
            return [
                item(MainMenuBuilder.ItemID.toggleRead, "Mark as Read"),
                item(MainMenuBuilder.ItemID.toggleStar, "Star", enabled: false),
                item(MainMenuBuilder.ItemID.archive, "Archive"),
                item(MainMenuBuilder.ItemID.trash, "Move to Trash"),
                item(MainMenuBuilder.ItemID.move, "Move to…"),
            ]
        }
        try await model.open()
        for _ in 0..<200 where model.row(at: 0) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let table = try #require(
            (list.listView as? NSScrollView)?.documentView as? NSTableView)

        let trailing = list.tableView(table, rowActionsForRow: 0, edge: .trailing)
        #expect(trailing.map(\.title) == ["Archive", "Move to Trash"])
        #expect(trailing.last?.style == .destructive)

        let leading = list.tableView(table, rowActionsForRow: 0, edge: .leading)
        #expect(leading.map(\.title) == ["Mark as Read"])
        #expect(targets == [1])
    }

    /// The list registers the clip view's bounds and frame observers for
    /// itself and is rebuilt on every mailbox choice; its `deinit` removes
    /// them, so a notification posted after the list is gone finds no
    /// dangling observer (selector-based observers are not zero-weak).
    @Test func aDeallocatedListLeavesNoClipViewObservers() {
        var clip: NSView?
        weak var weakList: AppKitPrototypeList?
        autoreleasepool {
            let model = ListWindowModel(
                source: OneRowSource(), spec: .debugSynthetic, clock: ImmediateClock())
            let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter())
            weakList = list
            clip = (list.listView as? NSScrollView)?.contentView
        }
        #expect(weakList == nil)
        #expect(clip != nil)
        // Would message a zombie without the deinit's removeObserver.
        NotificationCenter.default.post(
            name: NSView.boundsDidChangeNotification, object: clip)
        NotificationCenter.default.post(
            name: NSView.frameDidChangeNotification, object: clip)
    }

    /// The appearance subscription answers after a window's list has
    /// opened, so the first cells a mixed-account window makes are
    /// configured without an account. A later reuse of the same cell
    /// has to bring the rail and the monogram back (spec/08 "Rows").
    @Test func aReusedCellBringsItsAccountMarkerBack() {
        let cell = MessageRowCellView(showsAccountMarker: true)
        cell.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
        cell.configure(content: content, account: nil, accountLabel: nil, usesAppearance: true)
        #expect(!cell.showsMarker)
        cell.configure(content: content, account: sampleAccount,
                       accountLabel: "1 · Work", usesAppearance: true)
        #expect(cell.showsMarker)
        // A single-account window never shows the marker at all.
        let plain = MessageRowCellView(showsAccountMarker: false)
        plain.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
        plain.configure(content: content, account: sampleAccount,
                        accountLabel: "Work", usesAppearance: true)
        #expect(!plain.showsMarker)
    }

    /// A row answers the pointer: the hover fill shows while the
    /// pointer is over an unselected row, and the selection's own
    /// highlight replaces it rather than stacking on top.
    @Test func theHoverFillYieldsToTheSelection() {
        #expect(HoverRowView.hoverAlpha(hovering: true, selected: false) == 1)
        #expect(HoverRowView.hoverAlpha(hovering: false, selected: false) == 0)
        #expect(HoverRowView.hoverAlpha(hovering: true, selected: true) == 0)
        #expect(HoverRowView.hoverAlpha(hovering: false, selected: true) == 0)
    }

    @Test func theHoverFillHonorsReduceMotion() {
        let row = HoverRowView(frame: NSRect(x: 0, y: 0, width: 300, height: 56))
        var checks = 0
        row.reduceMotion = {
            checks += 1
            return true
        }

        row.setHovering(true)
        #expect(checks == 1)
        #expect(row.hoverFill.alphaValue == 1)
        #expect(row.hoverFill.layer?.animationKeys()?.isEmpty ?? true)

        row.isSelected = true
        #expect(row.hoverFill.alphaValue == 0)
        #expect(row.hoverFill.layer?.animationKeys()?.isEmpty ?? true)

        row.isSelected = false
        row.setHovering(false)
        #expect(row.hoverFill.alphaValue == 0)
        #expect(row.hoverFill.layer?.animationKeys()?.isEmpty ?? true)
    }

    /// The paperclip and the chips are drawn, not accessibility
    /// elements, so the cell's own label is where VoiceOver hears them:
    /// after the shared label, before the account.
    @Test func theCellsLabelSaysTheAttachmentAndTheTags() {
        let row = MessageRowFormatter().present(
            sender: "Ada", subject: "Hi", snippet: "", dateMilliseconds: 0,
            unread: false, flagged: false, hasAttachments: true,
            tags: ["one", "two", "three", "four"], accountID: "one")
        let cell = MessageRowCellView(showsAccountMarker: true)
        cell.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
        cell.configure(content: row, account: account, accountLabel: "Work", usesAppearance: true)
        let label = cell.accessibilityLabel() ?? ""
        #expect(label.hasPrefix("Ada, Hi, "))
        #expect(label.hasSuffix(", attachment, tags: one, two, three, and 1 more, account Work"), "\(label)")
        #expect(label == row.rowAccessibilityLabel(account: "Work"))

        let plain = MessageRowCellView(showsAccountMarker: false)
        plain.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
        plain.configure(content: row, account: account, accountLabel: "Work", usesAppearance: true)
        #expect(plain.accessibilityLabel() == row.rowAccessibilityLabel(account: nil))
        #expect(plain.accessibilityLabel()?.hasSuffix("and 1 more") == true)
    }

    /// The fill's alpha is faint by design and stronger once Increase
    /// Contrast has taken the rest of the window's subtlety away.
    @Test func theFillAlphaAnswersIncreaseContrast() {
        #expect(HoverRowView.fillAlpha(increaseContrast: false) == 0.05)
        #expect(HoverRowView.fillAlpha(increaseContrast: true) == 0.14)
    }

    /// Selected rows use the system's selection foreground for every
    /// label, not the dark-mode label colors under a blue highlight.
    @Test func selectedRowTextUsesTheSelectionForeground() throws {
        let row = HoverRowView(frame: NSRect(x: 0, y: 0, width: 320, height: MessageRowMetrics.pitch))
        let cell = MessageRowCellView(showsAccountMarker: true)
        cell.frame = row.bounds
        cell.contrastOptions = { (false, false) }
        row.addSubview(cell)
        cell.configure(content: content, account: account, accountLabel: "Work", usesAppearance: true)
        let fields = cell.subviews.compactMap { $0 as? NSTextField }
        let sender = try #require(fields.first { $0.stringValue == content.sender })
        let subject = try #require(fields.first { $0.stringValue == content.subject })
        let snippet = try #require(fields.first { $0.stringValue == content.snippet })
        let date = try #require(fields.first { $0.stringValue == content.date })
        let accountLabel = try #require(fields.first { $0.stringValue == "Work" })

        for name: NSAppearance.Name in [
            .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
        ] {
            row.appearance = NSAppearance(named: name)
            row.isSelected = true
            row.isEmphasized = true
            let expected = try #require(
                NSColor.alternateSelectedControlTextColor.usingColorSpace(.sRGB))
            for field in [sender, subject, snippet, date, accountLabel] {
                let shown = try #require(field.textColor?.usingColorSpace(.sRGB))
                #expect(shown.redComponent == expected.redComponent, "\(name) \(field.stringValue)")
                #expect(shown.greenComponent == expected.greenComponent, "\(name) \(field.stringValue)")
                #expect(shown.blueComponent == expected.blueComponent, "\(name) \(field.stringValue)")
            }

            row.isSelected = false
            row.isEmphasized = false
            #expect(sender.textColor == .labelColor)
            #expect(subject.textColor == .labelColor)
            #expect(accountLabel.textColor == .labelColor)
            #expect(snippet.textColor == .secondaryLabelColor)
            #expect(date.textColor == .secondaryLabelColor)
        }
    }

    @Test func accessibilityRefreshUpdatesAnExistingRowWithoutReconfiguringIt() throws {
        let cell = MessageRowCellView(showsAccountMarker: true)
        cell.frame = NSRect(x: 0, y: 0, width: 300, height: MessageRowMetrics.pitch)
        cell.contrastOptions = { (false, false) }
        cell.configure(content: content, account: account, accountLabel: "Work", usesAppearance: true)
        cell.layoutSubtreeIfNeeded()
        let normal = try render(cell)

        cell.contrastOptions = { (true, false) }
        cell.accessibilityOptionsChanged()
        let increased = try render(cell)
        #expect(normal.tiffRepresentation != increased.tiffRepresentation)
    }

    @Test func theListObservesTheWorkspaceAccessibilityNotificationCenter() async throws {
        let model = ListWindowModel(
            source: OneRowSource(), spec: .debugSynthetic, clock: ImmediateClock())
        let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter())
        list.frame = NSRect(x: 0, y: 0, width: 300, height: MessageRowMetrics.pitch)
        try await model.open()
        for _ in 0..<200 where model.row(at: 0) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let table = try #require((list.listView as? NSScrollView)?.documentView as? NSTableView)
        table.reloadData()
        let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? MessageRowCellView)
        var increased = false
        cell.contrastOptions = { (increased, false) }
        cell.configure(content: content, account: account, accountLabel: "Work", usesAppearance: true)
        cell.layoutSubtreeIfNeeded()
        let normal = try render(cell)

        increased = true
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared)
        let contrasted = try render(cell)
        #expect(normal.tiffRepresentation != contrasted.tiffRepresentation)
        await model.close()
    }

    @Test func flaggedControllerShowsBothAccountsAndSurvivesAppearanceReset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = CoreConfig(dataRoot: root.appendingPathComponent("data").path,
                                cacheRoot: root.appendingPathComponent("cache").path)
        let batcher = FrameBatcher<[Setting]>(clock: ImmediateClock()) { _ in }
        let bridge = try await CoreBridge.open(config: config, snapshots: batcher)
        let sidebar = SidebarModel(source: TwoSidebarAccounts())
        await sidebar.reload()
        let source = TwoAccountAppearanceSource()
        let shared = SharedAppearance()
        let appearance = shared.model(source: source)
        let controller = MessageListViewController(bridge: bridge, sidebar: sidebar, appearance: appearance,
                                                   listSource: TwoFlaggedRows(), clock: ImmediateClock())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // These pixel assertions use the light tokens, independent of the Mac's theme.
        window.appearance = NSAppearance(named: .aqua)
        window.contentViewController = controller
        defer { window.close() }
        controller.show(.flagged)
        for _ in 0..<300 where controller.model?.row(at: 1) == nil || appearance.appearance == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.model?.row(at: 1) != nil)
        let list = try #require(controller.list)
        let scroll = try #require(list.listView as? NSScrollView)
        let table = try #require(scroll.documentView as? NSTableView)
        table.reloadData()
        controller.view.layoutSubtreeIfNeeded()
        let first = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? MessageRowCellView)
        let second = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? MessageRowCellView)
        first.layoutSubtreeIfNeeded()
        second.layoutSubtreeIfNeeded()
        #expect(first.accessibilityLabel()?.contains("account 1 · Work · account-1") == true)
        #expect(second.accessibilityLabel()?.contains("account 2 · Work · account-2") == true)
        #expect(first.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.hasPrefix("1 · Work") && !$0.isHidden })
        #expect(second.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.hasPrefix("2 · Work") && !$0.isHidden })
        try checkRail(render(first))
        try checkRail(render(second))
        #expect(try hasMonogramInk(render(first)))
        #expect(try hasMonogramInk(render(second)))
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        for _ in 0..<200 where !(await source.waiting) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await source.waiting)
        await source.removeSecondAndReset()
        for _ in 0..<200 where appearance.appearance?.generation != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(appearance.appearance?.generation == 1)
        for _ in 0..<200 {
            if let cell = table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? MessageRowCellView,
               cell.accessibilityLabel()?.contains("account ") == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let missing = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? MessageRowCellView)
        #expect(missing.accessibilityLabel()?.contains("account ") == false)
        #expect(missing.subviews[0].isHidden && missing.subviews[1].isHidden)
        #expect(table.selectedRowIndexes == IndexSet(integer: 0))
        await controller.close()
        await bridge.shutdown()
    }

    @Test func swiftUIFlaggedRowsShowMixedAccountCues() throws {
        var second = sampleAccount
        second.accountId = "account-2"
        func renderRow(_ account: AccountAppearance, label: String, spec: WindowSpec) throws -> NSBitmapImageRep {
            let host = NSHostingView(rootView: RenderedMessageRow(content: content, account: account,
                accountLabel: label, usesAppearance: true, showsAccountMarker: spec.showsAccountMarker)
                .environment(\.colorScheme, .light))
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
            host.layoutSubtreeIfNeeded()
            return try render(host)
        }
        let first = try renderRow(sampleAccount, label: "1 · Work · account-1", spec: .flagged)
        let other = try renderRow(second, label: "2 · Work · account-2", spec: .flagged)
        try checkRail(first)
        try checkRail(other)
        #expect(try hasMonogramInk(first))
        #expect(try hasMonogramInk(other))
        #expect(first.tiffRepresentation != other.tiffRepresentation)
        let single = try renderRow(sampleAccount, label: "Work", spec: .mailbox(1))
        let pixel = try #require(single.colorAt(x: 4, y: 28)?.usingColorSpace(.sRGB))
        #expect(pixel.alphaComponent < 0.1)
    }

    private func hasMonogramInk(_ bitmap: NSBitmapImageRep) throws -> Bool {
        let marker = appearanceColor(sampleAccount.tokens.light.markerSrgb)
        for y in 15..<41 {
            for x in 18..<44 {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(pixel.redComponent - marker.redComponent) < 0.15,
                   abs(pixel.greenComponent - marker.greenComponent) < 0.15,
                   abs(pixel.blueComponent - marker.blueComponent) < 0.15 { return true }
            }
        }
        return false
    }

    @Test func appKitUsesAccountTokensAndNames() throws {
        let cell = MessageRowCellView(showsAccountMarker: true)
        cell.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
        cell.configure(content: content, account: account, accountLabel: "Work · one", usesAppearance: true)
        #expect(cell.accessibilityLabel()?.contains("account Work · one") == true)
        for name: NSAppearance.Name in [.aqua, .darkAqua] {
            cell.appearance = NSAppearance(named: name)
            cell.layoutSubtreeIfNeeded()
            let bitmap = try render(cell)
            let pixel = try #require(bitmap.colorAt(x: 4, y: 28)?.usingColorSpace(.sRGB))
            #expect(name == .aqua ? pixel.redComponent > 0.8 : pixel.greenComponent > 0.8)
        }
        var updated = account
        updated.monogram = "N"
        updated.tokens.light.markerSrgb = "#0000ff"
        cell.appearance = NSAppearance(named: .aqua)
        cell.configure(content: content, account: updated, accountLabel: "New", usesAppearance: true)
        let pixel = try #require(render(cell).colorAt(x: 4, y: 28)?.usingColorSpace(.sRGB))
        #expect(pixel.blueComponent > 0.8)
        #expect(cell.accessibilityLabel()?.contains("account New") == true)
    }

    @Test func swiftUIUsesLightAndDarkTokens() throws {
        for scheme: ColorScheme in [.light, .dark] {
            let view = NSHostingView(rootView: RenderedMessageRow(content: content, account: account,
                accountLabel: "Work", usesAppearance: true).environment(\.colorScheme, scheme))
            view.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
            view.layoutSubtreeIfNeeded()
            let bitmap = try render(view)
            let pixel = try #require(bitmap.colorAt(x: 4, y: 28)?.usingColorSpace(.sRGB))
            #expect(scheme == .light ? pixel.redComponent > 0.8 : pixel.greenComponent > 0.8)
        }
    }

    @Test func coreTokensContrastOnSelectedSurfaces() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = CoreConfig(dataRoot: root.appendingPathComponent("data").path,
                                cacheRoot: root.appendingPathComponent("cache").path)
        let batcher = FrameBatcher<[Setting]>(clock: ImmediateClock()) { _ in }
        let bridge = try await CoreBridge.open(config: config, snapshots: batcher)
        do {
            var current = try #require(try await bridge.appearance().accounts.first)
            let colors: [AccountColor] = (0..<7).map { .paletteV1(slot: UInt8($0)) }
                + [.custom(colorSrgb: "#000000"), .custom(colorSrgb: "#ffffff")]
            for color in colors {
                _ = try await bridge.setAccountAppearance(
                    accountId: current.accountId, expectedRevision: current.revision,
                    change: AccountAppearanceChange(color: color, symbol: nil))
                current = try #require(try await bridge.appearance().accounts.first)
                for (name, scheme): (NSAppearance.Name, ColorScheme) in [(.aqua, .light), (.darkAqua, .dark)] {
                    for strong in [false, true] {
                        let base = SurfaceView(background: .selectedContentBackgroundColor)
                        base.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
                        base.appearance = NSAppearance(named: name)
                        let cell = MessageRowCellView(showsAccountMarker: true)
                        cell.contrastOptions = { (strong, strong) }
                        cell.frame = base.bounds
                        cell.configure(content: content, account: current, accountLabel: "Work", usesAppearance: true)
                        base.addSubview(cell)
                        base.layoutSubtreeIfNeeded()
                        try checkRail(render(base))
                        let swift = NSHostingView(rootView: RenderedMessageRow(content: content, account: current,
                            accountLabel: "Work", usesAppearance: true, contrastOverride: strong)
                            .environment(\.colorScheme, scheme)
                            .background(Color(nsColor: .selectedContentBackgroundColor)))
                        swift.frame = base.bounds
                        swift.appearance = NSAppearance(named: name)
                        swift.layoutSubtreeIfNeeded()
                        try checkRail(render(swift))
                    }
                }
            }
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }

    @Test func coreTokensContrastOnActualSelectedRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = CoreConfig(dataRoot: root.appendingPathComponent("data").path,
                                cacheRoot: root.appendingPathComponent("cache").path)
        let bridge = try await CoreBridge.open(
            config: config, snapshots: FrameBatcher<[Setting]>(clock: ImmediateClock()) { _ in })
        let initial: AccountAppearance
        do {
            initial = try #require(try await bridge.appearance().accounts.first)
        } catch {
            await bridge.shutdown()
            throw error
        }
        var current = initial
        let model = ListWindowModel(source: OneRowSource(accountID: current.accountId),
                                    spec: .debugSynthetic, clock: ImmediateClock())
        let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter(),
                                       accountLabels: [current.accountId: "Work"])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        window.orderFront(nil)
        let result: Result<Void, any Error>
        do {
            try await model.open()
            for _ in 0..<200 where model.row(at: 0) == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(model.row(at: 0) != nil)
            let scroll = try #require(list.listView as? NSScrollView)
            let table = try #require(scroll.documentView as? NSTableView)
            table.reloadData()
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            let colors: [AccountColor] = (0..<7).map { .paletteV1(slot: UInt8($0)) }
                + [.custom(colorSrgb: "#000000"), .custom(colorSrgb: "#ffffff")]
            for color in colors {
                _ = try await bridge.setAccountAppearance(
                    accountId: current.accountId, expectedRevision: current.revision,
                    change: AccountAppearanceChange(color: color, symbol: nil))
                current = try #require(try await bridge.appearance().accounts.first)
                for name: NSAppearance.Name in [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                                .accessibilityHighContrastDarkAqua] {
                    window.appearance = NSAppearance(named: name)
                    table.layoutSubtreeIfNeeded()
                    let row = try #require(table.rowView(atRow: 0, makeIfNecessary: true))
                    let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? MessageRowCellView)
                    #expect(row.isSelected && table.selectedRowIndexes == IndexSet(integer: 0))
                    for differentiate in [false, true] {
                        cell.contrastOptions = { (false, differentiate) }
                        for emphasized in [false, true] {
                            row.isEmphasized = emphasized
                            cell.configure(content: content, account: nil, usesAppearance: true)
                            row.layoutSubtreeIfNeeded()
                            row.needsDisplay = true
                            row.displayIfNeeded()
                            let nativeSelection = try renderSRGB(row)
                            cell.configure(content: content, account: current, accountLabel: "Work", usesAppearance: true)
                            row.layoutSubtreeIfNeeded()
                            row.needsDisplay = true
                            row.displayIfNeeded()
                            let selected = try renderSRGB(row)
                            let scale = CGFloat(selected.pixelsWide) / row.bounds.width
                            let x = Int(cell.convert(.zero, to: row).x * scale)
                            let y = selected.pixelsHigh / 2
                            // colorAt returns a calibrated NSColor even for an
                            // sRGB bitmap. Its components are the bitmap's sRGB
                            // bytes; converting that wrapper again mislabels them.
                            let background = try #require(selected.colorAt(x: selected.pixelsWide - 8, y: y))
                            let native = try #require(nativeSelection.colorAt(x: nativeSelection.pixelsWide - 8, y: y))
                            let outline = try #require(selected.colorAt(x: x, y: y))
                            let strip = try #require(selected.colorAt(x: x + Int(1.5 * scale), y: y))
                            let marker = try #require(selected.colorAt(x: x + Int(4.5 * scale), y: y))
                            #expect(background.alphaComponent > 0.99 && native.alphaComponent > 0.99)
                            #expect(contrast(background, native) < 1.01)
                            #expect(contrast(marker, strip) >= 3)
                            #expect(contrast(outline, strip) >= 3)
                            #expect(max(contrast(outline, background), contrast(strip, background)) >= 3)
                        }
                    }
                }
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        window.close()
        await model.close()
        await bridge.shutdown()
        if case .success = result { try FileManager.default.removeItem(at: root) }
        try result.get()
    }

    private func checkRail(_ bitmap: NSBitmapImageRep) throws {
        let edge = try #require(bitmap.colorAt(x: 0, y: 28)?.usingColorSpace(.sRGB))
        let strip = try #require(bitmap.colorAt(x: 1, y: 28)?.usingColorSpace(.sRGB))
        let marker = try #require(bitmap.colorAt(x: 4, y: 28)?.usingColorSpace(.sRGB))
        #expect(contrast(marker, strip) >= 3)
        #expect(contrast(edge, strip) >= 3)
    }

    private func contrast(_ left: NSColor, _ right: NSColor) -> CGFloat {
        func luminance(_ color: NSColor) -> CGFloat {
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }
        let a = luminance(left)
        let b = luminance(right)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// The rows look their label up by `accountId`, so the sidebar's
    /// account sections must be keyed by that same id.
    @Test func accountLabelsAreKeyedByTheRowsAccountId() async throws {
        let sidebar = SidebarModel(source: TwoSidebarAccounts())
        await sidebar.reload()
        let labels = MessageListViewController.accountLabels(for: sidebar)
        #expect(labels["account-1"]?.hasPrefix("1 · Work") == true)
        #expect(labels["account-2"]?.hasPrefix("2 · Work") == true)
        // The unified section names no account.
        #expect(labels[SidebarModel.unifiedSectionID] == nil)
    }

    /// An account with no sidebar section keeps showing its id rather
    /// than an empty account column.
    @Test func aRowWithoutASidebarSectionKeepsItsAccountId() async throws {
        let model = ListWindowModel(source: OneRowSource(accountID: "account-9"),
                                    spec: .debugSynthetic, clock: ImmediateClock())
        let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter(),
                                       accountLabels: ["account-1": "Work"])
        list.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        let window = NSWindow(contentRect: list.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        defer { window.close() }
        try await model.open()
        for _ in 0..<200 where model.row(at: 0) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.row(at: 0) != nil)
        let scroll = try #require(list.listView as? NSScrollView)
        let table = try #require(scroll.documentView as? NSTableView)
        table.reloadData()
        let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? MessageRowCellView)
        cell.layoutSubtreeIfNeeded()
        // The account column only draws when the account's appearance
        // says its monogram collides with another's, so the fallback
        // shows up in the cell rather than the accessibility label.
        #expect(cell.accessibilityLabel() != nil)
        let shown = cell.subviews.compactMap { $0 as? NSTextField }
            .first { $0.stringValue == "account-9" }
        #expect(shown != nil)
    }

    @Test func collisionLabelsAndStrongMonogramsDrawInBothBackends() throws {
        let sections = [SidebarModel.Section(id: "a", title: "Work", entries: []),
                        SidebarModel.Section(id: "b", title: "Work", entries: [])]
        #expect(MessageListViewController.accountLabel("a", sections: sections).hasPrefix("1 · "))
        #expect(MessageListViewController.accountLabel("b", sections: sections).hasPrefix("2 · "))
        let cell = MessageRowCellView(showsAccountMarker: true)
        cell.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
        cell.contrastOptions = { (false, false) }
        cell.configure(content: content, account: account, accountLabel: "Work one", usesAppearance: true)
        cell.layoutSubtreeIfNeeded()
        let one = try #require(render(cell).tiffRepresentation)
        #expect(cell.accessibilityLabel()?.contains("Work one") == true)
        cell.configure(content: content, account: account, accountLabel: "Work two", usesAppearance: true)
        let two = try #require(render(cell).tiffRepresentation)
        #expect(one != two)
        #expect(cell.accessibilityLabel()?.contains("Work two") == true)
        cell.contrastOptions = { (false, true) }
        cell.configure(content: content, account: account, accountLabel: "Work two", usesAppearance: true)
        #expect(try render(cell).tiffRepresentation != two)

        func swift(_ label: String, strong: Bool) throws -> Data {
            let view = NSHostingView(rootView: RenderedMessageRow(content: content, account: account,
                accountLabel: label, usesAppearance: true, contrastOverride: strong))
            view.frame = cell.bounds
            view.layoutSubtreeIfNeeded()
            return try #require(render(view).tiffRepresentation)
        }
        let first = try swift("Work one", strong: false)
        let second = try swift("Work two", strong: false)
        #expect(first != second)
        #expect(try swift("Work two", strong: true) != second)
    }

    @Test func accountMarkersDoNotPaintTheRowSurface() throws {
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            for background in [NSColor.textBackgroundColor, NSColor.selectedContentBackgroundColor] {
                let base = SurfaceView(background: background)
                base.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
                base.appearance = NSAppearance(named: appearance)
                let cell = MessageRowCellView(showsAccountMarker: true)
                cell.frame = base.bounds
                cell.configure(content: content, account: account, accountLabel: "Work", usesAppearance: true)
                base.addSubview(cell)
                base.layoutSubtreeIfNeeded()
                let bitmap = try render(base)
                var resolved: NSColor?
                base.effectiveAppearance.performAsCurrentDrawingAppearance {
                    resolved = background.usingColorSpace(.sRGB)
                }
                let expected = try #require(resolved)
                let actual = try #require(bitmap.colorAt(x: 295, y: 3)?.usingColorSpace(.sRGB))
                #expect(abs(actual.redComponent - expected.redComponent) < 0.03)
                #expect(abs(actual.greenComponent - expected.greenComponent) < 0.03)
                #expect(abs(actual.blueComponent - expected.blueComponent) < 0.03)
                let swift = NSHostingView(rootView: RenderedMessageRow(content: content, account: account,
                    accountLabel: "Work", usesAppearance: true)
                    .background(Color(nsColor: background)))
                swift.frame = base.bounds
                swift.appearance = NSAppearance(named: appearance)
                swift.layoutSubtreeIfNeeded()
                let swiftPixel = try #require(render(swift).colorAt(x: 295, y: 3)?.usingColorSpace(.sRGB))
                #expect(abs(swiftPixel.redComponent - expected.redComponent) < 0.03)
                #expect(abs(swiftPixel.greenComponent - expected.greenComponent) < 0.03)
                #expect(abs(swiftPixel.blueComponent - expected.blueComponent) < 0.03)
            }
        }
    }

    @Test func reusedCellUsesTheNewAccountAndHidesMissingAppearances() throws {
        let cell = MessageRowCellView(showsAccountMarker: true)
        cell.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
        cell.appearance = NSAppearance(named: .aqua)
        cell.configure(content: content, account: account, accountLabel: "Work", usesAppearance: true)
        var second = account
        second.accountId = "two"
        second.tokens.light.markerSrgb = "#0000ff"
        cell.configure(content: content, account: second, accountLabel: "West", usesAppearance: true)
        cell.layoutSubtreeIfNeeded()
        let pixel = try #require(render(cell).colorAt(x: 4, y: 28)?.usingColorSpace(.sRGB))
        #expect(pixel.blueComponent > 0.8)
        #expect(cell.accessibilityLabel()?.contains("account West") == true)
        cell.configure(content: content, account: nil, usesAppearance: true)
        #expect(cell.accessibilityLabel()?.contains("account West") == false)
        let missing = try #require(render(cell).colorAt(x: 4, y: 28)?.usingColorSpace(.sRGB))
        #expect(missing.alphaComponent < 0.1)
    }

    @Test func appKitListFollowsCommittedAppearanceUpdates() async throws {
        let source = SidebarAppearanceSource()
        let shared = SharedAppearance()
        let appearance = shared.model(source: source)
        let model = ListWindowModel(source: OneRowSource(), spec: .debugSynthetic, clock: ImmediateClock())
        let list = AppKitPrototypeList(model: model, formatter: MessageRowFormatter(),
                                       appearance: appearance, accountLabels: ["account-1": "Work"])
        list.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        let window = NSWindow(contentRect: list.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        defer { window.close() }
        try await model.open()
        for _ in 0..<200 where model.row(at: 0) == nil || !model.hasExactIndex || appearance.appearance == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.row(at: 0) != nil)
        #expect(appearance.appearance?.generation == 0)
        let scroll = try #require(list.listView as? NSScrollView)
        let table = try #require(scroll.documentView as? NSTableView)
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let rowView = try #require(table.rowView(atRow: 0, makeIfNecessary: true))
        #expect(rowView.isSelected)
        let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? MessageRowCellView)
        table.layoutSubtreeIfNeeded()
        try checkRail(render(cell))
        #expect(cell.accessibilityLabel()?.contains("account Work") == true)
        cell.layoutSubtreeIfNeeded()
        let original = try #require(render(cell).tiffRepresentation)
        for _ in 0..<200 where !(await source.waiting) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await source.waiting)
        await source.update()
        for _ in 0..<200 where appearance.appearance?.generation != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(appearance.appearance?.generation == 1)
        var changed = false
        for _ in 0..<200 {
            let current = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? MessageRowCellView)
            current.layoutSubtreeIfNeeded()
            if try render(current).tiffRepresentation != original {
                changed = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(changed)
        let selectedRow = try #require(table.rowView(atRow: 0, makeIfNecessary: true))
        #expect(selectedRow.isSelected)
        await model.close()
    }

    @Test func swiftUIListFollowsCommittedAppearanceUpdates() async throws {
        let source = SidebarAppearanceSource()
        let shared = SharedAppearance()
        let appearance = shared.model(source: source)
        let model = ListWindowModel(source: OneRowSource(), spec: .debugSynthetic, clock: ImmediateClock())
        let list = SwiftUIPrototypeList(model: model, formatter: MessageRowFormatter(),
                                        appearance: appearance, accountLabel: { _ in "Work" })
        list.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        let window = NSWindow(contentRect: list.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list
        defer { window.close() }
        try await model.open()
        for _ in 0..<200 where model.row(at: 0) == nil || appearance.appearance == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.row(at: 0) != nil)
        #expect(appearance.appearance?.generation == 0)
        list.layoutSubtreeIfNeeded()
        let original = try #require(render(list.listView).tiffRepresentation)
        for _ in 0..<200 where !(await source.waiting) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await source.waiting)
        await source.update()
        var changed = false
        for _ in 0..<200 {
            if appearance.appearance?.generation == 1,
               try render(list.listView).tiffRepresentation != original {
                changed = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(changed)
        await model.close()
    }

    @Test func welcomeCoversOnlyAFreshUnifiedInbox() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = CoreConfig(dataRoot: root.appendingPathComponent("data").path,
                                cacheRoot: root.appendingPathComponent("cache").path)
        let batcher = FrameBatcher<[Setting]>(clock: ImmediateClock()) { _ in }
        let bridge = try await CoreBridge.open(config: config, snapshots: batcher)
        let sidebar = SidebarModel(source: bridge)
        await sidebar.reload()
        #expect(sidebar.isFreshArchive)

        let controller = MessageListViewController(
            bridge: bridge, sidebar: sidebar,
            appearance: AppearanceModel(source: bridge), clock: ImmediateClock())
        controller.show(.unified(.inbox))
        for _ in 0..<500 where controller.model?.hasExactIndex != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.isShowingWelcome)

        // Another empty window is not the first-run state.
        controller.show(.flagged)
        for _ in 0..<500 where controller.model?.hasExactIndex != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.isShowingWelcome)
    }

    @Test func localArchiveHintFollowsSidebarReloadsAndStaysOutOfOtherStates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = CoreConfig(dataRoot: root.appendingPathComponent("data").path,
                                cacheRoot: root.appendingPathComponent("cache").path)
        let bridge = try await CoreBridge.open(
            config: config, snapshots: FrameBatcher<[Setting]>(clock: ImmediateClock()) { _ in })
        let source = ImportedSidebarSource()
        let sidebar = SidebarModel(source: source)
        await sidebar.reload()
        let controller = MessageListViewController(
            bridge: bridge, sidebar: sidebar,
            appearance: AppearanceModel(source: bridge), clock: ImmediateClock())
        controller.show(.unified(.inbox))
        for _ in 0..<500 where controller.model?.hasExactIndex != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.isShowingWelcome)
        #expect(!controller.isShowingLocalArchiveHint)

        await source.importMailbox()
        await sidebar.reload()
        #expect(controller.isShowingLocalArchiveHint)
        #expect(!controller.isShowingWelcome)
        controller.view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        controller.view.layoutSubtreeIfNeeded()
        #expect(controller.localArchiveEmpty.frame.width <= 460.5)
        #expect(controller.localArchiveEmpty.frame.minX >= 19.5)

        controller.searchModelForBenchmark.updateText("subject:no-match")
        for _ in 0..<500 {
            if case .search? = controller.shownSpec, controller.model?.hasExactIndex == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.isShowingLocalArchiveHint)

        controller.show(.flagged)
        try await Task.sleep(for: .milliseconds(100))
        for _ in 0..<500 where controller.model?.hasExactIndex != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!controller.isShowingLocalArchiveHint)

        controller.show(.unified(.inbox))
        try await Task.sleep(for: .milliseconds(100))
        for _ in 0..<500 where controller.model?.hasExactIndex != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.isShowingLocalArchiveHint)
        await source.failReads()
        await sidebar.reload()
        #expect(!controller.isShowingLocalArchiveHint)
        #expect(!controller.isShowingWelcome)

        await controller.close()
        await bridge.shutdown()
    }

    @Test func narrowRowsKeepEveryChipInsideTheRow() {
        let content = MessageRowFormatter().present(
            sender: "Sender", subject: "Subject", snippet: "Snippet",
            dateMilliseconds: 0, unread: false, flagged: false,
            hasAttachments: false, tags: ["one", "two", "three", "four"],
            accountID: "synthetic-a"
        )
        let cell = MessageRowCellView(showsAccountMarker: true)
        // The layout pass reads `bounds`, so the cell needs the width
        // the assertions measure before `configure` marks it for layout.
        cell.frame = NSRect(x: 0, y: 0, width: 480, height: MessageRowMetrics.pitch)
        cell.configure(content: content)
        // The tag and overflow chips are the 14 pt badges on the snippet
        // line; the wide row shows three tags plus the +N chip.
        let chipTop = MessageRowMetrics.snippetLine.top + 0.5
        let chipCount = { (view: NSView) in
            view.subviews.filter {
                !$0.isHidden && $0.frame.height == 14 && $0.frame.minY == chipTop
            }.count
        }
        var chipCounts: [CGFloat: Int] = [:]
        for width in [CGFloat(120), 200, 320, 480] {
            cell.setFrameSize(NSSize(width: width, height: MessageRowMetrics.pitch))
            cell.layoutSubtreeIfNeeded()
            let laidOut = cell.subviews.filter { !$0.isHidden && $0.frame.width > 0 }
            chipCounts[width] = chipCount(cell)
            for view in laidOut {
                #expect(
                    view.frame.minX >= -0.5,
                    "\(width) pt row: \(view) starts at \(view.frame.minX)"
                )
                #expect(
                    view.frame.maxX <= width + 0.5,
                    "\(width) pt row: \(view) ends at \(view.frame.maxX)"
                )
            }
        }
        #expect(chipCounts[480] == 4, "a wide row shows three tags and +1")
        #expect(chipCounts[120] ?? 0 >= 1, "a narrow row keeps what fits")

        // A window that widens brings the collapsed count back: the
        // chip's visibility is layout's decision, not a stale flag.
        cell.setFrameSize(NSSize(width: 120, height: MessageRowMetrics.pitch))
        cell.layoutSubtreeIfNeeded()
        let narrowChips = chipCount(cell)
        cell.setFrameSize(NSSize(width: 480, height: MessageRowMetrics.pitch))
        cell.layoutSubtreeIfNeeded()
        let wideChips = chipCount(cell)
        #expect(wideChips > narrowChips, "widening restores the collapsed count")
    }

    @Test func aNarrowRowKeepsASenderFloorBeforeTheAccountLabel() {
        let narrow = MessageRowFormatter().present(
            sender: "A long sender name", subject: "Subject", snippet: "Snippet",
            dateMilliseconds: 0, unread: true, flagged: true,
            hasAttachments: true, tags: ["one", "two", "three"],
            accountID: "one"
        )
        let cell = MessageRowCellView(showsAccountMarker: true)
        cell.frame = NSRect(x: 0, y: 0, width: 200, height: MessageRowMetrics.pitch)
        cell.configure(content: narrow, account: account, accountLabel: "1 · One", usesAppearance: true)
        cell.layoutSubtreeIfNeeded()

        func field(_ value: String) -> NSTextField? {
            cell.subviews.compactMap { $0 as? NSTextField }.first {
                !$0.isHidden && $0.stringValue == value
            }
        }
        let narrowWidth = field(narrow.sender)?.frame.width ?? 0
        #expect(narrowWidth > 0)
        // The account label gave up its room rather than leave the row
        // with no sender at all.
        #expect(field("1 · One") == nil)

        // A wider row brings the label back and gives the sender more.
        cell.setFrameSize(NSSize(width: 480, height: MessageRowMetrics.pitch))
        cell.layoutSubtreeIfNeeded()
        #expect(field("1 · One") != nil)
        #expect((field(narrow.sender)?.frame.width ?? 0) > narrowWidth)
    }

    private func renderSRGB(_ view: NSView) throws -> NSBitmapImageRep {
        // A window-backed default cache uses the display profile. Its cached
        // bytes are not sRGB-tagged; use an explicit sRGB target before
        // calculating WCAG contrast, independent of the attached monitor.
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: Int(view.bounds.width), height: Int(view.bounds.height),
                                             bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let bitmap = NSBitmapImageRep(cgImage: image)
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func render(_ view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }
}

private struct ImmediateClock: FrameClock {
    func nextFrame() async { try? await Task.sleep(for: .milliseconds(1)) }
}

private actor ImportedSidebarSource: SidebarSource {
    private var imported = false
    private var fails = false
    private let account = Account(
        accountId: "local", kind: .local, displayName: "Local Archive",
        state: .active, stateReason: nil, sortOrder: 0)

    func importMailbox() { imported = true }
    func failReads() { fails = true }

    func accounts() async throws -> [Account] {
        if fails { throw CoreFailure.unavailable(reason: "The sidebar read failed.") }
        return [account]
    }

    func mailboxes(accountId: String) async throws -> Mailboxes {
        let boxes = imported ? [Mailbox(
            mailboxId: 1, accountId: account.accountId, name: "Imported", delimiter: nil,
            role: nil, kind: .folder, selectable: true, total: 1, unread: 1)] : []
        return Mailboxes(generation: imported ? 1 : 0, mailboxes: boxes)
    }

    func savedViews() async throws -> [SavedView] { [] }
    func upsertSavedView(idempotencyKey: String, params: SavedViewParams) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }
    func deleteSavedView(idempotencyKey: String, viewId: String) async throws -> Receipt {
        throw CoreFailure.unavailable(reason: "unused")
    }
}

/// A list whose window can't be opened, with a reason long enough to
/// need more than one line in a 320 pt pane.
private struct FailingListSource: ListWindowSource {
    static let reason = "the archive is being restored from a backup and cannot be read yet"
    func openWindow(spec: WindowSpec, anchor: SweetbriarBridge.Anchor, limit: UInt32) async throws -> ListWindow {
        throw CoreFailure.unavailable(reason: Self.reason)
    }
    func readWindow(id: UInt64, generation: UInt64, anchor: SweetbriarBridge.Anchor, limit: UInt32) async throws -> ListWindow {
        throw CoreFailure.unavailable(reason: Self.reason)
    }
    func windowIDs(id: UInt64) async throws -> WindowIDs {
        throw CoreFailure.unavailable(reason: Self.reason)
    }
    func closeWindow(id: UInt64) async {}
    func windowEvents(id: UInt64) async throws -> any WindowEventSource {
        throw CoreFailure.unavailable(reason: Self.reason)
    }
}

private struct TwoSidebarAccounts: SidebarSource {
    func accounts() async throws -> [Account] {
        ["account-1", "account-2"].enumerated().map { index, id in
            Account(accountId: id, kind: .local, displayName: "Work", state: .active,
                    stateReason: nil, sortOrder: Int64(index))
        }
    }
    func mailboxes(accountId: String) async throws -> Mailboxes { Mailboxes(generation: 0, mailboxes: []) }
    func savedViews() async throws -> [SavedView] { [] }
    func upsertSavedView(idempotencyKey: String, params: SavedViewParams) async throws -> Receipt { throw CoreFailure.unavailable(reason: "unused") }
    func deleteSavedView(idempotencyKey: String, viewId: String) async throws -> Receipt { throw CoreFailure.unavailable(reason: "unused") }
}

private actor TwoAccountAppearanceSource: AppearanceSource, AppearanceEventSource {
    private var generation: UInt64 = 0
    private var continuation: CheckedContinuation<AppearanceEvent, any Error>?
    var waiting: Bool { continuation != nil }

    func appearance() async throws -> Appearance {
        var second = sampleAccount
        second.accountId = "account-2"
        return Appearance(generation: generation, accounts: generation == 0 ? [sampleAccount, second] : [sampleAccount], identities: [])
    }
    func appearanceEvents(generation: UInt64) async throws -> any AppearanceEventSource { self }
    func next() async throws -> AppearanceEvent {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation = $0 }
        } onCancel: { Task { await self.cancel() } }
    }
    private func cancel() {
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
    func removeSecondAndReset() {
        generation = 1
        continuation?.resume(returning: .resetRequired)
        continuation = nil
    }
    func setAccountAppearance(accountId: String, expectedRevision: Int64, change: AccountAppearanceChange) async throws -> Receipt {
        fatalError("unused")
    }
    func setIdentityAppearance(identityId: String, expectedRevision: Int64?, change: IdentityAppearanceChange) async throws -> Receipt {
        fatalError("unused")
    }
    nonisolated func palette() -> [PaletteColor] { [] }
}

private actor TwoFlaggedRows: ListWindowSource, WindowEventSource {
    private var rows: [ListRow] {
        ["account-1", "account-2"].enumerated().map { index, id in
            ListRow(occurrenceId: Int64(index + 1), messageId: Int64(index + 1), accountId: id,
                    mailboxId: 1, sortDate: 0, sender: "Sender", subject: "Subject", snippet: "Snippet",
                    unread: false, flagged: true, hasAttachments: false, tags: [])
        }
    }
    func openWindow(spec: WindowSpec, anchor: SweetbriarBridge.Anchor, limit: UInt32) async throws -> ListWindow {
        guard spec == .flagged else { throw CancellationError() }
        return ListWindow(windowId: 1, generation: 0, rows: rows, before: nil, after: nil,
                          hasMoreAfter: false, hasMoreBefore: false, total: .exact(n: 2), search: nil)
    }
    func readWindow(id: UInt64, generation: UInt64, anchor: SweetbriarBridge.Anchor, limit: UInt32) async throws -> ListWindow {
        try await openWindow(spec: .flagged, anchor: anchor, limit: limit)
    }
    func windowIDs(id: UInt64) async throws -> WindowIDs { WindowIDs(generation: 0, ids: [1, 2]) }
    func closeWindow(id: UInt64) async {}
    func windowEvents(id: UInt64) async throws -> any WindowEventSource { self }
    func next() async throws -> WindowEvent {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

/// The visible date label's text: the only right-aligned, non-empty
/// label in a cell whose account label is hidden.
@MainActor
private func dateText(in cell: MessageRowCellView) -> String? {
    cell.subviews.compactMap { $0 as? NSTextField }
        .first { $0.alignment == .right && !$0.isHidden && !$0.stringValue.isEmpty }?
        .stringValue
}

private actor OneRowSource: ListWindowSource, WindowEventSource {
    private let accountID: String
    private let sortDate: Int64

    init(accountID: String = "account-1", sortDate: Int64 = 0) {
        self.accountID = accountID
        self.sortDate = sortDate
    }

    private var row: ListRow {
        ListRow(occurrenceId: 1, messageId: 1, accountId: accountID, mailboxId: 1,
                sortDate: sortDate, sender: "Sender", subject: "Subject", snippet: "Snippet",
                unread: false, flagged: false, hasAttachments: false, tags: [])
    }

    func openWindow(spec: WindowSpec, anchor: SweetbriarBridge.Anchor, limit: UInt32) async throws -> ListWindow {
        ListWindow(windowId: 1, generation: 0, rows: [row], before: nil, after: nil,
                   hasMoreAfter: false, hasMoreBefore: false, total: .exact(n: 1), search: nil)
    }
    func readWindow(id: UInt64, generation: UInt64, anchor: SweetbriarBridge.Anchor, limit: UInt32) async throws -> ListWindow {
        try await openWindow(spec: .debugSynthetic, anchor: anchor, limit: limit)
    }
    func windowIDs(id: UInt64) async throws -> WindowIDs { WindowIDs(generation: 0, ids: [1]) }
    func closeWindow(id: UInt64) async {}
    func windowEvents(id: UInt64) async throws -> any WindowEventSource { self }
    func next() async throws -> WindowEvent {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

private final class SurfaceView: NSView {
    let background: NSColor

    init(background: NSColor) {
        self.background = background
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }

    override func draw(_ dirtyRect: NSRect) {
        background.setFill()
        bounds.fill()
    }
}

/// The list pane's status line (spec/08 "Message list"): a failure
/// reason longer than the pane wraps instead of being clipped.
@Suite("List status line")
@MainActor
struct ListStatusLineTests {
    @Test func aLongListFailureWrapsInTheStatusLine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = CoreConfig(dataRoot: root.appendingPathComponent("data").path,
                                cacheRoot: root.appendingPathComponent("cache").path)
        let batcher = FrameBatcher<[Setting]>(clock: ImmediateClock()) { _ in }
        let bridge = try await CoreBridge.open(config: config, snapshots: batcher)
        let sidebar = SidebarModel(source: TwoSidebarAccounts())
        await sidebar.reload()
        let appearance = SharedAppearance().model(source: TwoAccountAppearanceSource())
        let controller = MessageListViewController(
            bridge: bridge, sidebar: sidebar, appearance: appearance,
            listSource: FailingListSource(), clock: ImmediateClock())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer { window.close() }
        controller.show(.flagged)
        for _ in 0..<300 where !controller.statusLabel.stringValue.contains("Couldn't") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.statusLabel.stringValue.contains(FailingListSource.reason))
        controller.view.layoutSubtreeIfNeeded()
        #expect(controller.statusLabel.maximumNumberOfLines == 0)
        let frame = controller.statusLabel.frame
        #expect(frame.minX >= 0 && frame.maxX <= controller.view.bounds.maxX,
                "label \(frame) in \(controller.view.bounds)")
        // Three lines of the title3 font, where a single-line label
        // would be about twenty points tall.
        #expect(controller.statusLabel.frame.height > 40)
        await controller.close()
    }
}
