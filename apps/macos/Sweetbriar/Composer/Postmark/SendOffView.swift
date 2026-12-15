// The send-off's stage (docs/design/postmark.md). It covers a compose
// window's content while the core holds a send: the letter folds, turns
// over as an envelope in the sending account's colors, and is
// postmarked. The ink dries over exactly the undo window. Undo Send
// unfolds the letter back into the editor; when the hold ends the
// envelope leaves through the top of the window.
//
// The view draws and animates. It decides nothing: the compose window
// tells it when the hold began, what the countdown says, and whether
// the letter comes back or goes.

import AppKit
import QuartzCore

@MainActor
final class SendOffView: NSView, NSMenuItemValidation {
    /// What one send-off shows.
    struct Scene {
        var letter: SendOffLetter
        var palette: SendOffPalette
        /// The window's content as it looked when Send was pressed; nil
        /// shows the envelope without a letter folding into it.
        var snapshot: CGImage?
        /// The account's logo for the stamp, if it has one.
        var logo: NSImage?
        /// The whole undo window, which the ink takes to dry.
        var holdSeconds: Int
        /// Reduce Motion: dissolves instead of folding, turning and
        /// sliding.
        var reduceMotion: Bool
        /// The system text size over its default
        /// (`EnvelopeArt.textScale`): larger text grows the envelope
        /// and its lettering.
        var textScale: CGFloat = 1
    }

    enum Phase: Equatable {
        /// Folding, turning and being struck.
        case arriving
        /// Postmarked and waiting out the undo window.
        case held
        /// Unfolding back into the editor.
        case returning
        /// Leaving through the top of the window.
        case departing
        /// Nothing left to show.
        case gone
    }

    /// How long each part takes, in seconds. The postmark lands 0.55 s
    /// after Send (0.67 s when the letter folds in three), and nothing
    /// here delays the send itself: the hold runs underneath.
    enum Timing {
        static let lift = 0.09
        static let fold = 0.17
        static let foldOverlap = 0.05
        static let turn = 0.22
        static let pause = 0.03
        static let approach = 0.08
        static let settle = 0.26
        static let returnTurn = 0.16
        static let returnFold = 0.14
        static let lower = 0.07
        static let departure = 0.30
        static let dissolve = 0.15
    }

    /// How far down the envelope must be pulled to take the letter back.
    static let pullThreshold: CGFloat = 60
    /// How much the letter shrinks as it lifts off the window.
    static let liftScale: CGFloat = 0.93

    let scene: Scene
    private(set) var phase: Phase = .arriving
    /// Undo Send, however it was asked for: the button, Escape, Edit →
    /// Undo, or pulling the envelope down.
    var onUndo: (@MainActor () -> Void)?
    /// Plays one of the send-off's sounds.
    var playSound: @MainActor (SendOffSound.Cue) -> Void = { _ in }

    let statusLabel = NSTextField(wrappingLabelWithString: "")
    let undoButton = NSButton(title: "Undo Send", target: nil, action: nil)
    /// The envelope as VoiceOver meets it: one element that reads who
    /// the letter is from, who gets it and its subject.
    let envelopeElement = EnvelopeElement()

    private let sceneHost = NSView()
    private let root = CALayer()
    private let stage = CALayer()
    private let desk = CAGradientLayer()
    /// The letter: the window's content, cut into the panels it folds
    /// along.
    private let sheet = CALayer()
    private var panels: [Panel] = []
    /// The folded letter and the envelope it turns into: two faces of
    /// one object.
    private let packet = CALayer()
    private let paperFace = CALayer()
    private let envelopeFace = CALayer()
    private let mark = CALayer()
    /// The stamp's monogram, above the postmark: the cancellation
    /// passes behind it.
    private let stampDevice = CALayer()
    private let dieShadow = CAGradientLayer()
    /// The lamp's pool of light on the paper.
    private let paperLight = CAGradientLayer()
    /// The letter as it was, shown whole while Space is held down.
    private let peek = CALayer()
    /// Space is down and the letter shows through the envelope.
    private(set) var isPeeking = false
    /// Space is down, whether or not the letter can show yet.
    private var spaceIsDown = false
    /// The countdown while the letter shows, on the filing toast's plate
    /// at the foot of the window: the time left is never out of sight.
    let peekPlate = NSVisualEffectView()
    let peekStatus = NSTextField(labelWithString: "")
    private var glossSpots: [CALayer] = []
    private var wetBands: [CALayer] = []

    private var geometry = EnvelopeArt.Geometry(size: CGSize(width: 520, height: 236))
    /// Where the envelope rests, in the view's coordinates.
    private(set) var envelopeFrame = CGRect.zero
    /// Where the envelope's center is now: at rest, pulled down, or on
    /// its way out.
    var envelopeCenter: CGPoint { packet.position }
    /// How strongly the envelope shows once its animations have run.
    var envelopeOpacity: Float { packet.opacity }
    /// The envelope is still springing back from a pull.
    var isSettling: Bool { packet.animation(forKey: "settle") != nil }
    /// Where the folded letter lies before it turns over.
    private var packetFrame = CGRect.zero
    private var built = false
    /// The size the letter was pictured and cut at.
    private var builtSize = CGSize.zero
    private var arrival: Task<Void, Never>?
    private var pullStart: CGPoint?
    /// The pull has passed the point where letting go undoes the send.
    private var pullArmed = false
    private var tracking: NSTrackingArea?

    private struct Panel {
        let layer: CALayer
        let shade: CALayer
        /// Radians about the fold; zero lies flat.
        let folded: CGFloat
    }

