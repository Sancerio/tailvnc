import SwiftUI
import UIKit

enum PointerMode: String {
    /// The whole screen is a trackpad that moves the remote pointer.
    case trackpad
    /// Taps land where the finger is.
    case touch
}

/// Lets SwiftUI controls drive the UIKit canvas.
@MainActor
final class CanvasController: ObservableObject {
    @Published fileprivate(set) var isZoomed = false
    fileprivate weak var view: RemoteCanvasView?

    func toggleZoom() { view?.toggleZoom() }
}

struct RemoteCanvas: UIViewRepresentable {
    let session: RemoteSessionModel
    let controller: CanvasController
    let pointerMode: PointerMode
    let reverseScrolling: Bool

    func makeUIView(context: Context) -> RemoteCanvasView {
        let view = RemoteCanvasView(session: session, controller: controller)
        view.pointerMode = pointerMode
        view.reverseScrolling = reverseScrolling
        return view
    }

    func updateUIView(_ view: RemoteCanvasView, context: Context) {
        view.pointerMode = pointerMode
        view.reverseScrolling = reverseScrolling
    }
}

/// Draws the remote screen and turns touches into pointer events.
final class RemoteCanvasView: UIView, UIGestureRecognizerDelegate {
    var pointerMode: PointerMode = .trackpad {
        didSet {
            guard pointerMode != oldValue else { return }
            layoutScreen()
            if pointerMode == .trackpad { revealPointer() }
        }
    }
    var reverseScrolling = false

    private let session: RemoteSessionModel
    private let controller: CanvasController
    private let screenLayer = CALayer()
    private let pointerLayer = CALayer()

    private var scale: CGFloat = 1
    private var offset: CGSize = .zero
    private var pointer: CGPoint = .zero
    private var laidOutRemoteSize: CGSize = .zero
    private var laidOutBounds: CGSize = .zero

    private enum TwoFingerIntent { case undecided, scroll, zoom }
    private var twoFingerIntent: TwoFingerIntent = .undecided
    private var pinchStartScale: CGFloat = 1
    private var pinchStartOffset: CGSize = .zero
    private var pinchAnchor: CGPoint = .zero
    private var panStartOffset: CGSize = .zero
    private var oneFingerScrolls = false
    private var lastTranslation: CGPoint = .zero
    private var scrollPoint: CGPoint = .zero
    private var scrollRemainder: CGPoint = .zero
    private var scrollVelocity: CGPoint = .zero
    private var momentumLink: CADisplayLink?
    private var isDragging = false
    private var holdStart: CGPoint = .zero
    private var holdLast: CGPoint = .zero
    private var lastTap: (time: CFTimeInterval, location: CGPoint, remote: CGPoint)?
    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    /// Finger travel, in points, for one step of the remote scroll wheel.
    private static let scrollStep: CGFloat = 14

