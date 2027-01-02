import CKafes
import UIKit

/// Draws the Windows app or desktop of one app window, and turns touches, pointers and keys
/// into Windows input.
final class RemoteCanvas: UIView, UIKeyInput, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    private let connection: Connection
    private let appWindow: AppWindow
    private let content = CALayer()
    private let pointer = CALayer()
    private var presenters: [UInt32: SurfacePresenter] = [:]
    private var viewport = Viewport()
    private var link: CADisplayLink?
    private var needsArranging = false
    /// The Windows app that the zoom is for.
    private var shown: UInt32?
    var onKeyboardHidden: () -> Void = {}
    var onZoomChanged: (Bool) -> Void = { _ in }
    weak var deck: KeyBar?
    var visible = true {
        didSet {
            guard visible != oldValue else { return }
            if !visible { releaseInput() }
            setNeedsFrame()
        }
    }

    private var usesTouch: Bool { connection.takesTouch && viewport.zoom == 1 && !precision }
    var precision = false {
        didSet {
            guard precision != oldValue else { return }
            releaseInput()
            chooseGestures()
        }
    }

    init(connection: Connection, appWindow: AppWindow) {
        self.connection = connection
        self.appWindow = appWindow
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true
        content.anchorPoint = .zero
        layer.addSublayer(content)
        pointer.anchorPoint = .zero
        pointer.zPosition = 1
        pointer.isHidden = true
        layer.addSublayer(pointer)
        isAccessibilityElement = true
        accessibilityIdentifier = "canvas"
        accessibilityTraits = .allowsDirectInteraction
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        addGestures()
        addInteraction(UIPointerInteraction(delegate: self))
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardMoved(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneDeactivated(_:)), name: UIScene.willDeactivateNotification, object: nil
        )
        connection.register(self)
        appWindow.canvas = self
        cursorChanged()
        setNeedsFrame()
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    // MARK: Drawing

    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil else { return releaseInput() }
        // A display link keeps its target alive.
        let link = CADisplayLink(target: FrameTarget(self), selector: #selector(FrameTarget.frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        needsArranging = true
        if visible && (connection.focused == nil || connection.focused === appWindow) { becomeFirstResponder() }
    }

    private final class FrameTarget: NSObject {
        weak var canvas: RemoteCanvas?
        init(_ canvas: RemoteCanvas) { self.canvas = canvas }
        @MainActor @objc func frame(_ link: CADisplayLink) { canvas?.drawFrame(link) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        viewport.screenScale = traitCollection.displayScale
        if bounds.size != viewport.size {
            viewport.resize(to: bounds.size, source: viewport.source, reach: viewport.reach)
        }
        updateKeyboard()
        content.contentsScale = traitCollection.displayScale
        setNeedsFrame()
    }

    func setNeedsFrame() {
        needsArranging = true
        link?.isPaused = false
    }

    func painted(_ id: UInt32, _ region: KafesRect) {
        guard let presenter = presenters[id] else { return }
        presenter.invalidate(region)
        link?.isPaused = false
    }

    func scrolled(_ id: UInt32, _ move: WindowScroll, rows: Data) {
        guard let presenter = presenters[id] else { return }
        presenter.scrolled(move, rows: rows)
        setRate()
        link?.isPaused = false
    }

    private func drawFrame(_ link: CADisplayLink) {
        guard visible else { link.isPaused = true; return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        coast(link.targetTimestamp - link.timestamp)
        if needsArranging {
            needsArranging = false
            arrange()
        }
        for presenter in presenters.values { presenter.present(at: link.targetTimestamp) }
        setRate()
        link.isPaused = !presenters.values.contains(where: \.needsFrame) && momentum == .zero && touched == nil
    }

    /// The window under a finger, which can scroll a page.
    private var touched: SurfacePresenter?

    /// iOS decides the rate otherwise, which saves power.
    private func setRate() {
        let isMoving = touched != nil || momentum != .zero || presenters.values.contains(where: \.isMoving)
        let range = isMoving ? CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120) : .default
        if let link, link.preferredFrameRateRange != range { link.preferredFrameRateRange = range }
    }

    private func arrange() {
        let picture = connection.picture(for: appWindow)
        if shown != appWindow.windowID {
            shown = appWindow.windowID
            viewport.fit()
            onZoomChanged(false)
            // A swipe in the last one does not go on in this one.
            momentum = .zero
        }
        if viewport.source != picture.source {
            viewport.resize(to: bounds.size, source: picture.source, reach: picture.reach)
        } else { viewport.reach = picture.reach }
        // Another app, or another place for this one: do not leave the pointer in the old one.
        if isPointerShown, !picture.source.isEmpty, presenters.isEmpty || !picture.reach.contains(position) { centerPointer() }
        for window in picture.windows where window.info.isTransient && presenters[window.info.id] == nil {
            // A menu near the edge can open out of view.
            if let menu = window.info.visible?.cgRect { viewport.reveal(menu, margin: 0) }
        }
        content.setAffineTransform(CGAffineTransform(scaleX: viewport.factor, y: viewport.factor))
        content.position = viewport.view(CGPoint.zero)
        // Take hardware keys back from the launcher.
        if presenters.isEmpty, !picture.windows.isEmpty, connection.focused === appWindow { becomeFirstResponder() }
        let ids = Set(picture.windows.map(\.info.id))
        for (id, presenter) in presenters where !ids.contains(id) {
            presenter.layer.removeFromSuperlayer()
            presenters[id] = nil
        }
        for (index, window) in picture.windows.enumerated() {
            let presenter = presenters[window.info.id] ?? SurfacePresenter()
            if presenters[window.info.id] == nil {
                presenters[window.info.id] = presenter
                content.addSublayer(presenter.layer)
            }
            presenter.surface = window.surface
            // The bitmap covers the whole window. Windows does not vouch for what it does not show.
            let (frame, visible) = (window.info.frame.cgRect, window.info.visible?.cgRect ?? .zero)
            presenter.layer.frame = visible
            presenter.layer.contentsRect = frame.isEmpty ? .zero : CGRect(
                x: (visible.minX - frame.minX) / frame.width, y: (visible.minY - frame.minY) / frame.height,
                width: visible.width / frame.width, height: visible.height / frame.height
            )
            presenter.layer.zPosition = CGFloat(index)
        }
        accessibilityLabel = connection.isDesktop ? "Windows desktop" : picture.windows.first?.info.title
        accessibilityValue = picture.windows.isEmpty ? "empty" : "\(Int(picture.source.width))×\(Int(picture.source.height)), \(picture.windows.count) shown"
        placePointer()
        chooseGestures()
    }

    // MARK: Pointer

    /// In desktop pixels.
    private var position = CGPoint.zero
    private var hotspot = CGPoint.zero
    private var pointerSize = CGSize.zero

    private var isPointerShown = false {
        didSet { placePointer() }
    }

    func cursorChanged() {
        switch connection.cursor {
        case .hidden:
            pointer.contents = nil
        case .standard:
            pointer.contents = Self.arrow.cgImage
            // Follow the size that Windows draws things in.
            let scale = CGFloat(connection.settings?.choices.scalePercent ?? 200) / 100
            pointerSize = CGSize(width: Self.arrow.size.width * scale, height: Self.arrow.size.height * scale)
            hotspot = .zero
        case let .bitmap(width, height, x, y, rgba):
            pointer.contents = CGImage.bitmap(width: width, height: height, pixels: rgba,
                                              space: CGColorSpaceCreateDeviceRGB(), interpolate: true)
            pointerSize = CGSize(width: width, height: height)
            hotspot = CGPoint(x: x, y: y)
        }
        placePointer()
    }

    private func placePointer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pointer.isHidden = !isPointerShown || presenters.isEmpty
        pointer.frame = viewport.view(CGRect(origin: CGPoint(x: position.x - hotspot.x, y: position.y - hotspot.y), size: pointerSize))
        CATransaction.commit()
    }

    private static let arrow: UIImage = {
        let size = CGSize(width: 13, height: 20)
        return UIGraphicsImageRenderer(size: size).image { _ in
            let path = UIBezierPath()
            let points: [(CGFloat, CGFloat)] = [(1, 1), (1, 16), (4.5, 12.8), (7, 18.5), (9.5, 17.4), (7, 11.8), (11.8, 11.8)]
            for (index, point) in points.enumerated() {
                let point = CGPoint(x: point.0, y: point.1)
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.close()
            UIColor.white.setFill()
            path.fill()
            UIColor.black.setStroke()
            path.stroke()
        }
    }()

    private func centerPointer() {
        position = viewport.desktop(CGPoint(x: bounds.midX, y: (bounds.height - viewport.covered) / 2))
    }

    /// Whether there is a picture to point at. Puts a pointer that was not in use where it is
    /// easy to find.
    private func showPointer() -> Bool {
        guard !presenters.isEmpty, !viewport.source.isEmpty else { return false }
        if !isPointerShown { centerPointer() }
        isPointerShown = true
        return true
    }

    /// Moves the trackpad pointer by a distance on the screen.
    private func movePointer(by offset: CGPoint) {
        guard showPointer() else { return }
        // Fast movements go further, so that one swipe crosses the desktop.
        let gain = min(3, 1 + hypot(offset.x, offset.y) / 12) / viewport.factor
        let limits = viewport.reach
        position.x = min(max(position.x + offset.x * gain, limits.minX), limits.maxX - 1)
        position.y = min(max(position.y + offset.y * gain, limits.minY), limits.maxY - 1)
        connection.mouseMove(to: position, in: appWindow)
        placePointer()
        reveal(CGRect(origin: position, size: .zero))
    }

    private func reveal(_ rect: CGRect) {
        let before = viewport
        viewport.reveal(rect)
        if viewport != before { setNeedsFrame() }
    }

    // MARK: Fingers

    /// Each Windows program decides what a finger does, as on a tablet: it scrolls a page, and draws
    /// in Paint.
    private func send(_ touches: Set<UITouch>, _ phase: Connection.Finger.Phase, _ event: UIEvent?) {
        let fingers = touches.filter { $0.type == .direct }
        guard !fingers.isEmpty else { return }
        if phase == .started {
            guard usesTouch else { return }
            becomeFirstResponder()
            isPointerShown = false
        }
        let changes = fingers.flatMap { finger in
            // Everything between two pictures, for a smooth line.
            (phase == .moved ? event?.coalescedTouches(for: finger) ?? [finger] : [finger]).map {
                Connection.Finger(id: UInt64(UInt(bitPattern: ObjectIdentifier(finger))), phase: phase,
                                  position: viewport.desktop($0.preciseLocation(in: self)), time: $0.timestamp)
            }
        }
        // The modifiers chosen on the bar go down with the first finger, and up with the last.
        let isDone = connection.touch(changes.sorted { $0.time < $1.time }, in: appWindow) {
            if pressedModifiers.isEmpty { pressModifiers([]) }
        }
        // A Pencil or a mouse can hold them too.
        if isDone, pressing == nil, !isDragging { releaseModifiers() }
    }

    /// Kafes needs none of its own once Windows takes fingers, except to show the rest of a picture
    /// that does not fit, such as above the keyboard.
    private func chooseGestures() {
        let mouse = !usesTouch && !precision
        for gesture in mouseGestures where gesture.isEnabled != mouse { gesture.isEnabled = mouse }
        if aim.isEnabled != precision { aim.isEnabled = precision }
        let pans = mouse || viewport.canPan
        if twoFingers.isEnabled != pans { twoFingers.isEnabled = pans }
    }

    // MARK: Gestures

    /// They make a mouse of the fingers, for a PC that takes no touch.
    private var mouseGestures: [UIGestureRecognizer] = []
    private lazy var twoFingers = UIPanGestureRecognizer(target: self, action: #selector(pannedWithTwo(_:)))
    private var wheel = ScrollDelta()
    /// Points per second, after the finger left the screen.
    private var momentum = CGPoint.zero
    private var lastTap: (time: TimeInterval, position: CGPoint)?
    private var isDragging = false
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
    /// Whether the two fingers on the screen have zoomed, so that Windows does not scroll as well.
    private var hasPinched = false
    private lazy var aim = UILongPressGestureRecognizer(target: self, action: #selector(aimed(_:)))
    private let lens = UIImageView()

    /// Precision mode holds the click until lift, so inspecting a button never presses it.
    @objc private func aimed(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: self)
        guard gesture.state == .began || gesture.state == .changed else {
            lens.removeFromSuperview()
            if gesture.state == .ended, bounds.contains(point) { tap(at: viewport.desktop(point)) }
            return
        }
        let size = CGSize(width: 144, height: 96)
        lens.bounds.size = size
        lens.center = CGPoint(x: min(max(76, point.x), bounds.width - 76), y: point.y < 132 ? point.y + 80 : point.y - 80)
        lens.layer.cornerRadius = 18
        lens.clipsToBounds = true
        lens.layer.borderWidth = 2
        lens.layer.borderColor = UIColor.white.cgColor
        lens.layer.zPosition = 2
        if lens.superview == nil { addSubview(lens) }
        lens.image = UIGraphicsImageRenderer(size: size).image { renderer in
            let context = renderer.cgContext
            context.translateBy(x: 72, y: 48)
            context.saveGState()
            context.scaleBy(x: 2.5 * viewport.factor, y: 2.5 * viewport.factor)
            let pixel = viewport.desktop(point)
            context.translateBy(x: -pixel.x, y: -pixel.y)
            content.render(in: context)
            context.restoreGState()
            context.setStrokeColor(UIColor.systemRed.cgColor)
            context.setLineWidth(2)
            context.strokeEllipse(in: CGRect(x: -5, y: -5, width: 10, height: 10))
        }
    }

    private func addGestures() {
        aim.minimumPressDuration = 0
        aim.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
        aim.isEnabled = false
        addGestureRecognizer(aim)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let rightTap = UITapGestureRecognizer(target: self, action: #selector(rightTapped(_:)))
        rightTap.numberOfTouchesRequired = 2
        press.minimumPressDuration = 0.35
        let pan = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
        pan.maximumNumberOfTouches = 1
        twoFingers.minimumNumberOfTouches = 2
        twoFingers.maximumNumberOfTouches = 2
        mouseGestures = [tap, rightTap, press, pan, pinch]
        for gesture in mouseGestures + [twoFingers] {
            // Pointers and the Pencil press buttons themselves.
            gesture.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
            gesture.delegate = self
            addGestureRecognizer(gesture)
        }
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        addGestureRecognizer(wheel)
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
    }

    func gestureRecognizer(_ first: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith second: UIGestureRecognizer) -> Bool {
        func isTwoFinger(_ gesture: UIGestureRecognizer) -> Bool {
            gesture is UIPinchGestureRecognizer || (gesture as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2
        }
        return isTwoFinger(first) && isTwoFinger(second)
    }

    private func click(_ button: RemoteInput.Button, at position: CGPoint) {
        becomeFirstResponder()
        withModifiers([]) {
            connection.mouseMove(to: position, in: appWindow)
            connection.mouseButton(button, pressed: true, at: position, in: appWindow)
            connection.mouseButton(button, pressed: false, at: position, in: appWindow)
        }
    }

    private func target(_ gesture: UIGestureRecognizer) -> CGPoint {
        viewport.desktop(gesture.location(in: self))
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        tap(at: target(gesture))
    }

    /// For the trackpad below the fold.
    func tapPointer(_ button: RemoteInput.Button) {
        guard showPointer() else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if button == .left { tap(at: position) } else { click(button, at: position) }
    }

    private func tap(at position: CGPoint) {
        momentum = .zero
        var position = position
        let now = CACurrentMediaTime()
        // Windows takes two clicks for a double-click only when they are very close together.
        if let lastTap, now - lastTap.time < 0.5,
           hypot(lastTap.position.x - position.x, lastTap.position.y - position.y) * viewport.factor < 24 {
            position = lastTap.position
        }
        lastTap = (now, position)
        click(.left, at: position)
    }

    @objc private func rightTapped(_ gesture: UITapGestureRecognizer) {
        click(.right, at: target(gesture))
    }

    private lazy var press = UILongPressGestureRecognizer(target: self, action: #selector(holdPointer(_:)))
    private var pressStart = CGPoint.zero
    private var pressPosition = CGPoint.zero
    /// The finger that holds, which can be on the trackpad below the fold.
    private weak var holding: UIGestureRecognizer?

    /// The canvas and the trackpad below the fold can each recognize a hold.
    /// Moving drags. Only holding is a right click.
    @objc func holdPointer(_ gesture: UIGestureRecognizer) {
        let movesPointer = gesture !== press
        if movesPointer, gesture.state == .began, !showPointer() { return }
        // One finger at a time: the other view can have one too.
        guard gesture.state == .began ? holding == nil : holding === gesture else { return }
        let location = gesture.location(in: gesture.view)
        switch gesture.state {
        case .began:
            holding = gesture
            momentum = .zero
            pressStart = location
            pressPosition = movesPointer ? position : viewport.desktop(location)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .changed:
            if !isDragging {
                guard hypot(location.x - pressStart.x, location.y - pressStart.y) > 8 else { return }
                isDragging = true
                pressModifiers([])
                connection.mouseMove(to: pressPosition, in: appWindow)
                connection.mouseButton(.left, pressed: true, at: pressPosition, in: appWindow)
            }
            if movesPointer {
                movePointer(by: CGPoint(x: location.x - pressStart.x, y: location.y - pressStart.y))
                pressStart = location
            } else {
                pressPosition = viewport.desktop(location)
                connection.mouseMove(to: pressPosition, in: appWindow)
            }
        case .ended, .cancelled, .failed:
            holding = nil
            if isDragging {
                isDragging = false
                connection.mouseButton(.left, pressed: false, at: movesPointer ? position : viewport.desktop(location), in: appWindow)
                releaseModifiers()
            } else if gesture.state == .ended {
                click(.right, at: pressPosition)
            }
        default: break
        }
    }

    @objc private func pannedWithTwo(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { hasPinched = pinch.state == .began || pinch.state == .changed }
        guard viewport.canPan || hasPinched else { return scroll(gesture) }
        if viewport.canPan {
            viewport.pan(by: gesture.translation(in: self))
            setNeedsFrame()
        }
        gesture.setTranslation(.zero, in: self)
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began { hasPinched = true }
        guard gesture.numberOfTouches > 1 else { return }
        zoom(by: gesture.scale, around: gesture.location(in: self))
        gesture.scale = 1
    }

    func toggleReadable() {
        let anchor = CGPoint(x: bounds.midX, y: (bounds.height - viewport.covered) / 2)
        zoom(by: viewport.zoom == 1 ? 1.65 : 1 / Viewport.maxZoom, around: anchor)
    }

    func zoomPointer(_ scale: CGFloat) {
        guard showPointer() else { return }
        zoom(by: scale, around: viewport.view(position))
    }

    private func zoom(by scale: CGFloat, around anchor: CGPoint) {
        if usesTouch { connection.cancelFingers(in: appWindow) }
        viewport.zoom(by: scale, around: anchor)
        onZoomChanged(viewport.zoom > 1)
        setNeedsFrame()
    }

    @objc private func scroll(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            resetScroll()
            connection.mouseMove(to: target(gesture), in: appWindow)
        case .ended:
            coast(after: gesture)
        default: break
        }
        scroll(by: gesture.translation(in: self))
        gesture.setTranslation(.zero, in: self)
    }

    private func resetScroll() {
        momentum = .zero
        wheel = ScrollDelta()
    }

    private func coast(after gesture: UIPanGestureRecognizer) {
        momentum = gesture.velocity(in: gesture.view)
        if hypot(momentum.x, momentum.y) < 100 { momentum = .zero }
        link?.isPaused = false
    }

    private enum PadMotion { case pointing, scrolling, lifting }
    private var padMotion = PadMotion.pointing

    /// Scroll under the pointer. Lifting one finger before the other must not move it
    /// or give the scroll the velocity of the remaining finger.
    func panPointer(_ gesture: UIPanGestureRecognizer) {
        let offset = gesture.translation(in: gesture.view)
        defer { gesture.setTranslation(.zero, in: gesture.view) }
        if gesture.state == .began {
            resetScroll()
            padMotion = .pointing
        }
        // The final sample belongs to the last motion even when no fingers remain.
        if gesture.state == .began || gesture.state == .changed {
            if gesture.numberOfTouches == 2, padMotion != .scrolling {
                guard showPointer() else { return }
                connection.mouseMove(to: position, in: appWindow)
                padMotion = .scrolling
            } else if gesture.numberOfTouches != 2, padMotion == .scrolling {
                padMotion = .lifting
            }
        } else if gesture.state != .ended { return }
        switch padMotion {
        case .pointing: movePointer(by: offset)
        case .scrolling:
            scroll(by: offset)
            if gesture.state == .ended { coast(after: gesture) }
        case .lifting: break
        }
    }

    private func scroll(by offset: CGPoint, speed: CGFloat = 0.4) {
        let units = wheel.units(x: offset.x * speed, y: offset.y * speed, precise: true)
        if units.vertical != 0 { presenters.values.forEach { $0.wheel(units.vertical) } }
        connection.wheel(vertical: units.vertical, horizontal: units.horizontal, in: appWindow)
    }

    private func coast(_ interval: TimeInterval) {
        guard momentum != .zero else { return }
        scroll(by: CGPoint(x: momentum.x * interval, y: momentum.y * interval))
        let slowdown = pow(0.05, interval)
        momentum.x *= slowdown
        momentum.y *= slowdown
        if hypot(momentum.x, momentum.y) < 30 { momentum = .zero }
    }

    // MARK: Mouse, trackpad and Pencil

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        // Windows chooses the shape, which is drawn here.
        presenters.isEmpty ? nil : .hidden()
    }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            position = viewport.desktop(gesture.location(in: self))
            isPointerShown = true
            connection.mouseMove(to: position, in: appWindow)
        default:
            isPointerShown = false
        }
    }

    @objc private func wheeled(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { resetScroll() }
        scroll(by: gesture.translation(in: self), speed: 1)
        gesture.setTranslation(.zero, in: self)
    }

    private var pressing: (touch: UITouch, button: RemoteInput.Button)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if usesTouch, let finger = touches.first, finger.type == .direct {
            // Two fingers zoom.
            let isAlone = event?.touches(for: self)?.count == 1
            if isAlone {
                let point = layer.convert(finger.location(in: self), to: content)
                touched = presenters.values.filter { $0.layer.frame.contains(point) }.max { $0.layer.zPosition < $1.layer.zPosition }
                touched?.fingerDown(at: content.convert(point, to: touched?.layer))
            } else {
                presenters.values.forEach { $0.cancelScroll() }
            }
            // iOS tells of a finger with each refresh.
            setRate()
            link?.isPaused = false
        }
        send(touches, .started, event)
        guard pressing == nil, let touch = touches.first(where: { $0.type != .direct }) else { return }
        var button = RemoteInput.Button.left
        if touch.type == .indirectPointer, let mask = event?.buttonMask {
            if mask.contains(.secondary) { button = .right } else if mask.contains(.button(3)) { button = .middle }
        }
        becomeFirstResponder()
        pressing = (touch, button)
        momentum = .zero
        position = viewport.desktop(touch.location(in: self))
        pressModifiers(event?.modifierFlags ?? [])
        connection.mouseMove(to: position, in: appWindow)
        connection.mouseButton(button, pressed: true, at: position, in: appWindow)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if usesTouch, let finger = touches.first, finger.type == .direct {
            let isAlone = event?.touches(for: self)?.count == 1
            if isAlone, let touched {
                touched.fingerMoved(to: layer.convert(finger.location(in: self), to: touched.layer))
            } else if !isAlone {
                presenters.values.forEach { $0.cancelScroll() }
            }
            setRate()
            link?.isPaused = false
        }
        send(touches, .moved, event)
        guard let pressing, touches.contains(pressing.touch) else { return }
        for touch in event?.coalescedTouches(for: pressing.touch) ?? [pressing.touch] {
            position = viewport.desktop(touch.preciseLocation(in: self))
            connection.mouseMove(to: position, in: appWindow)
        }
        placePointer()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        send(touches, .ended, event)
        endTouch(event)
        endPress(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        send(touches, .canceled, event)
        endTouch(event, isCanceled: true)
        endPress(touches)
    }

    private func endTouch(_ event: UIEvent?, isCanceled: Bool = false) {
        // Others can be on another view, which then hears of their end.
        let isOver = event?.touches(for: self)?.allSatisfy { $0.phase == .ended || $0.phase == .cancelled } ?? true
        guard let touched, isOver else { return }
        self.touched = nil
        if isCanceled { touched.cancelScroll() } else { touched.fingerUp() }
    }

    private func endPress(_ touches: Set<UITouch>) {
        guard let pressing, touches.contains(pressing.touch) else { return }
        self.pressing = nil
        position = viewport.desktop(pressing.touch.location(in: self))
        connection.mouseButton(pressing.button, pressed: false, at: position, in: appWindow)
        releaseModifiers()
    }

    // MARK: Modifiers

    /// Those chosen on the bar above the on-screen keyboard, for the next key or click.
    private(set) var sticky: Set<KeyCode.Modifier> = [] {
        didSet { keyBar.selected = sticky; deck?.selected = sticky }
    }
    private var pressedModifiers: [KeyCode.Modifier] = []

    private func pressModifiers(_ flags: UIKeyModifierFlags) {
        letGoOfModifiers()
        pressedModifiers = KeyCode.modifiers(flags, sticky: sticky)
        for modifier in pressedModifiers { connection.key(modifier.rawValue, pressed: true, in: appWindow) }
    }

    private func letGoOfModifiers() {
        for modifier in pressedModifiers.reversed() { connection.key(modifier.rawValue, pressed: false, in: appWindow) }
        pressedModifiers = []
    }

    /// Also ends the choice on the bar, which was for this key or click only.
    private func releaseModifiers() {
        letGoOfModifiers()
        if !sticky.isEmpty { sticky = [] }
    }

    private func withModifiers(_ flags: UIKeyModifierFlags, _ body: () -> Void) {
        pressModifiers(flags)
        body()
        releaseModifiers()
    }

    // MARK: On-screen keyboard

    var showsKeyboard = false {
        didSet {
            guard showsKeyboard != oldValue else { return }
            if showsKeyboard { becomeFirstResponder() }
            reloadInputViews()
        }
    }

    private lazy var keyBar = KeyBar { [weak self] in self?.perform($0) }

    func perform(_ action: KeyBar.Action) {
        switch action {
        case let .modifier(modifier): sticky.formSymmetricDifference([modifier])
        case let .key(code): tapKey(code)
        case let .shortcut(letter): if let code = KeyCode.key(for: letter) { tapKey(code, .control) }
        case .hide: onKeyboardHidden()
        }
    }

    // A hardware keyboard needs a first responder even while the on-screen one is hidden.
    private let noKeyboard = UIView()

    override var canBecomeFirstResponder: Bool { true }
    override var inputView: UIView? { showsKeyboard ? nil : noKeyboard }
    override var inputAccessoryView: UIView? { showsKeyboard ? keyBar : nil }

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no

    /// Lets the delete key repeat.
    var hasText: Bool { true }

    func insertText(_ text: String) {
        if text == "\n" { return tapKey(KeyCode.returnKey) }
        if text == "\t" { return tapKey(KeyCode.tab) }
        // Shortcuts need the key itself.
        if !sticky.isEmpty, text.count == 1, let character = text.first {
            if let code = KeyCode.key(for: character) { return tapKey(code) }
            if sticky != [.shift], let code = KeyCode.shiftedKey(for: character) { return tapKey(code, .shift) }
        }
        connection.text(text, in: appWindow)
        if !sticky.isEmpty { sticky = [] }
    }

    func deleteBackward() {
        tapKey(KeyCode.backspace)
    }

    private func tapKey(_ code: UInt16, _ flags: UIKeyModifierFlags = []) {
        withModifiers(flags) {
            connection.key(code, pressed: true, in: appWindow)
            connection.key(code, pressed: false, in: appWindow)
        }
    }

    private var keyboardFrame: CGRect?

    @objc private func keyboardMoved(_ notification: Notification) {
        keyboardFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        updateKeyboard()
    }

    private func updateKeyboard() {
        guard let window, let frame = keyboardFrame else { return }
        let keyboard = convert(window.convert(frame, from: window.screen.coordinateSpace), from: window)
        // A floating keyboard leaves room beside it, and can be moved out of the way.
        let isDocked = keyboard.minX <= bounds.minX + 1 && keyboard.maxX >= bounds.maxX - 1
        let covered = showsKeyboard && isDocked ? max(0, min(bounds.height, bounds.maxY - keyboard.minY)) : 0
        guard covered != viewport.covered else { return }
        viewport.covered = covered
        setNeedsFrame()
        textAreaChanged()
    }

    func textAreaChanged() {
        guard viewport.covered > 0, let area = connection.textArea, viewport.reach.intersects(area) else { return }
        reveal(area)
    }

    // MARK: Hardware keyboard

    /// A second key always releases the one that was repeating.
    private var heldKey: (usage: UIKeyboardHIDUsage, code: UInt16, modifiers: [KeyCode.Modifier], timer: Timer)?
    private var rightOptionHeld = false

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let others = presses.filter { $0.key.map { keyDown($0.keyCode, flags: $0.modifierFlags) } != true }
        if !others.isEmpty { super.pressesBegan(others, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let others = presses.filter { $0.key.map { keyUp($0.keyCode) } != true }
        if !others.isEmpty { super.pressesEnded(others, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let others = presses.filter { $0.key.map { keyUp($0.keyCode) } != true }
        if !others.isEmpty { super.pressesCancelled(others, with: event) }
    }

    /// Whether Windows gets the key. Others type text through `insertText`, which follows the
    /// keyboard layout chosen in iOS and repeats.
    func keyDown(_ usage: UIKeyboardHIDUsage, flags: UIKeyModifierFlags) -> Bool {
        if usage == .keyboardRightAlt { rightOptionHeld = true }
        let modifiers = KeyCode.modifiers(flags, optionIsAlt: !rightOptionHeld, sticky: sticky)
        guard KeyCode.isNamed(usage) || modifiers.contains(where: { $0 != .shift }),
              let code = KeyCode.place(usage) else { return false }
        releaseHeldKey()
        for modifier in modifiers { connection.key(modifier.rawValue, pressed: true, in: appWindow) }
        connection.key(code, pressed: true, in: appWindow)
        if !sticky.isEmpty { sticky = [] }
        // After a 400 ms delay, repeat at 25 Hz while this app still has focus.
        let app = appWindow.windowID
        let timer = Timer(fire: Date(timeIntervalSinceNow: 0.44), interval: 0.04, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                if !self.connection.repeatKey(code, for: app, in: self.appWindow) { self.releaseHeldKey() }
            }
        }
        heldKey = (usage, code, modifiers, timer)
        RunLoop.main.add(timer, forMode: .default)
        return true
    }

    func keyUp(_ usage: UIKeyboardHIDUsage) -> Bool {
        if usage == .keyboardRightAlt { rightOptionHeld = false }
        guard let heldKey else { return false }
        // Without its modifier, a repeating key would do something else.
        let matches = heldKey.usage == usage
        if matches || KeyCode.modifier(usage).map(heldKey.modifiers.contains) == true { releaseHeldKey() }
        return matches
    }

    private func releaseHeldKey() {
        guard let heldKey else { return }
        self.heldKey = nil
        heldKey.timer.invalidate()
        connection.key(heldKey.code, pressed: false, in: appWindow)
        for modifier in heldKey.modifiers.reversed() { connection.key(modifier.rawValue, pressed: false, in: appWindow) }
    }

    override func resignFirstResponder() -> Bool {
        releaseInput()
        // The on-screen keyboard has a key of its own to hide it.
        if showsKeyboard { DispatchQueue.main.async { [weak self] in self?.onKeyboardHidden() } }
        return super.resignFirstResponder()
    }

    /// iOS does not say that a key came up while another app was in front.
    @objc private func sceneDeactivated(_ notification: Notification) {
        if notification.object as? UIScene === window?.windowScene { releaseInput() }
    }

    func releaseInput() {
        touched?.cancelScroll()
        touched = nil
        lens.removeFromSuperview()
        if let pressing {
            self.pressing = nil
            connection.mouseButton(pressing.button, pressed: false, at: position, in: appWindow)
        }
        if isDragging {
            isDragging = false
            connection.mouseButton(.left, pressed: false, at: holding === press ? pressPosition : position, in: appWindow)
        }
        // Ends the gesture as well, or it would start another drag.
        connection.cancelFingers(in: appWindow)
        for gesture in ([press, holding, aim] as [UIGestureRecognizer?]).compactMap({ $0 }) where gesture.isEnabled {
            gesture.isEnabled = false
            gesture.isEnabled = true
        }
        holding = nil
        releaseModifiers()
        releaseHeldKey()
        rightOptionHeld = false
        momentum = .zero
    }
}