    init(scene: Scene) {
        self.scene = scene
        super.init(frame: .zero)
        // One group for accessibility clients: the envelope's text, the
        // countdown and Undo Send. The drawing itself is decoration.
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Sending")
        setAccessibilityIdentifier("composeSendOff")

        root.masksToBounds = true
        sceneHost.layer = root
        sceneHost.wantsLayer = true
        sceneHost.autoresizingMask = [.width, .height]
        sceneHost.setAccessibilityElement(false)
        addSubview(sceneHost)

        envelopeElement.setAccessibilityLabel(scene.letter.accessibilityLabel)
        addSubview(envelopeElement)

        statusLabel.alignment = .center
        // The body style's size, as the identity strip uses, with digits
        // that don't shift as the seconds change.
        statusLabel.font = .monospacedDigitSystemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
        statusLabel.textColor = .labelColor
        statusLabel.setAccessibilityIdentifier("composeSendStatus")
        undoButton.target = self
        undoButton.action = #selector(undo(_:))
        undoButton.bezelStyle = .rounded
        // Escape takes the letter back, as it backs out of a sheet.
        undoButton.keyEquivalent = "\u{1b}"
        // The button's help also carries what the envelope answers to
        // and cannot say itself: a help tag over the envelope would
        // cover the address under a pointer left resting there.
        undoButton.toolTip =
            "Cancel this send and keep editing (Escape or ⌘Z). Hold Space to read the message without cancelling."
        undoButton.setAccessibilityIdentifier("composeUndoSend")
        for control in [statusLabel, undoButton] as [NSView] {
            control.alphaValue = 0
            addSubview(control)
        }
        nextKeyView = undoButton

        peekPlate.material = .popover
        peekPlate.blendingMode = .withinWindow
        peekPlate.state = .active
        peekPlate.wantsLayer = true
        peekPlate.layer?.cornerRadius = Self.plateCornerRadius
        peekPlate.layer?.masksToBounds = true
        peekPlate.isHidden = true
        peekStatus.font = statusLabel.font
        peekStatus.lineBreakMode = .byTruncatingTail
        // The status line already speaks for it.
        peekStatus.setAccessibilityElement(false)
        peekPlate.addSubview(peekStatus)
        addSubview(peekPlate)
    }

    required init?(coder: NSCoder) { fatalError("SendOffView is built in code") }

    // MARK: Layout

    override func layout() {
        super.layout()
        sceneHost.frame = bounds
        guard built else { return }
        // The vanishing point stays in the middle of the window.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.frame = bounds
        CATransaction.commit()
        // A picture of the letter that no longer fits is put away.
        if isPeeking, builtSize != bounds.size { setPeeking(false) }
        // A resized window keeps the resting envelope centered.
        if phase == .held, pullStart == nil {
            let frame = Self.envelopeFrame(in: bounds, size: envelopeFrame.size)
            if frame != envelopeFrame {
                envelopeFrame = frame
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                // A spring still settling would aim at the old place.
                packet.removeAnimation(forKey: "settle")
                packet.position = CGPoint(x: frame.midX, y: frame.midY)
                CATransaction.commit()
            }
        }
        layoutControls()
    }

    /// The status line and Undo Send, centered under the envelope.
    private func layoutControls() {
        envelopeElement.frame = envelopeFrame
        statusLabel.preferredMaxLayoutWidth = max(160, envelopeFrame.width)
        let label = statusLabel.fittingSize
        let button = undoButton.fittingSize
        let gap: CGFloat = 8
        // Under the envelope, and never off the bottom of a small window.
        let top = max(envelopeFrame.minY - 22, 12 + button.height + gap + label.height)
        let labelWidth = min(label.width, max(160, envelopeFrame.width))
        statusLabel.frame = CGRect(
            x: (bounds.midX - labelWidth / 2).rounded(), y: top - label.height, width: labelWidth,
            height: label.height)
        undoButton.frame = CGRect(
            x: (bounds.midX - button.width / 2).rounded(), y: top - label.height - gap - button.height,
            width: button.width, height: button.height)
        window?.invalidateCursorRects(for: self)

        let inset = Self.plateInset
        let line = peekStatus.fittingSize
        let wide = min(line.width, max(0, bounds.width - 48 - inset * 2))
        peekPlate.frame = CGRect(
            x: (bounds.midX - wide / 2 - inset).rounded(), y: 16, width: wide + inset * 2,
            height: line.height + inset * 2)
        peekStatus.frame = CGRect(x: inset, y: inset, width: wide, height: line.height)
    }

    /// The filing toast's corner and inset, for the plate that is its kin.
    private static let plateCornerRadius: CGFloat = 8
    private static let plateInset: CGFloat = 10

    /// How many panels the letter folds into: enough that the packet is
    /// about as wide for its height as an envelope.
    static func panelCount(for size: CGSize) -> Int {
        guard size.width > 0 else { return 2 }
        return min(3, max(2, Int((2.15 * size.height / size.width).rounded())))
    }

    /// How far the eye is from the letter while it folds, in points.
    /// The usual distance suits the compose window at the size it opens
    /// at. A taller panel is seen from proportionally farther away, so
    /// that swinging toward the reader it grows no more than the usual
    /// one does: a large window folds as a small one, only larger.
    static func eyeDistance(forPanelHeight height: CGFloat) -> CGFloat {
        usualEyeDistance * max(1, height / usualPanelHeight)
    }

    private static let usualEyeDistance: CGFloat = 1100
    /// Half the compose window's content at the size it opens at.
    private static let usualPanelHeight: CGFloat = 283

    /// The envelope's size for a letter of `size`: three quarters of the
    /// window wide, and shaped like the folded packet within an
    /// envelope's usual range. Larger text asks for a larger envelope,
    /// as far as the window allows.
    static func envelopeSize(for size: CGSize, textScale: CGFloat = 1) -> CGSize {
        let panelHeight = size.height / CGFloat(panelCount(for: size))
        let packetAspect = panelHeight > 0 ? size.width / panelHeight : 2.2
        let aspects = EnvelopeArt.Geometry.aspects
        let aspect = min(aspects.upperBound, max(aspects.lowerBound, packetAspect))
        let scale = max(1, textScale)
        var width = min(560 * scale, max(340 * scale, size.width * 0.74 * scale))
        width = min(width, max(120, size.width - 48))
        var height = width / aspect
        // Leave room below for the status line and Undo Send.
        let tallest = max(60, size.height - 120)
        if height > tallest {
            height = tallest
            width = height * aspect
        }
        return CGSize(width: width.rounded(), height: height.rounded())
    }

    /// Centered, and a little above the middle: the controls sit under
    /// it.
    static func envelopeFrame(in bounds: CGRect, size: CGSize) -> CGRect {
        CGRect(
            x: (bounds.midX - size.width / 2).rounded(), y: (bounds.midY - size.height / 2 + 26).rounded(),
            width: size.width, height: size.height)
    }

    // MARK: Building

