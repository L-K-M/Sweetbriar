// The flight of Bundles (spec/08 "Keyboard filing"): a picture over the
// main window. It takes no clicks, is no accessibility element and
// delays nothing; `FilingFlight` decides where things go and this view
// only moves layers, one flight at a time.

import AppKit
import QuartzCore

@MainActor
final class FilingFlightView: NSView {
    /// An account as its bundle shows it.
    struct Look: Equatable {
        var monogram: String
        /// The band's paper: the identity strip's fill.
        var band: NSColor
        /// The label on the band, and the pulse of the row it lands on.
        var marker: NSColor
        var markerInk: NSColor
        /// Under Increase Contrast and Differentiate Without Color.
        var outline: NSColor?

        static let neutral = Look(
            monogram: "", band: .quaternaryLabelColor, marker: .secondaryLabelColor, markerInk: .white,
            outline: nil)
    }

    /// One command's bundles while any of them is on screen.
    private final class Flight {
        let id = UUID()
        /// When the bundles have gathered and may leave.
        let gathered: CFTimeInterval
        /// When the last answered bundle is due to leave.
        var lastDeparture: CFTimeInterval = 0
        /// When the last bundle began its arc. A busy main thread can run
        /// two departures at once; the later still waits its `stagger`.
        var departed: CFTimeInterval = -.infinity
        /// Each bundle by account, until it has landed, fallen or faded.
        var bundles: [String: CALayer] = [:]
        var labels: [String: CALayer] = [:]
        var looks: [String: Look] = [:]
        /// The bundles that have had no answer yet.
        var waiting: Set<String> = []
        /// Cards that don't fly, and pulses: gone by themselves.
        var loose: [CALayer] = []
        var timers: [Task<Void, Never>] = []

        init(gathered: CFTimeInterval) { self.gathered = gathered }
    }

    /// A filing command's claim on the overlay, taken as the command is
    /// given: taking it ends the flight on screen (spec/08: a new filing
    /// command ends it at once). The command's own flight begins only
    /// while nothing has ended the claim since: a later command,
    /// another list or pane, a window resize.
    struct Ticket: Equatable {
        fileprivate let serial: UInt64
    }

    private let root = CALayer()
    private var flight: Flight?
    private var issued: UInt64 = 0
    /// The claim a flight may still begin on.
    private var claimed: UInt64?
    /// The window's panes: moving them moves the rows and the sidebar.
    weak var split: NSSplitView? {
        didSet { observeSplit() }
    }
    /// The panes' frames as the flight began.
    private var paneFrames: [CGRect] = []

