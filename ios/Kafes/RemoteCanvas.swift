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
        cursorChanged()
        windowsChanged()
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
        becomeFirstResponder()
    }

    private final class FrameTarget: NSObject {
        weak var canvas: RemoteCanvas?
        init(_ canvas: RemoteCanvas) { self.canvas = canvas }
        @MainActor @objc func frame(_ link: CADisplayLink) { canvas?.drawFrame(link) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        viewport.screenScale = traitCollection.displayScale
        viewport.size = bounds.size
        content.contentsScale = traitCollection.displayScale
        setNeedsFrame()
    }

    private func setNeedsFrame() {
        needsArranging = true
        link?.isPaused = false
    }

    func windowsChanged() {
        setNeedsFrame()
    }

    func painted(_ id: UInt32, _ region: KafesRect) {
        guard let presenter = presenters[id] else { return }
        presenter.invalidate(region)
        link?.isPaused = false
    }

    private func drawFrame(_ link: CADisplayLink) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        coast(link.targetTimestamp - link.timestamp)
        if needsArranging {
            needsArranging = false
            arrange()
        }
        for presenter in presenters.values { presenter.present() }
        link.isPaused = !presenters.values.contains(where: \.isDirty) && momentum == .zero
    }

    private func arrange() {
        let picture = connection.picture(for: appWindow)
        if shown != appWindow.windowID {
            shown = appWindow.windowID
            viewport.fit()
            // A swipe in the last one does not go on in this one.
            momentum = .zero
        }
        // Only fingers that work as a mouse zoom the picture.
        if connection.takesTouch, viewport.zoom != 1 { viewport.fit() }
        viewport.source = picture.source
        viewport.reach = picture.reach
        // Another app, or another place for this one: do not leave the pointer in the old one.
        if isPointerShown, !picture.source.isEmpty, presenters.isEmpty || !picture.reach.contains(position) { centerPointer() }
        for window in picture.windows where window.info.isTransient && presenters[window.info.id] == nil {
            // A menu near the edge can open out of view.
            if let menu = window.info.visible?.cgRect { viewport.reveal(menu, margin: 0) }
        }
        content.setAffineTransform(CGAffineTransform(scaleX: viewport.factor, y: viewport.factor))
        content.position = viewport.view(CGPoint.zero)
        // Take hardware keys back from the launcher.
        if presenters.isEmpty, !picture.windows.isEmpty { becomeFirstResponder() }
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
            let scale = CGFloat(connection.settings?.scalePercent ?? 200) / 100
            pointerSize = CGSize(width: Self.arrow.size.width * scale, height: Self.arrow.size.height * scale)
            hotspot = .zero
        case let .bitmap(width, height, x, y, rgba):
            pointer.contents = Self.image(width: width, height: height, rgba: rgba)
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

    private static func image(width: Int, height: Int, rgba: Data) -> CGImage? {
        guard width > 0, height > 0, rgba.count >= width * height * 4, let provider = CGDataProvider(data: rgba as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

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

    /// Moves the pointer for the trackpad below the fold, by a distance on the screen.
    func movePointer(by offset: CGPoint) {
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
    private func send(_ touches: Set<UITouch>, _ phase: Int, _ event: UIEvent?) {
        let fingers = touches.filter { $0.type == .direct }
        guard !fingers.isEmpty else { return }
        if phase == KAFES_TOUCH_STARTED {
            guard connection.takesTouch else { return }
            becomeFirstResponder()
            isPointerShown = false
        }
        let changes = fingers.flatMap { finger in
            // Everything between two pictures, for a smooth line.
            (phase == KAFES_TOUCH_MOVED ? event?.coalescedTouches(for: finger) ?? [finger] : [finger]).map {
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
        let takesTouch = connection.takesTouch
        for gesture in mouseGestures where gesture.isEnabled == takesTouch { gesture.isEnabled = !takesTouch }
        let pans = !takesTouch || viewport.canPan
        if twoFingers.isEnabled != pans { twoFingers.isEnabled = pans }
    }

    // MARK: Gestures

    /// They make a mouse of the fingers, for a PC that takes no touch.
    private var mouseGestures: [UIGestureRecognizer] = []
    private lazy var twoFingers = UIPanGestureRecognizer(target: self, action: #selector(pannedWithTwo(_:)))
    private var scrollX = ScrollDelta()
    private var scrollY = ScrollDelta()
    /// Points per second, after the finger left the screen.
    private var momentum = CGPoint.zero
    private var lastTap: (time: TimeInterval, position: CGPoint)?
    private var isDragging = false
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
    /// Whether the two fingers on the screen have zoomed, so that Windows does not scroll as well.
    private var hasPinched = false

    private func addGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let rightTap = UITapGestureRecognizer(target: self, action: #selector(rightTapped(_:)))
        rightTap.numberOfTouchesRequired = 2
        press.minimumPressDuration = 0.35
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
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

    private func click(_ button: MouseButton, at position: CGPoint) {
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
    func tapPointer(_ button: MouseButton) {
        guard showPointer() else { return }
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

    private lazy var press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
    private var pressStart = CGPoint.zero
    private var pressPosition = CGPoint.zero
    /// The finger that holds, which can be on the trackpad below the fold.
    private weak var holding: UIGestureRecognizer?
    private var holdMovesPointer = false

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        hold(gesture, movesPointer: false)
    }

    /// For the trackpad below the fold.
    func holdPointer(_ gesture: UIGestureRecognizer) {
        if gesture.state == .began, !showPointer() { return }
        hold(gesture, movesPointer: true)
    }

    /// Holding and then moving drags. Only holding is a right click.
    private func hold(_ gesture: UIGestureRecognizer, movesPointer: Bool) {
        // One finger at a time: the other view can have one too.
        guard gesture.state == .began ? holding == nil : holding === gesture else { return }
        let location = gesture.location(in: gesture.view)
        switch gesture.state {
        case .began:
            holding = gesture
            holdMovesPointer = movesPointer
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
            if holdMovesPointer {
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
                connection.mouseButton(.left, pressed: false, at: holdMovesPointer ? position : viewport.desktop(location), in: appWindow)
                releaseModifiers()
            } else if gesture.state == .ended {
                click(.right, at: pressPosition)
            }
        default: break
        }
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        scroll(with: gesture)
    }

    @objc private func pannedWithTwo(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { hasPinched = pinch.state == .began || pinch.state == .changed }
        if viewport.canPan {
            viewport.pan(by: gesture.translation(in: self))
            gesture.setTranslation(.zero, in: self)
            setNeedsFrame()
        } else if hasPinched {
            gesture.setTranslation(.zero, in: self)
        } else {
            scroll(with: gesture)
        }
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began { hasPinched = true }
        guard gesture.numberOfTouches > 1 else { return }
        viewport.zoom(by: gesture.scale, around: gesture.location(in: self))
        gesture.scale = 1
        setNeedsFrame()
    }

    private func scroll(with gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            momentum = .zero
            scrollX = ScrollDelta()
            scrollY = ScrollDelta()
            // Windows scrolls what is under the pointer.
            connection.mouseMove(to: target(gesture), in: appWindow)
        case .ended:
            momentum = gesture.velocity(in: self)
            if hypot(momentum.x, momentum.y) < 100 { momentum = .zero }
            link?.isPaused = false
        default: break
        }
        scroll(by: gesture.translation(in: self))
        gesture.setTranslation(.zero, in: self)
    }

    /// For the trackpad below the fold: Windows scrolls what is under the pointer.
    func startScrolling() {
        momentum = .zero
        (scrollX, scrollY) = (ScrollDelta(), ScrollDelta())
        if showPointer() { connection.mouseMove(to: position, in: appWindow) }
    }

    /// Scrolls about as far as the finger moved.
    func scroll(by offset: CGPoint) {
        let speed: CGFloat = 0.4
        connection.wheel(vertical: true, units: scrollY.units(offset.y * speed, precise: true), in: appWindow)
        connection.wheel(vertical: false, units: scrollX.units(-offset.x * speed, precise: true), in: appWindow)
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
        if gesture.state == .began {
            momentum = .zero
            scrollX = ScrollDelta()
            scrollY = ScrollDelta()
        }
        let offset = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        connection.wheel(vertical: true, units: scrollY.units(offset.y, precise: true), in: appWindow)
        connection.wheel(vertical: false, units: scrollX.units(-offset.x, precise: true), in: appWindow)
    }

    private var pressing: (touch: UITouch, button: MouseButton)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        send(touches, Int(KAFES_TOUCH_STARTED), event)
        guard pressing == nil, let touch = touches.first(where: { $0.type != .direct }) else { return }
        var button = MouseButton.left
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
        send(touches, Int(KAFES_TOUCH_MOVED), event)
        guard let pressing, touches.contains(pressing.touch) else { return }
        for touch in event?.coalescedTouches(for: pressing.touch) ?? [pressing.touch] {
            position = viewport.desktop(touch.preciseLocation(in: self))
            connection.mouseMove(to: position, in: appWindow)
        }
        placePointer()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        send(touches, Int(KAFES_TOUCH_ENDED), event)
        endPress(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        send(touches, Int(KAFES_TOUCH_CANCELED), event)
        endPress(touches)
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
        didSet { keyBar.selected = sticky }
    }
    private var pressedModifiers: [KeyCode.Modifier] = []

    private func pressModifiers(_ flags: UIKeyModifierFlags) {
        letGoOfModifiers()
        pressedModifiers = KeyCode.Modifier.allCases.filter { sticky.contains($0) || KeyCode.modifiers(flags).contains($0) }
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

    @objc private func keyboardMoved(_ notification: Notification) {
        guard let window, let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let keyboard = convert(window.convert(frame, from: window.screen.coordinateSpace), from: window)
        // A floating keyboard leaves room beside it, and can be moved out of the way.
        let isDocked = keyboard.minX <= bounds.minX + 1 && keyboard.maxX >= bounds.maxX - 1
        viewport.covered = showsKeyboard && isDocked ? max(0, min(bounds.height, bounds.maxY - keyboard.minY)) : 0
        setNeedsFrame()
        textAreaChanged()
    }

    func textAreaChanged() {
        guard viewport.covered > 0, let area = connection.textArea, viewport.reach.intersects(area) else { return }
        reveal(area)
    }

    // MARK: Hardware keyboard

    private var heldKeys: [UIKeyboardHIDUsage: (code: UInt16, modifiers: [KeyCode.Modifier])] = [:]
    private var repeating: Timer?
    private var rightOptionHeld = false

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let others = presses.filter { !($0.key.map(keyDown) ?? false) }
        if !others.isEmpty { super.pressesBegan(others, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let others = presses.filter { !($0.key.map(keyUp) ?? false) }
        if !others.isEmpty { super.pressesEnded(others, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let others = presses.filter { !($0.key.map(keyUp) ?? false) }
        if !others.isEmpty { super.pressesCancelled(others, with: event) }
    }

    /// Whether Windows gets the key. Others type text through `insertText`, which follows the
    /// keyboard layout chosen in iOS and repeats.
    private func keyDown(_ key: UIKey) -> Bool {
        if key.keyCode == .keyboardRightAlt { rightOptionHeld = true }
        // As in the Mac app, the right Option key types special characters.
        let held = KeyCode.modifiers(key.modifierFlags, optionIsAlt: !rightOptionHeld)
        // Those on the bar count too: a keyboard for the iPad has no Windows key.
        let modifiers = KeyCode.Modifier.allCases.filter { held.contains($0) || sticky.contains($0) }
        guard KeyCode.isNamed(key.keyCode) || modifiers.contains(where: { $0 != .shift }),
              let code = KeyCode.place(key.keyCode) else { return false }
        releaseHeldKeys()
        for modifier in modifiers { connection.key(modifier.rawValue, pressed: true, in: appWindow) }
        connection.key(code, pressed: true, in: appWindow)
        heldKeys[key.keyCode] = (code, modifiers)
        if !sticky.isEmpty { sticky = [] }
        // Windows expects the client to repeat keys.
        let app = appWindow.windowID
        repeating = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.startRepeating(code, for: app) }
        }
        return true
    }

    private func startRepeating(_ code: UInt16, for app: UInt32?) {
        repeating = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.connection.repeatKey(code, for: app, in: self.appWindow) else { return }
                self.releaseHeldKeys()
            }
        }
    }

    private func keyUp(_ key: UIKey) -> Bool {
        if key.keyCode == .keyboardRightAlt { rightOptionHeld = false }
        guard heldKeys[key.keyCode] != nil else {
            // Without its modifier, a key that repeats would do something else.
            if let modifier = KeyCode.modifier(key.keyCode), heldKeys.values.contains(where: { $0.modifiers.contains(modifier) }) {
                releaseHeldKeys()
            }
            return false
        }
        releaseHeldKeys()
        return true
    }

    private func releaseHeldKeys() {
        repeating?.invalidate()
        repeating = nil
        for (code, modifiers) in heldKeys.values {
            connection.key(code, pressed: false, in: appWindow)
            for modifier in modifiers.reversed() { connection.key(modifier.rawValue, pressed: false, in: appWindow) }
        }
        heldKeys = [:]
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
        if let pressing {
            self.pressing = nil
            connection.mouseButton(pressing.button, pressed: false, at: position, in: appWindow)
        }
        if isDragging {
            isDragging = false
            connection.mouseButton(.left, pressed: false, at: holdMovesPointer ? position : pressPosition, in: appWindow)
        }
        // Ends the gesture as well, or it would start another drag.
        connection.cancelFingers(in: appWindow)
        for gesture in ([press, holding] as [UIGestureRecognizer?]).compactMap({ $0 }) where gesture.isEnabled {
            gesture.isEnabled = false
            gesture.isEnabled = true
        }
        holding = nil
        releaseModifiers()
        releaseHeldKeys()
        rightOptionHeld = false
        momentum = .zero
    }
}