    private func build() {
        let bounds = sceneHost.bounds
        let scale = window?.backingScaleFactor ?? 2
        let palette = scene.palette
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / Self.usualEyeDistance

        desk.frame = bounds
        desk.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        desk.colors = [palette.deskTop.cgColor, palette.deskBottom.cgColor]
        desk.startPoint = CGPoint(x: 0.5, y: 1)
        desk.endPoint = CGPoint(x: 0.5, y: 0)
        root.addSublayer(desk)

        stage.frame = bounds
        stage.sublayerTransform = perspective
        root.addSublayer(stage)

        let envelopeSize = Self.envelopeSize(for: bounds.size, textScale: scene.textScale)
        envelopeFrame = Self.envelopeFrame(in: bounds, size: envelopeSize)
        geometry = EnvelopeArt.Geometry(size: envelopeSize)

        buildSheet(in: bounds)
        buildPacket(scale: scale)
        buildMark(scale: scale)

        peek.frame = bounds
        peek.contents = scene.snapshot
        peek.contentsGravity = .resize
        peek.opacity = 0
        peek.zPosition = 20
        root.addSublayer(peek)
        built = true
        builtSize = bounds.size
        layoutControls()
    }

    /// The letter, cut where it folds. The top panel of two, or the
    /// middle one of three, stays put; the others fold over it.
    private func buildSheet(in bounds: CGRect) {
        sheet.frame = bounds
        let count = Self.panelCount(for: bounds.size)
        let panelHeight = bounds.height / CGFloat(count)
        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / Self.eyeDistance(forPanelHeight: panelHeight)
        sheet.sublayerTransform = perspective
        sheet.shadowColor = NSColor.black.cgColor
        sheet.shadowOpacity = 0
        sheet.shadowRadius = 16
        sheet.shadowOffset = Self.shadowOffset(lamp: Self.restingLamp)
        sheet.shadowPath = CGPath(rect: sheet.bounds, transform: nil)
        stage.addSublayer(sheet)

        let back = paperBack
        panels = []
        for index in 0..<count {
            // Index 0 is the top panel; layer coordinates run upward.
            let frame = CGRect(
                x: 0, y: bounds.height - panelHeight * CGFloat(index + 1), width: bounds.width,
                height: panelHeight)
            // A transform layer keeps its faces in three dimensions, so
            // a panel that has folded over shows its back and hides its
            // front. A plain layer would flatten both and show the
            // front mirrored.
            let layer = CATransformLayer()
            let stationary = count == 2 ? 0 : 1
            var folded: CGFloat = 0
            if index > stationary {
                // Hinged on its top edge; folds up, toward the reader.
                layer.anchorPoint = CGPoint(x: 0.5, y: 1)
                folded = -.pi
                layer.zPosition = 1
            } else if index < stationary {
                // Hinged on its bottom edge; folds down over the rest.
                layer.anchorPoint = CGPoint(x: 0.5, y: 0)
                folded = .pi
                layer.zPosition = 2
            }
            layer.bounds = CGRect(origin: .zero, size: frame.size)
            layer.position = CGPoint(
                x: frame.minX + frame.width * layer.anchorPoint.x,
                y: frame.minY + frame.height * layer.anchorPoint.y)

            let front = CALayer()
            front.frame = layer.bounds
            front.isDoubleSided = false
            if let snapshot = scene.snapshot {
                let rows = CGFloat(snapshot.height) / CGFloat(count)
                front.contents = snapshot.cropping(
                    to: CGRect(
                        x: 0, y: (rows * CGFloat(index)).rounded(), width: CGFloat(snapshot.width),
                        height: rows.rounded()))
            } else {
                front.backgroundColor = back.cgColor
            }
            let reverse = CALayer()
            reverse.frame = layer.bounds
            reverse.isDoubleSided = false
            reverse.backgroundColor = back.cgColor
            reverse.transform = CATransform3DMakeRotation(.pi, 1, 0, 0)
            let shade = CALayer()
            shade.frame = layer.bounds
            shade.backgroundColor = NSColor.black.cgColor
            shade.opacity = 0
            layer.addSublayer(front)
            layer.addSublayer(reverse)
            layer.addSublayer(shade)
            sheet.addSublayer(layer)
            panels.append(Panel(layer: layer, shade: shade, folded: folded))
            if index == stationary {
                packetFrame = Self.scaled(frame, by: Self.liftScale, about: CGPoint(x: bounds.midX, y: bounds.midY))
            }
        }
    }

    /// The letter's back is the envelope's paper, a shade down: folding
    /// wraps the letter in its account's color, and turning it over
    /// brings the lit side round.
    private var paperBack: NSColor {
        Self.blend(scene.palette.paper, .black, scene.palette.isDark ? 0.22 : 0.07)
    }

    /// The envelope and the back of the folded letter, as two faces of
    /// one layer that turns over.
    private func buildPacket(scale: CGFloat) {
        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / Self.usualEyeDistance
        let size = envelopeFrame.size
        packet.bounds = CGRect(origin: .zero, size: size)
        packet.position = CGPoint(x: envelopeFrame.midX, y: envelopeFrame.midY)
        packet.sublayerTransform = perspective
        packet.opacity = 0
        packet.shadowColor = NSColor.black.cgColor
        packet.shadowOpacity = scene.palette.isDark ? 0.55 : 0.30
        packet.shadowRadius = 16
        packet.shadowOffset = Self.shadowOffset(lamp: Self.restingLamp)
        packet.shadowPath = CGPath(
            roundedRect: packet.bounds, cornerWidth: geometry.cornerRadius,
            cornerHeight: geometry.cornerRadius, transform: nil)
        stage.addSublayer(packet)

        paperFace.frame = packet.bounds
        paperFace.isDoubleSided = false
        paperFace.cornerRadius = geometry.cornerRadius
        paperFace.masksToBounds = true
        paperFace.backgroundColor = paperBack.cgColor
        // The back of an envelope: its flap, pressed shut.
        let flap = CAShapeLayer()
        flap.frame = paperFace.bounds
        let seam = CGMutablePath()
        seam.move(to: CGPoint(x: 0, y: size.height))
        seam.addLine(to: CGPoint(x: size.width / 2, y: size.height * 0.38))
        seam.addLine(to: CGPoint(x: size.width, y: size.height))
        flap.path = seam
        flap.fillColor = NSColor.white.withAlphaComponent(scene.palette.isDark ? 0.035 : 0.14).cgColor
        flap.strokeColor = scene.palette.ink.withAlphaComponent(scene.palette.isDark ? 0.20 : 0.16).cgColor
        flap.lineWidth = 1
        flap.lineJoin = .round
        paperFace.addSublayer(flap)
        packet.addSublayer(paperFace)

        envelopeFace.frame = packet.bounds
        envelopeFace.isDoubleSided = false
        envelopeFace.contents = EnvelopeArt.image(
            letter: scene.letter, palette: scene.palette, size: size, scale: scale, logo: scene.logo,
            textScale: scene.textScale)
        envelopeFace.cornerRadius = geometry.cornerRadius
        envelopeFace.masksToBounds = true
        // It starts facing away: the letter's back shows first.
        envelopeFace.transform = CATransform3DMakeRotation(-.pi, 0, 1, 0)
        packet.addSublayer(envelopeFace)

        paperLight.type = .radial
        paperLight.colors = [
            NSColor.white.withAlphaComponent(scene.palette.isDark ? 0.09 : 0.24).cgColor,
            NSColor.white.withAlphaComponent(0).cgColor,
        ]
        paperLight.startPoint = CGPoint(x: 0.5, y: 0.5)
        paperLight.endPoint = CGPoint(x: 1, y: 1)
        paperLight.bounds = CGRect(x: 0, y: 0, width: size.width * 0.95, height: size.width * 0.95)
        envelopeFace.addSublayer(paperLight)
        aimLamp(at: Self.restingLamp, animated: false)
    }