    /// A flight is on screen.
    var isFlying: Bool { flight != nil }
    /// The accounts whose bundles are on screen.
    var bundleAccounts: Set<String> { flight.map { Set($0.bundles.keys) } ?? [] }
    /// The accounts still waiting for their answer.
    var waitingAccounts: Set<String> { flight?.waiting ?? [] }
    /// The words on each bundle's band, once its count is known.
    private(set) var bandWords: [String: String] = [:]
    /// When each bundle that has left began its arc, in media time.
    private(set) var departures: [String: CFTimeInterval] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Top-down, as the list and the sidebar measure their rows.
        root.isGeometryFlipped = true
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) {
        fatalError("FilingFlightView is built in code")
    }

    override var isFlipped: Bool { true }

    /// Clicks go to whatever lies beneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func accessibilityChildren() -> [Any]? { nil }

    /// A resized window leaves the flight's endpoints behind: end it.
    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { cancel() }
        super.setFrameSize(newSize)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancel() }
    }

    /// So does a pane being resized. A layout pass that leaves the panes
    /// where they were changes nothing.
    private func observeSplit() {
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSSplitView.didResizeSubviewsNotification, object: nil)
        guard let split else { return }
        center.addObserver(
            self, selector: #selector(splitDidResize(_:)), name: NSSplitView.didResizeSubviewsNotification,
            object: split)
    }

    @objc private func splitDidResize(_ notification: Notification) {
        guard isFlying, split?.subviews.map(\.frame) != paneFrames else { return }
        cancel()
    }

    // MARK: The flight

    /// End any flight on screen and claim the overlay for a new command.
    func reserve() -> Ticket {
        cancel()
        issued &+= 1
        claimed = issued
        return Ticket(serial: issued)
    }

    /// Lift `cards` out of their rows and gather them into a bundle per
    /// account over `area`, in the order `order` names the accounts,
    /// each band carrying its account's share in `counts`. Answers the
    /// new flight's id, or nil, showing nothing, when the claim
    /// `ticket` was ended or used, or no card can fly.
    @discardableResult
    func begin(
        _ ticket: Ticket, cards: [FilingFlight.Card], order: [String], looks: [String: Look],
        counts: [String: Int], area: CGRect
    ) -> UUID? {
        guard claimed == ticket.serial else { return nil }
        cancel()
        let (flying, left) = FilingFlight.bundles(of: cards, order: order)
        guard !flying.isEmpty, !area.isEmpty else { return nil }
        let size = FilingFlight.cardSize(bundles: flying.count, in: area)
        let stacks = FilingFlight.stacks(
            count: flying.count, cardSize: size, around: flying.flatMap { $0.cards.map(\.frame) }, in: area)
        let now = CACurrentMediaTime()
        let next = Flight(gathered: now + FilingFlight.Timing.gather)
        let colors = Colors(appearance: effectiveAppearance)
        let scale = window?.backingScaleFactor ?? 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bundle) in flying.enumerated() {
            let look = looks[bundle.accountId] ?? .neutral
            let stack = stacks[index]
            let container = CALayer()
            container.bounds = CGRect(origin: .zero, size: size)
            container.position = CGPoint(x: stack.midX, y: stack.midY)
            root.addSublayer(container)
            // The lowest card first, so the topmost row lies on top.
            for (place, card) in bundle.cards.enumerated().reversed() {
                let layer = cardLayer(
                    place == 0 ? card : nil, size: size, look: look, colors: colors, scale: scale)
                container.addSublayer(layer)
                gather(layer, from: card.frame.offsetBy(dx: -stack.minX, dy: -stack.minY - FilingFlight.lift),
                       into: size, place: place)
            }
            let (band, label) = bandLayers(size: size, look: look, scale: scale)
            container.addSublayer(band)
            fadeIn(band, after: FilingFlight.Timing.gather * 0.5)
            next.bundles[bundle.accountId] = container
            next.labels[bundle.accountId] = label
            next.looks[bundle.accountId] = look
            next.waiting.insert(bundle.accountId)
        }
        for card in left {
            let layer = cardLayer(
                card, size: card.frame.size, look: looks[card.accountId] ?? .neutral, colors: colors,
                scale: scale)
            layer.position = CGPoint(x: card.frame.midX, y: card.frame.midY - FilingFlight.lift)
            root.addSublayer(layer)
            fadeOut(layer, for: FilingFlight.Timing.gather)
            next.loose.append(layer)
        }
        CATransaction.commit()

        flight = next
        paneFrames = split?.subviews.map(\.frame) ?? []
        count(counts, in: next)
        // An answer that doesn't come lets its bundle fade where it waits.
        after(FilingFlight.Timing.gather + FilingFlight.Timing.answerWait, in: next) { [weak self] in
            guard let self else { return }
            for account in next.waiting { self.fade(account, in: next) }
        }
        after(FilingFlight.Timing.gather, in: next) { [weak self] in
            for layer in next.loose { layer.removeFromSuperlayer() }
            next.loose.removeAll()
            self?.finishIfDone(next)
        }
        return next.id
    }

    /// Each account's share of the selection, for its band.
    private func count(_ counts: [String: Int], in flight: Flight) {
        for (account, count) in counts {
            guard let label = flight.labels[account], let look = flight.looks[account] else { continue }
            let words = FilingFlight.band(monogram: look.monogram, count: count)
            bandWords[account] = words
            setLabel(label, words: words, look: look)
        }
    }

    /// `account`'s call was answered: its bundle leaves once it has
    /// gathered, and not sooner than `stagger` after the bundle before,
    /// for the landing `landing` gives as it leaves.
    func land(
        _ account: String, flight id: UUID, at landing: @escaping @MainActor () -> FilingFlight.Landing
    ) {
        guard let flight, flight.id == id, flight.waiting.remove(account) != nil, flight.bundles[account] != nil
        else { return }
        let now = CACurrentMediaTime()
        let leave = max(now, flight.gathered, flight.lastDeparture + FilingFlight.Timing.stagger)
        flight.lastDeparture = leave
        // The row is looked up as the bundle leaves (spec/08): the
        // sidebar may scroll or a section fold while it waits.
        after(leave - now, in: flight) { [weak self] in
            self?.depart(account, to: landing(), in: flight)
        }
    }

    /// Fly `account`'s bundle into `landing` now, or `stagger` after the
    /// bundle before began its arc if that is later.
    private func depart(_ account: String, to landing: FilingFlight.Landing, in flight: Flight) {
        guard let bundle = flight.bundles[account] else { return }
        let now = CACurrentMediaTime()
        let leave = max(now, flight.departed + FilingFlight.Timing.stagger)
        flight.departed = leave
        departures[account] = leave
        let look = flight.looks[account] ?? .neutral
        let start = bundle.position
        let target: CGPoint
        var scale: CGFloat = 1
        switch landing {
        case .row(let rect):
            target = CGPoint(x: rect.midX, y: rect.midY)
            scale = FilingFlight.landingScale(of: bundle.bounds.size, onto: rect.height)
        case .edge(let point):
            target = point
            scale = FilingFlight.smallestLandingScale
        }
        let control = FilingFlight.control(from: start, to: target, in: bounds)
        let path = CGMutablePath()
        path.move(to: start)
        path.addQuadCurve(to: target, control: control)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let begin = bundle.convertTime(leave, from: nil)
        let move = CAKeyframeAnimation(keyPath: "position")
        move.path = path
        move.calculationMode = .paced
        let shrink = CABasicAnimation(keyPath: "transform.scale")
        shrink.fromValue = 1
        shrink.toValue = scale
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0]
        fade.keyTimes = [0, 0.7, 1]
        for animation in [move, shrink, fade] as [CAAnimation] {
            animation.beginTime = begin
            animation.duration = FilingFlight.Timing.flight
            animation.fillMode = .backwards
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bundle.add(animation, forKey: nil)
        }
        bundle.position = target
        bundle.transform = CATransform3DMakeScale(scale, scale, 1)
        bundle.opacity = 0
        CATransaction.commit()

        after(leave - now + FilingFlight.Timing.flight, in: flight) { [weak self] in
            guard let self else { return }
            // The pulse first: the flight ends once nothing is left on it.
            if case .row(let rect) = landing { self.pulse(rect, look: look, in: flight) }
            self.remove(account, in: flight)
        }
    }

    /// `account`'s call was refused: its bundle falls back toward the
    /// list and fades, carrying no text; the sheet explains.
    func fall(_ account: String, flight id: UUID) {
        guard let flight, flight.id == id, flight.waiting.remove(account) != nil,
            let bundle = flight.bundles[account]
        else { return }
        let now = CACurrentMediaTime()
        let leave = max(now, flight.gathered)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let begin = bundle.convertTime(leave, from: nil)
        let drop = CABasicAnimation(keyPath: "position.y")
        drop.fromValue = bundle.position.y
        drop.toValue = bundle.position.y + FilingFlight.fallDistance
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        for animation in [drop, fade] {
            animation.beginTime = begin
            animation.duration = FilingFlight.Timing.fall
            animation.fillMode = .backwards
            animation.timingFunction = CAMediaTimingFunction(name: .easeIn)
            bundle.add(animation, forKey: nil)
        }
        bundle.position.y += FilingFlight.fallDistance
        bundle.opacity = 0
        CATransaction.commit()
        after(leave - now + FilingFlight.Timing.fall, in: flight) { [weak self] in
            self?.remove(account, in: flight)
        }
    }

    /// The command was refused before any account's call: every
    /// bundle still waiting fades where it is.
    func dropAll(flight id: UUID) {
        guard let flight, flight.id == id else { return }
        for account in flight.waiting { fade(account, in: flight) }
    }

    /// End the flight `id`, if it is still on screen, at once.
    func cancel(flight id: UUID) {
        guard flight?.id == id else { return }
        cancel()
    }

    /// End the flight at once, without a trace, and any claim a command
    /// still holds.
    func cancel() {
        claimed = nil
        guard let flight else { return }
        for timer in flight.timers { timer.cancel() }
        self.flight = nil
        bandWords = [:]
        departures = [:]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in root.sublayers ?? [] { layer.removeFromSuperlayer() }
        CATransaction.commit()
    }

    // MARK: Parts

    private func fade(_ account: String, in flight: Flight) {
        guard flight.waiting.remove(account) != nil, let bundle = flight.bundles[account] else { return }
        fadeOut(bundle, for: FilingFlight.Timing.fade)
        after(FilingFlight.Timing.fade, in: flight) { [weak self] in self?.remove(account, in: flight) }
    }

    private func remove(_ account: String, in flight: Flight) {
        flight.bundles.removeValue(forKey: account)?.removeFromSuperlayer()
        flight.labels.removeValue(forKey: account)
        finishIfDone(flight)
    }

    private func finishIfDone(_ done: Flight) {
        guard flight === done, done.bundles.isEmpty, done.loose.isEmpty else { return }
        for timer in done.timers { timer.cancel() }
        flight = nil
        bandWords = [:]
        departures = [:]
    }

    /// Run `work` after `seconds` unless `flight` has ended by then.
    private func after(_ seconds: CFTimeInterval, in flight: Flight, _ work: @escaping @MainActor () -> Void) {
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, seconds)))
            guard !Task.isCancelled, let self, self.flight === flight else { return }
            work()
        }
        flight.timers.append(timer)
    }

    private func pulse(_ rect: CGRect, look: Look, in flight: Flight) {
        let glow = CALayer()
        glow.frame = rect.insetBy(dx: 4, dy: 1)
        glow.cornerRadius = 6
        glow.backgroundColor = look.marker.withAlphaComponent(0.35).cgColor
        glow.opacity = 0
        root.addSublayer(glow)
        let shine = CAKeyframeAnimation(keyPath: "opacity")
        shine.values = [0, 1, 0]
        shine.keyTimes = [0, 0.35, 1]
        shine.duration = FilingFlight.Timing.pulse
        glow.add(shine, forKey: nil)
        flight.loose.append(glow)
        after(FilingFlight.Timing.pulse, in: flight) { [weak self] in
            glow.removeFromSuperlayer()
            flight.loose.removeAll { $0 === glow }
            self?.finishIfDone(flight)
        }
    }

    private func gather(_ card: CALayer, from row: CGRect, into size: CGSize, place: Int) {
        let fan = FilingFlight.fan(place)
        let resting = CGPoint(x: size.width / 2 + fan.offset.width, y: size.height / 2 + fan.offset.height)
        let timing = CAMediaTimingFunction(name: .easeOut)
        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = CGPoint(x: row.midX, y: row.midY)
        move.toValue = resting
        let resize = CABasicAnimation(keyPath: "bounds.size")
        resize.fromValue = row.size
        resize.toValue = size
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = fan.angle
        for animation in [move, resize, turn] {
            animation.duration = FilingFlight.Timing.gather
            animation.timingFunction = timing
            card.add(animation, forKey: nil)
        }
        card.position = resting
        card.bounds.size = size
        card.transform = CATransform3DMakeRotation(fan.angle, 0, 0, 1)
    }

    private func fadeIn(_ layer: CALayer, after delay: CFTimeInterval) {
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = 0
        appear.toValue = 1
        appear.beginTime = layer.convertTime(CACurrentMediaTime() + delay, from: nil)
        appear.duration = FilingFlight.Timing.gather / 2
        appear.fillMode = .backwards
        layer.add(appear, forKey: nil)
    }

    /// Only the explicit animation runs: a layer outside a view would
    /// also animate the change of its own accord.
    private func fadeOut(_ layer: CALayer, for duration: CFTimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let vanish = CABasicAnimation(keyPath: "opacity")
        vanish.fromValue = layer.presentation()?.opacity ?? layer.opacity
        vanish.toValue = 0
        vanish.duration = duration
        layer.add(vanish, forKey: nil)
        layer.opacity = 0
        CATransaction.commit()
    }

    // MARK: Drawing

    /// The system colors a card is drawn in, resolved for this window.
    private struct Colors {
        var paper: CGColor
        var edge: CGColor
        var text: CGColor
        var secondaryText: CGColor
        var shadow: Float

        init(appearance: NSAppearance) {
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            var colors: (CGColor, CGColor, CGColor, CGColor) = (
                NSColor.white.cgColor, NSColor.gray.cgColor, NSColor.black.cgColor, NSColor.gray.cgColor)
            appearance.performAsCurrentDrawingAppearance {
                // In Dark Mode a card is lighter than the window it lifts
                // from, as a raised surface is there.
                let paper = NSColor.controlBackgroundColor.usingColorSpace(.sRGB).map {
                    dark ? $0.blended(withFraction: 0.1, of: .white) ?? $0 : $0
                } ?? .controlBackgroundColor
                colors = (
                    paper.cgColor, NSColor.separatorColor.cgColor, NSColor.labelColor.cgColor,
                    NSColor.secondaryLabelColor.cgColor)
            }
            (paper, edge, text, secondaryText) = colors
            shadow = dark ? 0.5 : 0.18
        }
    }

    private static let bandWidth: CGFloat = 14

    /// The band ties a bundle near its trailing end, past the words.
    private static func bandOrigin(in width: CGFloat) -> CGFloat {
        (width - 34).rounded()
    }

    private static let senderFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let subjectFont = NSFont.systemFont(ofSize: 12)
    private static let bandFont = NSFont.systemFont(ofSize: 10, weight: .semibold)

    /// A card: the paper and, on top of a bundle or left behind, the
    /// account's rail, the sender and the subject, kept clear of the band.
    private func cardLayer(
        _ card: FilingFlight.Card?, size: CGSize, look: Look, colors: Colors, scale: CGFloat
    ) -> CALayer {
        let layer = CALayer()
        layer.bounds = CGRect(origin: .zero, size: size)
        layer.backgroundColor = colors.paper
        layer.borderColor = colors.edge
        layer.borderWidth = 0.5
        layer.cornerRadius = 6
        layer.masksToBounds = false
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = colors.shadow
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)
        guard let card else { return layer }

        let rail = CALayer()
        rail.frame = CGRect(x: 2, y: 4, width: 3, height: size.height - 8)
        rail.backgroundColor = look.marker.cgColor
        rail.cornerRadius = 1.5
        layer.addSublayer(rail)

        // The band's label reaches past the band: the words end before it.
        let width = max(1, Self.bandOrigin(in: size.width) - 26)
        for (index, line) in [(card.sender, Self.senderFont, colors.text),
                              (card.subject, Self.subjectFont, colors.secondaryText)].enumerated() {
            let text = CATextLayer()
            text.string = line.0
            text.font = line.1
            text.fontSize = line.1.pointSize
            text.foregroundColor = line.2
            text.truncationMode = .end
            text.isWrapped = false
            text.alignmentMode = .natural
            text.contentsScale = scale
            text.frame = CGRect(x: 12, y: 5 + CGFloat(index) * 17, width: width, height: 16)
            layer.addSublayer(text)
        }
        return layer
    }

    /// The paper band around a bundle and the label it carries, which
    /// shows once the account's count is known.
    private func bandLayers(size: CGSize, look: Look, scale: CGFloat) -> (CALayer, CALayer) {
        let band = CALayer()
        band.frame = CGRect(
            x: Self.bandOrigin(in: size.width), y: -5, width: Self.bandWidth, height: size.height + 10)
        band.backgroundColor = look.band.cgColor
        if let outline = look.outline {
            band.borderColor = outline.cgColor
            band.borderWidth = 1
        }
        let label = CALayer()
        label.cornerRadius = 8
        label.backgroundColor = look.marker.cgColor
        if let outline = look.outline {
            label.borderColor = outline.cgColor
            label.borderWidth = 1
        }
        label.opacity = 0
        let text = CATextLayer()
        text.font = Self.bandFont
        text.fontSize = Self.bandFont.pointSize
        text.foregroundColor = look.markerInk.cgColor
        text.alignmentMode = .center
        text.contentsScale = scale
        label.addSublayer(text)
        band.addSublayer(label)
        return (band, label)
    }

    private func setLabel(_ label: CALayer, words: String, look: Look) {
        guard let band = label.superlayer, let text = label.sublayers?.first as? CATextLayer else { return }
        let width = ceil((words as NSString).size(withAttributes: [.font: Self.bandFont]).width) + 12
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        label.frame = CGRect(
            x: band.bounds.midX - width / 2, y: band.bounds.midY - 8, width: width, height: 16)
        text.string = words
        text.frame = CGRect(x: 0, y: 1, width: width, height: 14)
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = label.presentation()?.opacity ?? 0
        appear.toValue = 1
        appear.duration = FilingFlight.Timing.gather / 2
        label.add(appear, forKey: nil)
        label.opacity = 1
        CATransaction.commit()
    }
}