    init(session: RemoteSessionModel, controller: CanvasController) {
        self.session = session
        self.controller = controller
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true
        isAccessibilityElement = true
        accessibilityLabel = "Remote desktop"
        accessibilityIdentifier = "remoteViewport"
        accessibilityTraits = .allowsDirectInteraction

        screenLayer.minificationFilter = .trilinear
        screenLayer.minificationFilterBias = -0.5
        pointerLayer.shadowOpacity = 0.4
        pointerLayer.shadowRadius = 1.5
        pointerLayer.shadowOffset = CGSize(width: 0, height: 1)
        layer.addSublayer(screenLayer)
        layer.addSublayer(pointerLayer)
        installGestures()

        controller.view = self
        session.onFrame = { [weak self] in self?.frameChanged() }
        session.onCursor = { [weak self] in self?.layoutPointer() }
        frameChanged()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopMomentum() }
    }

    // MARK: Layout

    private var fittedRect: CGRect {
        RemoteViewport.fittedRect(remoteSize: session.remoteSize, in: bounds.size)
    }

    private var screenRect: CGRect {
        RemoteViewport.transformedRect(fittedRect, scale: scale, offset: offset)
    }

    private var pointsPerPixel: CGFloat {
        session.remoteSize.width > 0 ? screenRect.width / session.remoteSize.width : 1
    }

    private var maximumScale: CGFloat {
        RemoteViewport.maximumScale(
            fittedWidth: fittedRect.width,
            remoteWidth: session.remoteSize.width
        )
    }

    private func frameChanged() {
        withoutAnimation { screenLayer.contents = session.frame }
        guard session.remoteSize != laidOutRemoteSize else { return }
        laidOutRemoteSize = session.remoteSize
        pointer = CGPoint(x: session.remoteSize.width / 2, y: session.remoteSize.height / 2)
        setZoom(1, offset: .zero)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutBounds else { return }
        // The canvas shrinks for the keyboard and rotates. Keep text the size it
        // was, and keep the place being worked on in view.
        let previousFit = RemoteViewport.fittedRect(remoteSize: session.remoteSize, in: laidOutBounds).width
        laidOutBounds = bounds.size
        let fit = fittedRect.width
        let isZoomed = scale > 1.01 && previousFit > 0 && fit > 0
        setZoom(isZoomed ? scale * previousFit / fit : 1, offset: offset)
        revealPointer()
    }

    private func setZoom(_ newScale: CGFloat, offset newOffset: CGSize) {
        scale = min(max(newScale, RemoteViewport.minimumScale), maximumScale)
        offset = RemoteViewport.clampedOffset(
            newOffset,
            displayRect: fittedRect,
            scale: scale,
            available: bounds.size
        )
        layoutScreen()
        let zoomed = scale > 1.01
        if controller.isZoomed != zoomed {
            // Layout can run inside a SwiftUI update, where publishing is not allowed.
            DispatchQueue.main.async { [controller] in controller.isZoomed = zoomed }
        }
    }

    private func layoutScreen() {
        withoutAnimation {
            screenLayer.frame = screenRect
            // Show real pixels once they are larger than the screen's own.
            screenLayer.magnificationFilter = pointsPerPixel * traitCollection.displayScale > 3 ? .nearest : .linear
        }
        layoutPointer()
    }

    private func layoutPointer() {
        let rect = screenRect
        let position = CGPoint(
            x: rect.minX + pointer.x * pointsPerPixel,
            y: rect.minY + pointer.y * pointsPerPixel
        )
        withoutAnimation {
            pointerLayer.isHidden = session.frame == nil
            if let cursor = session.cursor, let image = cursor.image {
                // Stay visible when the desktop is scaled far down.
                let size = max(pointsPerPixel, 15 / max(cursor.size.height, 1))
                pointerLayer.contents = image
                pointerLayer.frame = CGRect(
                    x: position.x - cursor.hotspot.x * size,
                    y: position.y - cursor.hotspot.y * size,
                    width: cursor.size.width * size,
                    height: cursor.size.height * size
                )
            } else if pointerMode == .trackpad {
                pointerLayer.contents = Self.arrow.cgImage
                pointerLayer.frame = CGRect(origin: position, size: Self.arrow.size)
            } else {
                pointerLayer.isHidden = true
            }
        }
    }

    private func revealPointer() {
        guard scale > 1.01 else { return }
        let rect = screenRect
        let location = CGPoint(
            x: rect.minX + pointer.x * pointsPerPixel,
            y: rect.minY + pointer.y * pointsPerPixel
        )
        setZoom(scale, offset: RemoteViewport.offsetRevealing(
            location,
            offset: offset,
            available: bounds.size,
            margin: 48
        ))
    }

    /// After zooming in somewhere, that is where the pointer is wanted.
    private func bringPointerIntoView() {
        guard pointerMode == .trackpad, scale > 1.01 else { return }
        let rect = screenRect
        let visible = rect.intersection(bounds.insetBy(dx: 48, dy: 48))
        guard !visible.isEmpty else { return }
        let target = CGPoint(
            x: min(max(rect.minX + pointer.x * pointsPerPixel, visible.minX), visible.maxX),
            y: min(max(rect.minY + pointer.y * pointsPerPixel, visible.minY), visible.maxY)
        )
        let moved = CGPoint(x: (target.x - rect.minX) / pointsPerPixel, y: (target.y - rect.minY) / pointsPerPixel)
        guard hypot(moved.x - pointer.x, moved.y - pointer.y) > 1 else { return }
        pointer = moved
        layoutPointer()
        session.movePointer(to: pointer)
    }

    func toggleZoom() {
        stopMomentum()
        guard scale <= 1.01 else {
            setZoom(1, offset: .zero)
            return
        }
        let fill = RemoteViewport.fillScale(fitted: fittedRect.size, available: bounds.size)
        let target = max(fill, 1.8)
        // Centre on the pointer, which is where the person is working.
        let center = CGPoint(x: session.remoteSize.width / 2, y: session.remoteSize.height / 2)
        let perPixel = pointsPerPixel * target / scale
        setZoom(target, offset: CGSize(
            width: (center.x - pointer.x) * perPixel,
            height: (center.y - pointer.y) * perPixel
        ))
    }

    private func withoutAnimation(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }

    private static let arrow: UIImage = {
        let size = CGSize(width: 14, height: 20)
        return UIGraphicsImageRenderer(size: size).image { _ in
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 1, y: 1))
            for point in [(1, 16), (4.6, 12.8), (7, 18.6), (9.6, 17.5), (7.2, 11.8), (12, 11.6)] {
                path.addLine(to: CGPoint(x: point.0, y: point.1))
            }
            path.close()
            UIColor.black.setFill()
            UIColor.white.setStroke()
            path.lineWidth = 1.4
            path.lineJoinStyle = .round
            path.fill()
            path.stroke()
        }
    }()

    // MARK: Gestures

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped))
        twoFingerTap.numberOfTouchesRequired = 2

        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
        hold.minimumPressDuration = 0.35

        let pan = UIPanGestureRecognizer(target: self, action: #selector(oneFingerPanned))
        pan.maximumNumberOfTouches = 1

        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(twoFingerPanned))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.delegate = self

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
        pinch.delegate = self

        for recognizer in [tap, twoFingerTap, hold, pan, twoFingerPan, pinch] as [UIGestureRecognizer] {
            addGestureRecognizer(recognizer)
        }
    }

    func gestureRecognizer(
        _ first: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith second: UIGestureRecognizer
    ) -> Bool {
        first is UIPinchGestureRecognizer && second is UIPanGestureRecognizer
            || first is UIPanGestureRecognizer && second is UIPinchGestureRecognizer
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Touching the screen stops a coasting scroll, as it does in iOS.
        stopMomentum()
        super.touchesBegan(touches, with: event)
    }

    private func remotePoint(at location: CGPoint) -> CGPoint? {
        RemoteViewport.remotePoint(
            location,
            transformedRect: screenRect,
            remoteSize: session.remoteSize
        )
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        let location = recognizer.location(in: self)
        guard var target = pointerMode == .trackpad ? pointer : remotePoint(at: location) else { return }
        // Fingers rarely land on the same spot twice. Reuse the first point so the
        // Mac sees a double-click rather than two clicks.
        let now = CACurrentMediaTime()
        if let lastTap, now - lastTap.time < 0.45,
           hypot(location.x - lastTap.location.x, location.y - lastTap.location.y) < 36 {
            target = lastTap.remote
        }
        lastTap = (now, location, target)
        click(at: target, button: 1, feedbackAt: location)
    }

    @objc private func twoFingerTapped(_ recognizer: UITapGestureRecognizer) {
        let location = recognizer.location(in: self)
        guard let target = pointerMode == .trackpad ? pointer : remotePoint(at: location) else { return }
        click(at: target, button: 4, feedbackAt: location)
    }

    private func click(at target: CGPoint, button: UInt8, feedbackAt location: CGPoint) {
        pointer = target
        layoutPointer()
        session.click(at: target, button: button)
        showRipple(at: pointerMode == .trackpad ? pointerLayer.frame.origin : location, isSecondary: button == 4)
    }

    /// Press and hold, then move to drag; lift without moving to right-click.
    @objc private func held(_ recognizer: UILongPressGestureRecognizer) {
        let location = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            if pointerMode == .touch {
                guard let target = remotePoint(at: location) else {
                    recognizer.isEnabled = false
                    recognizer.isEnabled = true
                    return
                }
                pointer = target
                session.movePointer(to: target)
                layoutPointer()
            }
            haptic.impactOccurred()
            holdStart = location
            holdLast = location
            isDragging = false
        case .changed:
            if !isDragging {
                guard hypot(location.x - holdStart.x, location.y - holdStart.y) > 6 else { return }
                isDragging = true
                session.movePointer(to: pointer, buttons: 1)
            }
            movePointer(by: CGPoint(x: location.x - holdLast.x, y: location.y - holdLast.y), gain: 1)
            holdLast = location
            session.movePointer(to: pointer, buttons: 1)
        case .ended:
            if isDragging {
                session.movePointer(to: pointer)
            } else {
                click(at: pointer, button: 4, feedbackAt: location)
            }
            isDragging = false
        case .cancelled, .failed:
            if isDragging { session.movePointer(to: pointer) }
            isDragging = false
        default:
            break
        }
    }

    @objc private func oneFingerPanned(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        switch recognizer.state {
        case .began:
            stopMomentum()
            panStartOffset = offset
            lastTranslation = .zero
            oneFingerScrolls = scale <= 1.01
            beginScroll(at: recognizer.location(in: self))
            fallthrough
        case .changed:
            let delta = CGPoint(x: translation.x - lastTranslation.x, y: translation.y - lastTranslation.y)
            lastTranslation = translation
            if pointerMode == .trackpad {
                let velocity = recognizer.velocity(in: self)
                movePointer(by: delta, gain: Self.gain(speed: hypot(velocity.x, velocity.y)))
                session.movePointer(to: pointer)
            } else if oneFingerScrolls {
                scroll(by: delta)
            } else {
                setZoom(scale, offset: CGSize(
                    width: panStartOffset.width + translation.x,
                    height: panStartOffset.height + translation.y
                ))
            }
        case .ended:
            if pointerMode == .touch, oneFingerScrolls {
                startMomentum(recognizer.velocity(in: self))
            }
        default:
            break
        }
    }

    /// Slow movement is precise; a quick flick crosses the screen.
    static func gain(speed: CGFloat) -> CGFloat {
        min(max(0.8 + speed / 700, 0.8), 2.8)
    }

    private func movePointer(by delta: CGPoint, gain: CGFloat) {
        let factor = gain / max(pointsPerPixel, 0.01)
        pointer.x = min(max(pointer.x + delta.x * factor, 0), max(session.remoteSize.width - 1, 0))
        pointer.y = min(max(pointer.y + delta.y * factor, 0), max(session.remoteSize.height - 1, 0))
        layoutPointer()
        if pointerMode == .trackpad { revealPointer() }
    }

    @objc private func twoFingerPanned(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        switch recognizer.state {
        case .began:
            stopMomentum()
            lastTranslation = .zero
            beginScroll(at: recognizer.location(in: self))
        case .changed:
            if twoFingerIntent == .undecided, hypot(translation.x, translation.y) > 12 {
                twoFingerIntent = .scroll
            }
            guard twoFingerIntent == .scroll else { return }
            scroll(by: CGPoint(x: translation.x - lastTranslation.x, y: translation.y - lastTranslation.y))
            lastTranslation = translation
        case .ended:
            if twoFingerIntent == .scroll {
                startMomentum(recognizer.velocity(in: self))
                twoFingerIntent = .undecided
            }
        case .cancelled, .failed:
            if twoFingerIntent == .scroll { twoFingerIntent = .undecided }
        default:
            break
        }
    }

    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            if twoFingerIntent == .undecided, abs(recognizer.scale - 1) > 0.06 {
                twoFingerIntent = .zoom
                recognizer.scale = 1
                pinchStartScale = scale
                pinchStartOffset = offset
                pinchAnchor = recognizer.location(in: self)
            }
            guard twoFingerIntent == .zoom, recognizer.numberOfTouches >= 2 else { return }
            let target = min(
                max(pinchStartScale * recognizer.scale, RemoteViewport.minimumScale),
                maximumScale
            )
            let anchored = RemoteViewport.offsetKeepingAnchor(
                pinchAnchor,
                available: bounds.size,
                startScale: pinchStartScale,
                targetScale: target,
                startOffset: pinchStartOffset
            )
            // Moving both fingers while pinching carries the picture along.
            let location = recognizer.location(in: self)
            setZoom(target, offset: CGSize(
                width: anchored.width + location.x - pinchAnchor.x,
                height: anchored.height + location.y - pinchAnchor.y
            ))
        case .ended, .cancelled, .failed:
            if twoFingerIntent == .zoom {
                if scale < 1.05 { setZoom(1, offset: .zero) }
                bringPointerIntoView()
                twoFingerIntent = .undecided
            }
        default:
            break
        }
    }

    // MARK: Scrolling

    private func beginScroll(at location: CGPoint) {
        scrollRemainder = .zero
        scrollPoint = pointerMode == .trackpad ? pointer : (remotePoint(at: location) ?? pointer)
    }

    private func scroll(by delta: CGPoint) {
        let direction: CGFloat = reverseScrolling ? -1 : 1
        scrollRemainder.x += delta.x * direction
        scrollRemainder.y += delta.y * direction
        let horizontal = Int(scrollRemainder.x / Self.scrollStep)
        let vertical = Int(scrollRemainder.y / Self.scrollStep)
        guard horizontal != 0 || vertical != 0 else { return }
        scrollRemainder.x -= CGFloat(horizontal) * Self.scrollStep
        scrollRemainder.y -= CGFloat(vertical) * Self.scrollStep
        pointer = scrollPoint
        layoutPointer()
        session.scroll(vertical: vertical, horizontal: horizontal, at: scrollPoint)
    }

    private func startMomentum(_ velocity: CGPoint) {
        guard hypot(velocity.x, velocity.y) > 250 else { return }
        stopMomentum()
        scrollVelocity = velocity
        // Route through a weak target: a display link retains what it calls.
        let link = CADisplayLink(
            target: DisplayLinkTarget { [weak self] in self?.coast($0) },
            selector: #selector(DisplayLinkTarget.tick)
        )
        link.add(to: .main, forMode: .common)
        momentumLink = link
    }

    private func coast(_ link: CADisplayLink) {
        let interval = CGFloat(link.targetTimestamp - link.timestamp)
        scroll(by: CGPoint(x: scrollVelocity.x * interval, y: scrollVelocity.y * interval))
        let decay = pow(0.06, interval)
        scrollVelocity.x *= decay
        scrollVelocity.y *= decay
        if hypot(scrollVelocity.x, scrollVelocity.y) < 40 { stopMomentum() }
    }

    private func stopMomentum() {
        momentumLink?.invalidate()
        momentumLink = nil
    }

    // MARK: Feedback

    /// Acknowledges a click at once, while the updated picture is on its way.
    private func showRipple(at location: CGPoint, isSecondary: Bool) {
        let ring = CAShapeLayer()
        ring.path = UIBezierPath(ovalIn: CGRect(x: -20, y: -20, width: 40, height: 40)).cgPath
        ring.position = location
        ring.fillColor = nil
        ring.strokeColor = (isSecondary ? UIColor.systemOrange : UIColor.systemCyan).cgColor
        ring.lineWidth = 2
        ring.opacity = 0
        layer.addSublayer(ring)

        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.3
        grow.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = 0.35
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(group, forKey: "ripple")
        CATransaction.commit()
    }
}

private final class DisplayLinkTarget: NSObject {
    private let action: (CADisplayLink) -> Void

    init(_ action: @escaping (CADisplayLink) -> Void) { self.action = action }

    @objc func tick(_ link: CADisplayLink) { action(link) }
}