    /// The postmark: dry ink underneath, and over it the wet ink in the
    /// bands it dries in, each with its own gloss.
    private func buildMark(scale: CGFloat) {
        let letter = scene.letter
        let strike = letter.strike
        let die = geometry.die.offsetBy(dx: strike.offset.width, dy: strike.offset.height)
        mark.bounds = CGRect(origin: .zero, size: die.size)
        mark.position = CGPoint(x: die.midX, y: die.midY)
        mark.transform = CATransform3DMakeRotation(strike.angle, 0, 0, 1)
        mark.opacity = 0
        envelopeFace.addSublayer(mark)

        let diameter = die.height
        dieShadow.type = .radial
        dieShadow.colors = [
            NSColor.black.withAlphaComponent(0.34).cgColor, NSColor.black.withAlphaComponent(0).cgColor,
        ]
        dieShadow.startPoint = CGPoint(x: 0.5, y: 0.5)
        dieShadow.endPoint = CGPoint(x: 1, y: 1)
        dieShadow.bounds = CGRect(x: 0, y: 0, width: diameter * 1.5, height: diameter * 1.5)
        dieShadow.position = CGPoint(
            x: geometry.ringCenter.x + strike.offset.width, y: geometry.ringCenter.y + strike.offset.height)
        dieShadow.opacity = 0
        envelopeFace.insertSublayer(dieShadow, below: mark)

        stampDevice.frame = geometry.stamp
        stampDevice.contents = EnvelopeArt.stampDevice(
            letter: letter, palette: scene.palette, geometry: geometry, scale: scale, logo: scene.logo)
        envelopeFace.addSublayer(stampDevice)

        guard
            let coverage = PostmarkDie.coverage(
                text: PostmarkText(letter: letter),
                cancellation: PostmarkDie.cancellation(for: letter.accountName), height: diameter,
                scale: scale)
        else { return }
        let plate = InkPlate(coverage: coverage, ringDiameter: coverage.height, seed: letter.seed)
        let ink = scene.palette.ink
        // Wet ink is darker than dry ink. White ink can't get whiter, so
        // in Dark Mode the wet ink sits a step toward the paper and its
        // gloss is what shines.
        let wetInk = scene.palette.isDark ? Self.blend(ink, scene.palette.paper, 0.30) : ink
        // Across the stamp the mark is in whichever ink still shows
        // there once dry, at that ink's full strength: the cancellation
        // tells accounts apart by shape, so it must not fade out.
        let crossing = InkPlate.Overprint(
            mask: plate.mask(
                over: geometry.stamp, dieSize: die.size, center: CGPoint(x: die.midX, y: die.midY),
                angle: strike.angle),
            color: scene.palette.overprintInk)

        let dry = CALayer()
        dry.frame = mark.bounds
        dry.contents = plate.dryImage(color: scene.palette.driedInk, overprint: crossing)
        mark.addSublayer(dry)

        wetBands = []
        glossSpots = []
        let glossSide = diameter * 1.05
        for band in 0..<InkPlate.bandCount {
            guard let image = plate.wetImage(band: band, color: wetInk, overprint: crossing) else { continue }
            let group = CALayer()
            group.frame = mark.bounds
            let wet = CALayer()
            wet.frame = mark.bounds
            wet.contents = image
            group.addSublayer(wet)

            // The gloss shows only through this band's own ink, so it
            // dies with the band.
            let clip = CALayer()
            clip.frame = mark.bounds
            let mask = CALayer()
            mask.frame = mark.bounds
            mask.contents = image
            clip.mask = mask
            let spot = CAGradientLayer()
            spot.type = .radial
            // A hot core and a wide skirt, as wet ink catches a lamp.
            spot.colors = [
                NSColor.white.withAlphaComponent(scene.palette.isDark ? 1 : 0.86).cgColor,
                NSColor.white.withAlphaComponent(scene.palette.isDark ? 0.5 : 0.30).cgColor,
                NSColor.white.withAlphaComponent(0).cgColor,
            ]
            spot.locations = [0, 0.3, 1]
            spot.startPoint = CGPoint(x: 0.5, y: 0.5)
            spot.endPoint = CGPoint(x: 1, y: 1)
            spot.bounds = CGRect(x: 0, y: 0, width: glossSide, height: glossSide)
            spot.position = restingLight
            clip.addSublayer(spot)
            group.addSublayer(clip)
            mark.addSublayer(group)
            wetBands.append(group)
            glossSpots.append(spot)
        }
    }

    /// Where the light falls on the ink when the pointer is elsewhere:
    /// the ring's upper left.
    private var restingLight: CGPoint {
        CGPoint(x: mark.bounds.height * 0.30, y: mark.bounds.height * 0.72)
    }

    // MARK: Arriving

    /// Begin the send-off. The view must be in its window and laid out.
    func arrive() {
        layoutSubtreeIfNeeded()
        sceneHost.frame = bounds
        build()
        let animated = !scene.reduceMotion && scene.snapshot != nil
        let impact = animated ? scheduleArrival() : scheduleDissolve()
        let foldSound = animated ? Timing.lift * 0.6 : nil
        arrival = Task { @MainActor [weak self] in
            if let foldSound {
                try? await Task.sleep(for: .seconds(foldSound))
                guard let self, phase == .arriving else { return }
                play(.fold)
                try? await Task.sleep(for: .seconds(max(0, impact - foldSound)))
            } else {
                try? await Task.sleep(for: .seconds(impact))
            }
            guard let self, phase == .arriving else { return }
            play(.strike)
            phase = .held
            // Space went down while the letter was still folding.
            if spaceIsDown { setPeeking(true) }
            if !isPeeking { showControls(true) }
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }
    }

