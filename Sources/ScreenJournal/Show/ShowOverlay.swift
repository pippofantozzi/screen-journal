import AppKit
import JournalCore

/// A clear sheet over every display while a Show & Tell records. Her apps take every click as usual;
/// while she holds ⇧ alone the sheet takes the mouse instead, and a drag leaves ink, a click a pin.
@MainActor
final class ShowOverlay {
    private var panels: [NSPanel] = []
    private var shiftWatch: Timer?

    func show(onBegin: @escaping () -> Void, onMark: @escaping (Show.Mark) -> Void) {
        hide()
        panels = NSScreen.screens.map { screen in
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            // Just under the pill, whose buttons stay clickable while ⇧ is down.
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.contentView = InkView(frame: CGRect(origin: .zero, size: screen.frame.size), onBegin: onBegin, onMark: onMark)
            panel.orderFrontRegardless()
            return panel
        }
        // Polled, not monitored: reading the modifier keys needs no Accessibility grant.
        let watch = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.followShift() }
        }
        RunLoop.main.add(watch, forMode: .common)
        shiftWatch = watch
    }

    /// The gesture is over: its ink gets the frame's number, then fades.
    func settle(number: Int) {
        for panel in panels { (panel.contentView as? InkView)?.settle(number: number) }
    }

    func hide() {
        shiftWatch?.invalidate()
        shiftWatch = nil
        panels.forEach { $0.orderOut(nil) }
        panels = []
    }

    private func followShift() {
        let held = NSEvent.modifierFlags.intersection([.shift, .command, .option, .control]) == .shift
        for panel in panels {
            guard let ink = panel.contentView as? InkView else { continue }
            let takesMouse = held || ink.isDrawing
            if panel.ignoresMouseEvents == takesMouse {
                panel.ignoresMouseEvents = !takesMouse
                ink.isArmed = takesMouse
            }
        }
    }
}

/// Global points as the window server measures them, from the top left of the main display; AppKit measures from its bottom left.
enum ScreenSpace {
    static func windowServer(_ appKit: CGPoint) -> CGPoint {
        CGPoint(x: appKit.x, y: (NSScreen.screens.first?.frame.height ?? 0) - appKit.y)
    }
}

private final class InkView: NSView {
    private let onBegin: () -> Void
    private let onMark: (Show.Mark) -> Void
    private var drawing: (points: [CGPoint], layer: CAShapeLayer)?
    /// Ink of the gesture still open, waiting for its number.
    private var unsettled: [CAShapeLayer] = []

    var isDrawing: Bool { drawing != nil }

    /// A window passes clicks through wherever it is fully clear, so a held ⇧ lays the faintest tint to catch them.
    var isArmed = false {
        didSet { layer?.backgroundColor = isArmed ? CGColor(gray: 0, alpha: 0.02) : nil }
    }

    init(frame: CGRect, onBegin: @escaping () -> Void, onMark: @escaping (Show.Mark) -> Void) {
        self.onBegin = onBegin
        self.onMark = onMark
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let ink = CAShapeLayer()
        ink.fillColor = nil
        ink.strokeColor = ShowInk.color
        ink.lineWidth = ShowInk.width
        ink.lineCap = .round
        ink.lineJoin = .round
        ink.shadowColor = ShowInk.halo
        ink.shadowOpacity = 1
        ink.shadowRadius = 1.5
        ink.shadowOffset = .zero
        layer?.addSublayer(ink)
        drawing = ([point], ink)
        redraw()
        onBegin()
    }

    override func mouseDragged(with event: NSEvent) {
        drawing?.points.append(convert(event.locationInWindow, from: nil))
        redraw()
    }

    override func mouseUp(with event: NSEvent) {
        guard let (points, ink) = drawing, let window else { return }
        drawing = nil
        unsettled.append(ink)
        onMark(Show.Mark(points: points.map { ScreenSpace.windowServer(window.convertPoint(toScreen: $0)) }))
    }

    private func redraw() {
        guard let (points, ink) = drawing else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ink.path = ShowInk.path(of: Show.Mark(points: points))
        CATransaction.commit()
    }

    func settle(number: Int) {
        guard let last = unsettled.last, let box = last.path?.boundingBoxOfPath else { return }
        let badge = Self.badge(number)
        badge.position = CGPoint(x: box.maxX + 14, y: box.maxY + 14)
        layer?.addSublayer(badge)
        let fading = unsettled + [badge]
        unsettled = []
        CATransaction.begin()
        CATransaction.setCompletionBlock { fading.forEach { $0.removeFromSuperlayer() } }
        for layer in fading {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.beginTime = CACurrentMediaTime() + 0.5
            fade.duration = 0.5
            fade.fillMode = .both
            fade.isRemovedOnCompletion = false
            layer.add(fade, forKey: "fade")
        }
        CATransaction.commit()
    }

    private static func badge(_ number: Int) -> CALayer {
        let side: CGFloat = 22
        let badge = CATextLayer()
        badge.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        badge.cornerRadius = side / 2
        badge.backgroundColor = ShowInk.color
        badge.string = NSAttributedString(string: "\(number)", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .bold),
            .foregroundColor: NSColor.white,
            .baselineOffset: -2,
        ])
        badge.alignmentMode = .center
        badge.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        return badge
    }
}