    /// Fold, turn and strike. Answers when the die lands, in seconds
    /// from now.
    private func scheduleArrival() -> CFTimeInterval {
        let clock = Clock(layer: stage)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // Lift: the letter comes off the window.
        clock.animate(sheet, "transform.scale", from: 1, to: Self.liftScale, at: 0, for: Timing.lift, .easeOut)
        clock.animate(
            sheet, "shadowOpacity", from: 0, to: packet.shadowOpacity, at: 0, for: Timing.lift, .easeOut)

        // Fold: the bottom first, then the top over it.
        var cursor = Timing.lift * 0.6
        let foldStart = cursor
        let folding = panels.filter { $0.folded != 0 }.sorted { $0.layer.zPosition < $1.layer.zPosition }
        for panel in folding {
            fold(panel, from: 0, to: panel.folded, at: cursor, for: Timing.fold, clock: clock)
            cursor += Timing.fold - Timing.foldOverlap
        }
        let foldEnd = cursor + Timing.foldOverlap
        let packetInSheet = Self.scaled(
            packetFrame, by: 1 / Self.liftScale, about: CGPoint(x: sheet.bounds.midX, y: sheet.bounds.midY))
        clock.animate(
            sheet, "shadowPath", from: CGPath(rect: sheet.bounds, transform: nil),
            to: CGPath(rect: packetInSheet, transform: nil), at: foldStart, for: foldEnd - foldStart,
            .easeInEaseOut)

        // Turn: the folded letter turns over and is the envelope.
        clock.set(sheet, "opacity", from: 1, to: 0, at: foldEnd)
        clock.set(packet, "opacity", from: 0, to: 1, at: foldEnd)
        turn(forward: true, at: foldEnd, for: Timing.turn, clock: clock)
        let turnEnd = foldEnd + Timing.turn

        // Strike: the die's shadow closes in, the mark lands, the
        // envelope takes the blow.
        let approach = turnEnd + Timing.pause
        let impact = approach + Timing.approach
        strike(approach: approach, impact: impact, clock: clock)
        dry(from: impact, clock: clock)
        return impact
    }

    /// Reduce Motion, or no letter to fold: the envelope fades in,
    /// already postmarked.
    private func scheduleDissolve() -> CFTimeInterval {
        let clock = Clock(layer: stage)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        paperFace.transform = CATransform3DMakeRotation(.pi, 0, 1, 0)
        envelopeFace.transform = CATransform3DIdentity
        mark.opacity = 1
        clock.animate(sheet, "opacity", from: 1, to: 0, at: 0, for: Timing.dissolve, .easeInEaseOut)
        clock.animate(packet, "opacity", from: 0, to: 1, at: 0, for: Timing.dissolve, .easeInEaseOut)
        dry(from: Timing.dissolve, clock: clock)
        return Timing.dissolve
    }

    private func fold(
        _ panel: Panel, from: CGFloat, to: CGFloat, at start: CFTimeInterval, for duration: CFTimeInterval,
        clock: Clock
    ) {
        clock.animate(panel.layer, "transform.rotation.x", from: from, to: to, at: start, for: duration, .easeInEaseOut)
        // The panel darkens as it swings through the light.
        let shade = CAKeyframeAnimation(keyPath: "opacity")
        shade.values = [0, 0.26, 0.05]
        shade.keyTimes = [0, 0.5, 1]
        if to == 0 { shade.values = [0.05, 0.26, 0] }
        clock.add(shade, to: panel.shade, at: start, for: duration, final: to == 0 ? 0 : 0.05)
    }

    /// Turn the packet over: forward shows the envelope, backward the
    /// letter's back. It moves between where the folded letter lies and
    /// where the envelope rests as it turns.
    private func turn(forward: Bool, at start: CFTimeInterval, for duration: CFTimeInterval, clock: Clock) {
        let size = envelopeFrame.size
        let folded = (
            position: CGPoint(x: packetFrame.midX, y: packetFrame.midY),
            scaleX: packetFrame.width / max(1, size.width), scaleY: packetFrame.height / max(1, size.height)
        )
        let resting = CGPoint(x: envelopeFrame.midX, y: envelopeFrame.midY)
        let here = packet.position
        let timing = CAMediaTimingFunctionName.easeInEaseOut
        if forward {
            clock.animate(packet, "position", from: folded.position, to: resting, at: start, for: duration, timing)
            clock.animate(packet, "transform.scale.x", from: folded.scaleX, to: 1, at: start, for: duration, timing)
            clock.animate(packet, "transform.scale.y", from: folded.scaleY, to: 1, at: start, for: duration, timing)
            clock.animate(paperFace, "transform.rotation.y", from: 0, to: CGFloat.pi, at: start, for: duration, timing)
            clock.animate(
                envelopeFace, "transform.rotation.y", from: -CGFloat.pi, to: 0, at: start, for: duration, timing)
        } else {
            clock.animate(packet, "position", from: here, to: folded.position, at: start, for: duration, timing)
            clock.animate(packet, "transform.scale.x", from: 1, to: folded.scaleX, at: start, for: duration, timing)
            clock.animate(packet, "transform.scale.y", from: 1, to: folded.scaleY, at: start, for: duration, timing)
            clock.animate(paperFace, "transform.rotation.y", from: CGFloat.pi, to: 0, at: start, for: duration, timing)
            clock.animate(
                envelopeFace, "transform.rotation.y", from: 0, to: -CGFloat.pi, at: start, for: duration, timing)
        }
        // Edge on, the packet casts a sliver of shadow, and a faint one.
        // The widths follow the turn's own easing.
        let radius = geometry.cornerRadius
        func cast(_ fraction: CGFloat) -> CGPath {
            CGPath(
                roundedRect: packet.bounds.insetBy(dx: size.width * (1 - fraction) / 2, dy: 0),
                cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        let outline = CAKeyframeAnimation(keyPath: "shadowPath")
        outline.values = [cast(1), cast(0.92), cast(0.05), cast(0.92), cast(1)]
        outline.keyTimes = [0, 0.25, 0.5, 0.75, 1]
        clock.add(outline, to: packet, at: start, for: duration, final: cast(1))
        let shadow = CAKeyframeAnimation(keyPath: "shadowOpacity")
        shadow.values = [packet.shadowOpacity, packet.shadowOpacity * 0.2, packet.shadowOpacity]
        shadow.keyTimes = [0, 0.5, 1]
        clock.add(shadow, to: packet, at: start, for: duration, final: packet.shadowOpacity)
    }

    private func strike(approach: CFTimeInterval, impact: CFTimeInterval, clock: Clock) {
        let closing = CAKeyframeAnimation(keyPath: "opacity")
        closing.values = [0, 1, 0]
        closing.keyTimes = [0, 0.96, 1]
        clock.add(closing, to: dieShadow, at: approach, for: impact - approach + 0.004, final: 0)
        clock.animate(dieShadow, "transform.scale", from: 1.5, to: 0.9, at: approach, for: impact - approach, .easeIn)

        clock.set(mark, "opacity", from: 0, to: 1, at: impact)
        clock.animate(mark, "transform.scale", from: 1.05, to: 1, at: impact, for: 0.07, .easeOut)

        // The envelope gives under the blow and comes back.
        let thump = CAKeyframeAnimation(keyPath: "transform.translation.y")
        thump.values = [0, -3.5, 1.2, 0]
        thump.keyTimes = [0, 0.16, 0.55, 1]
        thump.timingFunctions = [
            CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
        ]
        clock.add(thump, to: packet, at: impact, for: Timing.settle, final: 0)
        let jolt = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        jolt.values = [0, -0.007, 0.002, 0]
        jolt.keyTimes = [0, 0.16, 0.55, 1]
        clock.add(jolt, to: packet, at: impact, for: Timing.settle, final: 0)
        let press = CAKeyframeAnimation(keyPath: "shadowRadius")
        press.values = [packet.shadowRadius, packet.shadowRadius * 0.6, packet.shadowRadius]
        press.keyTimes = [0, 0.16, 1]
        clock.add(press, to: packet, at: impact, for: Timing.settle, final: packet.shadowRadius)
    }

    /// The ink dries over the whole undo window: each band fades from
    /// wet to dry in its turn, the last one finishing as the hold ends.
    private func dry(from start: CFTimeInterval, clock: Clock) {
        // The hold began when the letter started folding, so the ink has
        // that much less time: it must be dry when Undo Send stops working.
        let hold = max(1, CFTimeInterval(scene.holdSeconds) - start)
        let steps = Double(InkPlate.bandCount + 2)
        for (index, band) in wetBands.enumerated() {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            let begins = Double(index) / steps
            let ends = min(1, Double(index + 3) / steps)
            fade.values = [1, 1, 0, 0]
            fade.keyTimes = [0, NSNumber(value: begins), NSNumber(value: ends), 1]
            clock.add(fade, to: band, at: start, for: hold, final: 0)
        }
    }

    // MARK: Holding

    /// What the status line says while the hold counts down.
    func update(remaining: Int?, undoError: String?, isUndoing: Bool) {
        let text: String
        if isUndoing {
            text = "Undoing Send…"
        } else if let remaining {
            text = undoError.map { "Sending in \(remaining) s. Couldn't undo: \($0)" } ?? "Sending in \(remaining) s"
        } else {
            text = statusLabel.stringValue
        }
        undoButton.isEnabled = !isUndoing && (phase == .held || phase == .arriving)
        // An Undo Send that failed leaves the hold running: put back an
        // envelope that was pulled down to ask for it.
        if !isUndoing, pullStart == nil, phase == .held { settleEnvelope() }
        guard statusLabel.stringValue != text else { return }
        statusLabel.stringValue = text
        peekStatus.stringValue = text
        needsLayout = true
    }

    private func showControls(_ shown: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = scene.reduceMotion ? 0 : 0.12
            statusLabel.animator().alphaValue = shown ? 1 : 0
            undoButton.animator().alphaValue = shown ? 1 : 0
        }
    }

    @objc func undo(_ sender: Any?) { requestUndo() }

    private func requestUndo() {
        guard phase == .held || phase == .arriving else { return }
        onUndo?()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(undo(_:)) else { return true }
        menuItem.title = "Undo Send"
        return phase == .held || phase == .arriving
    }

    override var acceptsFirstResponder: Bool { true }

    /// Undo Send can be clicked only where it can be seen: faded out for
    /// the arrival, a pull or the letter showing through, it takes no
    /// clicks. Escape still reaches it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit === undoButton, undoButton.alphaValue < 0.5 { return self }
        return hit
    }

    /// A sound goes with what is on screen: a window that is closed,
    /// minimized or hidden makes none.
    private func play(_ cue: SendOffSound.Cue) {
        guard let window, window.isVisible, !window.isMiniaturized else { return }
        playSound(cue)
    }

    // MARK: Looking inside

    /// Space shows the letter as it was for as long as it is held, the
    /// way it looks inside a file in the Finder: the envelope hides the
    /// message's text, and reading it again should not take an undo.
    override func keyDown(with event: NSEvent) {
        guard Self.isPlainSpace(event) else { return super.keyDown(with: event) }
        // The key may still be down when the envelope goes.
        SpaceHold.begin(event)
        spaceIsDown = true
        setPeeking(true)
    }

    override func keyUp(with event: NSEvent) {
        guard event.charactersIgnoringModifiers == " " else { return super.keyUp(with: event) }
        SpaceHold.end()
        spaceIsDown = false
        setPeeking(false)
    }

    private static func isPlainSpace(_ event: NSEvent) -> Bool {
        event.charactersIgnoringModifiers == " "
            && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }

    /// A key that goes up elsewhere must not leave the letter showing.
    override func resignFirstResponder() -> Bool {
        spaceIsDown = false
        setPeeking(false)
        return super.resignFirstResponder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        guard let window else {
            // Taken out of its window in mid-pull: no mouse-up will come.
            endPull()
            return
        }
        center.addObserver(
            self, selector: #selector(windowResignedKey(_:)), name: NSWindow.didResignKeyNotification,
            object: window)
        center.addObserver(
            self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: window)
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        spaceIsDown = false
        setPeeking(false)
    }

    /// A window that closes under the hand sends no mouse-up either.
    @objc private func windowWillClose(_ notification: Notification) { endPull() }

    private func setPeeking(_ peeking: Bool) {
        guard peeking != isPeeking else { return }
        // Only a settled envelope opens, and only onto a picture that
        // still fits the window.
        if peeking {
            guard phase == .held, pullStart == nil, scene.snapshot != nil, builtSize == bounds.size else { return }
        }
        isPeeking = peeking
        window?.invalidateCursorRects(for: self)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        peek.opacity = peeking ? 1 : 0
        CATransaction.commit()
        peekPlate.isHidden = !peeking
        guard phase == .held else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            statusLabel.animator().alphaValue = peeking ? 0 : 1
            undoButton.animator().alphaValue = peeking ? 0 : 1
        }
    }

    // MARK: The light and the pull

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        moveLight(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        guard !scene.reduceMotion else { return }
        setLight(restingLight, animated: true)
        aimLamp(at: Self.restingLamp, animated: true)
    }

    /// The pointer is the lamp: wet ink shines where it is, the paper
    /// brightens under it, and the envelope's shadow falls away from it.
    private func moveLight(to point: CGPoint) {
        guard phase == .held, !scene.reduceMotion else { return }
        setLight(mark.convert(point, from: root), animated: false)
        let size = envelopeFrame.size
        guard size.width > 0, size.height > 0 else { return }
        aimLamp(
            at: CGPoint(
                x: (point.x - envelopeFrame.midX) / (size.width / 2),
                y: (point.y - envelopeFrame.midY) / (size.height / 2)),
            animated: false)
    }

    private func setLight(_ point: CGPoint, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.25)
        for spot in glossSpots { spot.position = point }
        CATransaction.commit()
    }

    /// Where the lamp stands with the pointer elsewhere, in envelope
    /// half-sizes from its center: up and to the left, as the paper's
    /// own shading has it.
    private static let restingLamp = CGPoint(x: -0.45, y: 0.7)

    /// How far the shadow shifts for a lamp one half-size off center.
    private static let shadowReach = CGSize(width: 7, height: 5)

    /// A shadow falls away from the lamp, and always a little downward.
    private static func shadowOffset(lamp: CGPoint) -> CGSize {
        CGSize(width: -lamp.x * shadowReach.width, height: -7 - lamp.y * shadowReach.height)
    }

    /// Stand the lamp at `unit`, in envelope half-sizes from its center.
    private func aimLamp(at unit: CGPoint, animated: Bool) {
        let size = envelopeFrame.size
        let x = min(1.6, max(-1.6, unit.x))
        let y = min(1.6, max(-1.6, unit.y))
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.25)
        paperLight.position = CGPoint(x: size.width / 2 * (1 + x), y: size.height / 2 * (1 + y))
        packet.shadowOffset = Self.shadowOffset(lamp: CGPoint(x: x, y: y))
        CATransaction.commit()
    }

    /// The open hand offers the pull, which a peek doesn't take.
    override func resetCursorRects() {
        super.resetCursorRects()
        if phase == .held, !isPeeking { addCursorRect(envelopeFrame, cursor: .openHand) }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard phase == .held, !isPeeking, envelopeFrame.contains(point) else { return }
        // Caught in mid-spring, the envelope is in the hand: a spring
        // left running would hold it against the pull.
        packet.removeAnimation(forKey: "settle")
        pullStart = point
        NSCursor.closedHand.push()
    }

    /// Let go of the envelope, wherever the pull had got to. Answers
    /// where the pull began, if there was one.
    @discardableResult
    private func endPull() -> CGPoint? {
        guard let start = pullStart else { return nil }
        pullStart = nil
        pullArmed = false
        NSCursor.pop()
        return start
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pullStart, phase == .held else { return }
        let point = convert(event.locationInWindow, from: nil)
        // Only downward, and with some resistance: the envelope is
        // being pulled back, not carried around.
        let pulled = max(0, pullStart.y - point.y)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        packet.position = CGPoint(x: envelopeFrame.midX, y: envelopeFrame.midY - pulled * 0.6)
        CATransaction.commit()
        // The controls give way as the envelope comes down over them,
        // and a trackpad ticks where letting go will undo.
        let progress = min(1, pulled / Self.pullThreshold)
        statusLabel.alphaValue = 1 - progress
        undoButton.alphaValue = 1 - progress
        let armed = pulled >= Self.pullThreshold
        if armed != pullArmed {
            pullArmed = armed
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
        moveLight(to: point)
    }

    override func mouseUp(with event: NSEvent) {
        // An envelope already leaving or returning has let go by itself.
        guard let start = endPull() else { return }
        let point = convert(event.locationInWindow, from: nil)
        if phase == .held, start.y - point.y >= Self.pullThreshold {
            requestUndo()
            // While the undo is asked for, the envelope rests where
            // "Undoing Send…" can be read; one already returning
            // doesn't.
            settleEnvelope()
            return
        }
        settleEnvelope()
    }

    /// Let go short of the threshold: the envelope springs back.
    private func settleEnvelope() {
        // Only a resting envelope springs back; one that is leaving or
        // returning is on its own way.
        guard phase == .held else { return }
        let resting = CGPoint(x: envelopeFrame.midX, y: envelopeFrame.midY)
        if !isPeeking, undoButton.alphaValue < 1 { showControls(true) }
        guard packet.position != resting else { return }
        let spring = CASpringAnimation(keyPath: "position")
        spring.fromValue = packet.position
        spring.toValue = resting
        spring.damping = 18
        spring.stiffness = 260
        spring.duration = scene.reduceMotion ? 0.01 : spring.settlingDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        packet.position = resting
        packet.add(spring, forKey: "settle")
        CATransaction.commit()
    }

    // MARK: Leaving

    /// Undo Send: the envelope turns back over and the letter unfolds
    /// into the window. Returns once the letter lies where the content
    /// is, so the caller can swap the real content in unseen.
    func returnLetter() async {
        guard phase == .held || phase == .arriving else { return }
        let settled = phase == .held
        phase = .returning
        arrival?.cancel()
        endPull()
        showControls(false)
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        // A letter already showing through has nothing left to unfold.
        if isPeeking {
            isPeeking = false
            peekPlate.isHidden = true
            phase = .gone
            return
        }
        // A window resized under the envelope no longer matches the
        // letter's picture, so that letter can't unfold into it.
        guard settled, !scene.reduceMotion, scene.snapshot != nil, builtSize == bounds.size else {
            await dissolveToLetter()
            return
        }
        let clock = Clock(layer: stage)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        packet.removeAnimation(forKey: "settle")
        turn(forward: false, at: 0, for: Timing.returnTurn, clock: clock)
        clock.set(packet, "opacity", from: 1, to: 0, at: Timing.returnTurn)
        clock.set(sheet, "opacity", from: 0, to: 1, at: Timing.returnTurn)

        var cursor = Timing.returnTurn
        let unfolding = panels.filter { $0.folded != 0 }.sorted { $0.layer.zPosition > $1.layer.zPosition }
        for panel in unfolding {
            fold(panel, from: panel.folded, to: 0, at: cursor, for: Timing.returnFold, clock: clock)
            cursor += Timing.returnFold - Timing.foldOverlap
        }
        let unfolded = cursor + Timing.foldOverlap
        let packetInSheet = Self.scaled(
            packetFrame, by: 1 / Self.liftScale, about: CGPoint(x: sheet.bounds.midX, y: sheet.bounds.midY))
        clock.animate(
            sheet, "shadowPath", from: CGPath(rect: packetInSheet, transform: nil),
            to: CGPath(rect: sheet.bounds, transform: nil), at: Timing.returnTurn,
            for: unfolded - Timing.returnTurn, .easeInEaseOut)
        clock.animate(
            sheet, "transform.scale", from: Self.liftScale, to: 1, at: unfolded - Timing.lower * 0.5,
            for: Timing.lower, .easeIn)
        clock.animate(
            sheet, "shadowOpacity", from: packet.shadowOpacity, to: 0, at: unfolded - Timing.lower * 0.5,
            for: Timing.lower, .easeIn)
        CATransaction.commit()
        play(.unfold)
        try? await Task.sleep(for: .seconds(unfolded + Timing.lower * 0.5))
        phase = .gone
    }

    /// The plain way back: the letter fades in over everything and the
    /// envelope out, each from where it shows: a letter still folding
    /// is already in sight, and the envelope may not be yet. Without a
    /// picture of the letter that still fits the window, both fade out
    /// and the editor takes their place.
    private func dissolveToLetter() async {
        let clock = Clock(layer: stage)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let letterShows = (sheet.presentation() ?? sheet).opacity
        let envelopeShows = (packet.presentation() ?? packet).opacity
        if scene.snapshot != nil, builtSize == bounds.size {
            for panel in panels {
                panel.layer.removeAllAnimations()
                panel.shade.removeAllAnimations()
                panel.layer.transform = CATransform3DIdentity
                panel.shade.opacity = 0
            }
            sheet.removeAllAnimations()
            sheet.transform = CATransform3DIdentity
            sheet.shadowOpacity = 0
            sheet.zPosition = 10
            clock.animate(sheet, "opacity", from: letterShows, to: 1, at: 0, for: Timing.dissolve, .easeInEaseOut)
            clock.animate(
                packet, "opacity", from: envelopeShows, to: 0, at: 0, for: Timing.dissolve, .easeInEaseOut)
        } else {
            clock.animate(packet, "opacity", from: envelopeShows, to: 0, at: 0, for: Timing.dissolve, .easeInEaseOut)
            // A letter caught folding, in a window resized since, goes too.
            clock.animate(sheet, "opacity", from: letterShows, to: 0, at: 0, for: Timing.dissolve, .easeInEaseOut)
        }
        CATransaction.commit()
        try? await Task.sleep(for: .seconds(Timing.dissolve))
        phase = .gone
    }

    /// The hold ended: the envelope leaves through the top of the
    /// window. Returns once it is out of sight.
    func depart() async {
        guard phase == .held || phase == .arriving else { return }
        phase = .departing
        arrival?.cancel()
        endPull()
        setPeeking(false)
        showControls(false)
        needsLayout = true
        window?.invalidateCursorRects(for: self)
        let clock = Clock(layer: stage)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        packet.removeAnimation(forKey: "settle")
        if scene.reduceMotion {
            clock.animate(packet, "opacity", from: 1, to: 0, at: 0, for: Timing.dissolve, .easeInEaseOut)
        } else {
            let here = packet.position
            let rise = sceneHost.bounds.height - packet.frame.minY + 60
            clock.animate(
                packet, "position", from: here, to: CGPoint(x: here.x + 14, y: here.y + rise), at: 0,
                for: Timing.departure, .easeIn)
            clock.animate(packet, "transform.rotation.z", from: 0, to: -0.05, at: 0, for: Timing.departure, .easeIn)
        }
        CATransaction.commit()
        play(.depart)
        try? await Task.sleep(for: .seconds(scene.reduceMotion ? Timing.dissolve : Timing.departure))
        phase = .gone
    }

    // MARK: Helpers

    private static func scaled(_ rect: CGRect, by scale: CGFloat, about center: CGPoint) -> CGRect {
        CGRect(
            x: center.x + (rect.minX - center.x) * scale, y: center.y + (rect.minY - center.y) * scale,
            width: rect.width * scale, height: rect.height * scale)
    }

    /// `first` moved `amount` of the way to `second`, in sRGB.
    static func blend(_ first: NSColor, _ second: NSColor, _ amount: CGFloat) -> NSColor {
        guard let a = first.usingColorSpace(.sRGB), let b = second.usingColorSpace(.sRGB) else { return first }
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * amount }
        return NSColor(
            srgbRed: mix(a.redComponent, b.redComponent), green: mix(a.greenComponent, b.greenComponent),
            blue: mix(a.blueComponent, b.blueComponent), alpha: mix(a.alphaComponent, b.alphaComponent))
    }

    /// Schedules animations against one shared start. Each layer's model
    /// value is set to where its animation ends, and the animation holds
    /// its first value until it begins, so nothing snaps before or
    /// after.
    private struct Clock {
        let layer: CALayer
        let start: CFTimeInterval

        @MainActor
        init(layer: CALayer) {
            self.layer = layer
            start = layer.convertTime(CACurrentMediaTime(), from: nil)
        }

        @MainActor
        func animate(
            _ target: CALayer, _ keyPath: String, from: Any, to: Any, at delay: CFTimeInterval,
            for duration: CFTimeInterval, _ timing: CAMediaTimingFunctionName
        ) {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = to
            animation.timingFunction = CAMediaTimingFunction(name: timing)
            add(animation, to: target, at: delay, for: duration, final: to)
        }

        /// Change a value at one instant.
        @MainActor
        func set(_ target: CALayer, _ keyPath: String, from: Any, to: Any, at delay: CFTimeInterval) {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = from
            animation.toValue = from
            // Holds `from` up to `delay`; the model's `to` shows after.
            add(animation, to: target, at: 0, for: max(0.001, delay), final: to)
        }

        @MainActor
        func add(
            _ animation: CAPropertyAnimation, to target: CALayer, at delay: CFTimeInterval,
            for duration: CFTimeInterval, final: Any
        ) {
            guard let keyPath = animation.keyPath else { return }
            animation.beginTime = start + delay
            animation.duration = max(0.001, duration)
            animation.fillMode = .backwards
            target.setValue(final, forKeyPath: keyPath)
            target.add(animation, forKey: keyPath)
        }
    }
}

/// The envelope for accessibility clients: an image with a label. It
/// takes no clicks, so the pull lands on the stage beneath it.
@MainActor
final class EnvelopeElement: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier("composeSendOffEnvelope")
    }

    required init?(coder: NSCoder) { fatalError("EnvelopeElement is built in code") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
