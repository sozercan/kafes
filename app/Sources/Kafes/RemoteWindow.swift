import AppKit
import Carbon.HIToolbox
import CKafes
import IOSurface

/// One remote window: a borderless Mac window showing the window's pixels.
final class RemoteWindow: NSWindow {
    var info: RemoteWindowInfo {
        didSet { if info.ownerID != oldValue.ownerID { collectionBehavior = Self.behavior(for: info) } }
    }
    let remoteView: RemoteContentView
    /// Whether any pixels arrived yet; the window stays off screen until then.
    var hasPixels: Bool { remoteView.surface != nil }
    /// Where the left button last went down, and the window's whole frame and shown part
    /// then. `nil` when the window was not shown.
    private(set) var press: (pointer: CGPoint, frame: KafesRect, visible: KafesRect)?
    enum Drag {
        case tracking(LocalMoveSize)
        /// macOS or a window manager moved the window and may not be done yet.
        case settling(DispatchWorkItem)
        /// The server was asked for `frame`, or ends the move itself without one.
        case awaitingServer(frame: KafesRect? = nil, timeout: DispatchWorkItem)
    }
    var drag: Drag? {
        didSet {
            switch oldValue {
            case let .settling(work), let .awaitingServer(_, work): work.cancel()
            case .tracking, nil: break
            }
        }
    }
    /// Where the server's window belongs on screen, and the server's frame for that place. A
    /// window that is somewhere else was moved on the Mac.
    var placed: (screen: CGRect, frame: KafesRect, visible: KafesRect)?
    /// The Mac put it somewhere before Windows listed it again after a reconnection.
    var movesWhenListed = false
    /// Where Zoom returns a window that fills a display other than the main one.
    var unzoomedFrame: CGRect?
    /// A window in a Space of its own. Windows knows nothing of it: there, the window just has
    /// the size of the display. `placed` keeps the place it returns to.
    struct FullScreen {
        enum Phase { case entering, active, leaving }
        var phase = Phase.entering
        /// Whether it was maximized and becomes so again.
        let wasMaximized: Bool
        /// Whether Windows has restored it, so that it can be moved. From then on, maximizing
        /// it in Windows ends full screen.
        var isRestored: Bool
        /// Where it was while still maximized.
        var maximized: KafesRect?
        /// Where Windows restored it to.
        var restored: KafesRect?
        /// Its invisible borders. A maximized window has others than it has here.
        var borders: LocalMoveSize.Insets
        /// Something happened that full screen cannot show, before it could end.
        var mustLeave = false
    }
    var fullScreen: FullScreen? {
        // What the window does not cover is not the desktop behind it.
        didSet {
            backgroundColor = fullScreen == nil ? .clear : .black
            target?.homeChanged(self)
        }
    }
    /// How Windows gets a window back from full screen, once it can.
    enum AfterFullScreen: Codable, Equatable {
        case normal
        /// Maximized, and in this place when the user restores it.
        case maximized(restored: KafesRect?)

        func offset(dx: Int32, dy: Int32) -> Self {
            guard case let .maximized(restored) = self else { return self }
            return .maximized(restored: restored?.offset(dx: dx, dy: dy))
        }
    }
    var afterFullScreen: AfterFullScreen? {
        didSet { target?.homeChanged(self) }
    }
    /// How it goes on if full screen ends now. Without `restored`, Windows still knows where the
    /// window belongs. One maximized in the meantime left full screen for that and stays so.
    var returnFromFullScreen: AfterFullScreen? {
        guard let fullScreen else { return nil }
        if fullScreen.wasMaximized { return .maximized(restored: fullScreen.restored) }
        return info.isMaximized ? .maximized(restored: placed?.frame) : .normal
    }
    /// Where a window that is or was in full screen belongs, on the desktop of `geometry`.
    /// Kafes keeps it too: the process with the window ends while an app only has hidden ones.
    struct Home: Codable, Equatable {
        let geometry: DesktopGeometry
        let frame: KafesRect
        let visible: KafesRect
        let after: AfterFullScreen
    }
    var home: Home? {
        guard let target, let placed else { return nil }
        return (afterFullScreen ?? returnFromFullScreen).map { Home(geometry: target.geometry, frame: placed.frame, visible: placed.visible, after: $0) }
    }
    private weak var target: WindowManager?

    private static func behavior(for info: RemoteWindowInfo) -> CollectionBehavior {
        if info.isTransient { return [.transient, .ignoresCycle, .fullScreenAuxiliary] }
        // A dialog joins its owner's Space.
        return [.managed, info.ownerID == 0 ? .fullScreenPrimary : .fullScreenAuxiliary]
    }

    init(info: RemoteWindowInfo, target: WindowManager) {
        self.info = info
        self.target = target
        remoteView = RemoteContentView(target: target)
        let style: NSWindow.StyleMask = info.isTransient ? [.borderless] : [.borderless, .miniaturizable, .resizable]
        super.init(contentRect: .zero, styleMask: style, backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        isRestorable = false
        tabbingMode = .disallowed
        collectionBehavior = Self.behavior(for: info)
        level = info.isTransient ? .popUpMenu : .normal
        contentView = remoteView
        initialFirstResponder = remoteView
    }

    override var canBecomeKey: Bool {
        !info.isTransient
    }

    /// The window's display has fewer or more pixels per point than the session.
    var isOnAnotherScale: Bool {
        target.map { $0.geometry.scale != backingScaleFactor } ?? false
    }

    override var canBecomeMain: Bool {
        !info.isTransient
    }

    func leftButtonPressed(at point: CGPoint) {
        press = info.visible.map { (point, info.frame, $0) }
    }

    /// A move or resize that starts after this came too late: the release went to the
    /// server, and a later press may be on another window.
    func leftButtonReleased() {
        press = nil
    }

    // Without a title bar, AppKit offers none of these. Windows does them, so its app can
    // still ask to save.
    override func performClose(_ sender: Any?) {
        target?.send(.close(info.id))
    }

    override func performMiniaturize(_ sender: Any?) {
        target?.send(.minimize(info.id))
    }

    override func performZoom(_ sender: Any?) {
        target?.zoom(self)
    }

    override func toggleFullScreen(_ sender: Any?) {
        target?.toggleFullScreen(self)
    }

    /// Past `toggleFullScreen`, which decides whether it may.
    func animateFullScreen() {
        super.toggleFullScreen(nil)
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleFullScreen(_:)):
            menuItem.title = fullScreen == nil ? "Enter Full Screen" : "Exit Full Screen"
            return target?.canToggleFullScreen(self) ?? false
        case #selector(performClose(_:)): return true
        case #selector(performMiniaturize(_:)): return !remoteView.isInterrupted && info.canMinimize
        case #selector(performZoom(_:)): return !remoteView.isInterrupted && info.canMaximize && fullScreen == nil
        default: return super.validateMenuItem(menuItem)
        }
    }

    /// Window managers and assistive apps only move windows they know as such.
    override func accessibilitySubrole() -> NSAccessibility.Subrole? {
        info.isTransient ? super.accessibilitySubrole() : .standardWindow
    }

    /// The server places windows; AppKit must not pull them out from under the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Present at the surface's native resolution. Core Animation fits the image
/// to the whole window, including the portions clipped by the desktop.
final class SurfaceView: NSView {
    var surface: WindowSurface? {
        didSet {
            cancelScroll()
            buffers.removeAll()
            needsDisplay = true
        }
    }

    // Keep the writable bitmap separate from the layers the compositor may
    // still be reading. Each spare only needs changes since its last use.
    struct Buffer {
        let storage: IOSurface
        var dirty: [CGRect]

        mutating func invalidate(_ rect: CGRect) {
            // Merge strips and dense paints, but don't copy an entire window
            // just because the caret and the status bar changed together.
            for index in dirty.indices {
                let old = dirty[index]
                let joined = old.union(rect)
                if joined.width * joined.height <= old.width * old.height + rect.width * rect.height {
                    dirty[index] = joined
                    return
                }
            }
            // Two presentations of a grid of small updates can touch a spare
            // before reuse. Bound the search without copying the entire grid.
            if dirty.count < 32 {
                dirty.append(rect)
            } else {
                dirty = [dirty.reduce(rect) { $0.union($1) }]
            }
        }
    }
    private var buffers: [Buffer] = []
    private var motion = ScrollMotion()
    private var stopRefreshing: (() -> Void)?
    // Intermediate buffers stay dirty until restored to the server image.
    // Track actual deliveries separately so stationary ticks need no copy.
    private var receivedUpdate = false

    override var wantsUpdateLayer: Bool { true }

    func wheel(_ units: Int16) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            cancelScroll()
            return
        }
        let moving = motion.isMoving
        motion.wheel(units, at: CACurrentMediaTime())
        if moving && !motion.isMoving { needsDisplay = true }
    }

    func cancelScroll() {
        if motion.isMoving { needsDisplay = true }
        motion = ScrollMotion()
        refreshWhileMoving()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelScroll() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    private func refreshWhileMoving() {
        guard motion.isMoving else {
            stopRefreshing?()
            stopRefreshing = nil
            return
        }
        guard stopRefreshing == nil, window != nil else { return }
        if #available(macOS 14, *) {
            let link = displayLink(target: self, selector: #selector(refresh(_:)))
            link.add(to: .main, forMode: .common)
            stopRefreshing = { link.invalidate() }
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(refresh(_:)),
                              userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            stopRefreshing = { timer.invalidate() }
        }
    }

    @objc private func refresh(_ sender: AnyObject) {
        // Occluded windows may stop receiving updateLayer calls while the
        // timer is still running. Don't keep waking them indefinitely.
        if !motion.hasWork(at: CACurrentMediaTime()) {
            motion.finish()
            refreshWhileMoving()
        }
        needsDisplay = true
    }

    private func isCurrent(_ image: IOSurface?) -> Bool {
        buffers.contains { $0.storage === image && $0.dirty.isEmpty }
    }

    func scrolled(_ move: WindowScroll, rows: Data) {
        // After a reversal, reset or replacement paint, first present the
        // exact bitmap. An intermediate frame no longer has a known offset.
        if motion.isMoving || isCurrent(layer?.contents as? IOSurface) {
            motion.received(move, rows: rows, at: CACurrentMediaTime())
        }
        invalidate(move.region)
    }

    /// Marks `region` of the surface, in its pixels from the top-left corner, as changed.
    func surfaceChanged(in region: KafesRect) {
        motion.painted(invalidate(region))
    }

    @discardableResult
    private func invalidate(_ region: KafesRect) -> CGRect {
        receivedUpdate = true
        let changed = CGRect(x: Int(region.x), y: Int(region.y), width: Int(region.width), height: Int(region.height))
        for index in buffers.indices {
            buffers[index].invalidate(changed)
        }
        needsDisplay = true
        return changed
    }

    override func updateLayer() {
        present(at: CACurrentMediaTime())
    }

    func present(at time: TimeInterval) {
        guard let layer else { return }
        guard let surface else {
            layer.contents = nil
            return
        }
        let scaled = window is WorkspaceWindow || (window as? RemoteWindow)?.isOnAnotherScale == true
        layer.minificationFilter = scaled ? .linear : .nearest
        layer.magnificationFilter = .nearest
        let current = layer.contents as? IOSurface
        if motion.isMoving, !buffers.contains(where: { $0.storage === current }) { motion.finish() }
        let moving = motion.isMoving
        let step = moving ? motion.step(at: time) : nil
        defer {
            if !motion.isMoving, buffers.count > 2 {
                let front = layer.contents as? IOSurface
                buffers.remove(at: buffers[0].storage === front ? 1 : 0)
            }
            refreshWhileMoving()
        }
        if step == nil && isCurrent(current) { return }
        if step?.advance == 0 && !receivedUpdate { return }
        var available = buffers.firstIndex { $0.storage !== current && !$0.storage.isInUse }
        // During a scroll, Core Animation can still be reading both the
        // current and previous images. Allow one temporary spare.
        if available == nil, buffers.count < (moving ? 3 : 2), let storage = surface.makeDisplayBuffer() {
            available = buffers.count
            buffers.append(Buffer(storage: storage, dirty: [CGRect(x: 0, y: 0, width: surface.width, height: surface.height)]))
        }
        if let index = available, surface.copy(to: buffers[index].storage, dirty: buffers[index].dirty,
                                               scroll: step, previous: current) {
            buffers[index].dirty.removeAll(keepingCapacity: true)
            // An intermediate presentation is never a valid base for the
            // next server delta. Also repaint it when the motion ends.
            if let step { buffers[index].dirty.append(step.viewport) }
            layer.contents = buffers[index].storage
        } else {
            motion.finish()
            layer.contents = surface.makeImage()
        }
        receivedUpdate = false
        FrameTrace.mark("Layer updated", windowID: (self.window as? RemoteWindow)?.info.id)
    }

    // AppKit also draws into offscreen contexts for printing and snapshots.
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        guard let surface else {
            context.clear(dirtyRect)
            return
        }
        surface.draw(in: context, bounds: bounds, dirtyRect: dirtyRect)
    }

    /// Mouse events belong to the window's content view.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// Only sub-unit motion carries over. The core splits large samples into
/// wire-sized events in one packet, so a reversal never drains an old swipe.
struct ScrollDelta {
    private var remainder: CGFloat = 0

    mutating func units(_ delta: CGFloat, precise: Bool) -> Int16 {
        // A trackpad reports points. A wheel reports lines, at 120 units per notch.
        let motion = delta * (precise ? 4 : 120)
        guard motion.isFinite, motion != 0 else { return 0 }
        if motion.sign != remainder.sign { remainder = 0 }
        let total = motion + remainder
        let whole = total.rounded(.towardZero)
        remainder = total - whole
        return Int16(max(CGFloat(Int16.min), min(CGFloat(Int16.max), whole)))
    }
}

/// Turns a pinch into notches of a wheel. Not every program takes less than one to zoom.
struct PinchZoom {
    /// Programs commonly zoom by 10% for each.
    private static let notch: CGFloat = 0.1
    private var remainder: CGFloat = 0

    mutating func units(_ magnification: CGFloat) -> Int16 {
        guard magnification.isFinite else { return 0 }
        if magnification.sign != remainder.sign { remainder = 0 }
        let total = remainder + magnification
        // Not quite a whole notch can be one, but for rounding.
        let notches = max(-10, min(10, (total / Self.notch + (total < 0 ? -1e-6 : 1e-6)).rounded(.towardZero)))
        remainder = total - notches * Self.notch
        return Int16(notches) * 120
    }
}

/// Shows a remote window's pixels and turns Mac input into session input.
final class RemoteContentView: NSView {
    /// The window manager; gone once the session ended, after which input is dropped.
    private weak var target: WindowManager?
    var remoteWindow: RemoteWindow? { window as? RemoteWindow }
    private let surfaceView = SurfaceView()
    private let compositionLabel = NSTextField(labelWithString: "")
    var surface: WindowSurface? { surfaceView.surface }
    /// Keys whose press went out as a scancode, so their release does too.
    private var pressedKeys = Set<UInt16>()
    private var deferredModifiers = Set<UInt16>()
    // After a desktop layout change, left Option remains Windows Alt.
    // Wait for the chord to decide whether right Option produces text.
    private enum OptionUse { case pending, text, alt }
    private var rightOption: OptionUse?
    /// Modifiers still held on the Mac that a text shortcut released in Windows. The next
    /// key or click presses them again.
    private var suppressedModifiers = Set<UInt16>()
    private var interruption: NSView?
    private var markedText = ""
    private var eventBeingInterpreted: NSEvent?
    private var horizontalScroll = ScrollDelta()
    private var verticalScroll = ScrollDelta()
    private var pinch = PinchZoom()
    /// Whether a pinch holds Ctrl in Windows.
    private var pinchHoldsControl = false
    /// The held keys that can be the same one in Windows as the Ctrl of a pinch.
    private var controlKeys = Set<UInt16>()
    /// Buttons pressed where the window shows nothing.
    private var ignoredButtons = Set<RemoteInput.Button>()

    init(target: WindowManager) {
        self.target = target
        super.init(frame: .zero)
        surfaceView.wantsLayer = true
        surfaceView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        surfaceView.layerContentsPlacement = .scaleAxesIndependently
        addSubview(surfaceView)

        compositionLabel.isHidden = true
        compositionLabel.drawsBackground = true
        compositionLabel.backgroundColor = .textBackgroundColor
        compositionLabel.textColor = .textColor
        compositionLabel.font = .systemFont(ofSize: 14)
        addSubview(compositionLabel)

        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseMoved, .cursorUpdate],
            owner: self
        ))
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    override var isFlipped: Bool {
        true
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    // MARK: Pixels

    /// An interrupted drag can still deliver events to a removed view.
    func retireDesktop() {
        target = nil
        removeFromSuperview()
    }

    /// Stores new pixels for `region` of content that is `contentWidth` by `contentHeight`.
    func paint(contentWidth: Int, contentHeight: Int, region: KafesRect, bgra: Data) {
        if surface?.width != contentWidth || surface?.height != contentHeight {
            install(WindowSurface(width: contentWidth, height: contentHeight))
        }
        if surface?.write(region: region, bgra: bgra) == true {
            FrameTrace.mark("Pixels applied", windowID: remoteWindow?.info.id)
            surfaceView.surfaceChanged(in: region)
        }
    }

    func scroll(_ move: WindowScroll, rows: Data) {
        if surface?.scroll(move, rows: rows) == true {
            FrameTrace.mark("Scroll applied", windowID: remoteWindow?.info.id)
            surfaceView.scrolled(move, rows: rows)
        }
    }

    func install(_ bitmap: WindowSurface?) {
        surfaceView.surface = bitmap
    }

    /// Where the whole Windows window is, in the coordinates of this view.
    var surfaceFrame: CGRect { surfaceView.frame }

    /// A scaled graphics surface can have more pixels than the window. Fit it to the
    /// whole window so clipping at a desktop edge only changes which part is shown.
    func setContentFrame(_ frame: CGRect) {
        if surfaceView.frame != frame { surfaceView.cancelScroll() }
        surfaceView.frame = frame
    }

    var isInterrupted: Bool { interruption != nil }

    /// Keeps the last picture, dimmed, until Windows shows the window again.
    func setInterrupted(_ interrupted: Bool) {
        guard interrupted != isInterrupted else { return }
        guard interrupted else {
            interruption?.removeFromSuperview()
            interruption = nil
            resumeModifiers()
            return
        }
        surfaceView.cancelScroll()
        let dim = InterruptionView(frame: bounds)
        addSubview(dim)
        interruption = dim
    }

    // MARK: Mouse

    /// Windows takes no input while its desktop resizes or the connection is down.
    private var inputPaused: Bool {
        (window as? WorkspaceWindow)?.awaitingResize == true || isInterrupted
    }

    /// Around a window that does not fill its Space, Windows has others that are not shown.
    private func isOnContent(_ event: NSEvent) -> Bool {
        remoteWindow?.fullScreen == nil || surfaceFrame.contains(convert(event.locationInWindow, from: nil))
    }

    private func button(_ button: RemoteInput.Button, pressed: Bool, event: NSEvent) {
        surfaceView.cancelScroll()
        if pressed, !isOnContent(event) {
            ignoredButtons.insert(button)
            return
        }
        if ignoredButtons.remove(button) != nil, !pressed { return }
        // Always finish a drag that started before the resize.
        guard let target, !pressed || !inputPaused else { return }
        if pressed {
            useRightOption(as: .alt)
            restoreModifiers()
        }
        let point = target.pointerLocation(for: event)
        if pressed, button == .left { remoteWindow?.leftButtonPressed(at: point) }
        let position = target.geometry.desktopPoint(for: point)
        target.send(.mouseButton(x: position.x, y: position.y, button: button, pressed: pressed))
    }

    private func pointerMoved(_ event: NSEvent) {
        guard let target, !inputPaused else { return }
        let position = target.geometry.desktopPoint(for: target.pointerLocation(for: event))
        target.send(.mouseMove(x: position.x, y: position.y))
    }

    private static let otherButtons: [Int: RemoteInput.Button] = [2: .middle, 3: .back, 4: .forward]

    override func mouseDown(with event: NSEvent) {
        button(.left, pressed: true, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let remoteWindow {
            target?.buttonReleasing(in: remoteWindow)
            remoteWindow.leftButtonReleased()
        }
        button(.left, pressed: false, event: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        button(.right, pressed: true, event: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        button(.right, pressed: false, event: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if let other = Self.otherButtons[event.buttonNumber] { button(other, pressed: true, event: event) }
    }

    override func otherMouseUp(with event: NSEvent) {
        if let other = Self.otherButtons[event.buttonNumber] { button(other, pressed: false, event: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        target?.cursor.set()
        if isOnContent(event) { pointerMoved(event) }
    }

    override func mouseDragged(with event: NSEvent) {
        if let remoteWindow, target?.dragFrame(in: remoteWindow) != nil { return }
        dragged(.left, event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        dragged(.right, event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        if let other = Self.otherButtons[event.buttonNumber] { dragged(other, event) }
    }

    /// A drag that began on the window goes on past its edge.
    private func dragged(_ button: RemoteInput.Button, _ event: NSEvent) {
        if !ignoredButtons.contains(button) { pointerMoved(event) }
    }

    override func cursorUpdate(with event: NSEvent) {
        target?.cursor.set()
    }

    override func scrollWheel(with event: NSEvent) {
        guard !inputPaused else { return }
        if event.phase == .began || event.phase == .cancelled || event.momentumPhase == .cancelled {
            horizontalScroll = ScrollDelta()
            verticalScroll = ScrollDelta()
            if event.phase != .began {
                surfaceView.cancelScroll()
                return
            }
        }
        guard isOnContent(event) else { return }
        // A wheel mouse has no gesture phases. The pointer could have moved
        // to a different pane while we were waiting for the new desktop.
        if event.phase == .began || window is WorkspaceWindow { pointerMoved(event) }
        let precise = event.hasPreciseScrollingDeltas
        let vertical = verticalScroll.units(event.scrollingDeltaY, precise: precise)
        let horizontal = horizontalScroll.units(-event.scrollingDeltaX, precise: precise)
        if vertical != 0 || horizontal != 0 {
            useRightOption(as: .alt)
            restoreModifiers()
            FrameTrace.mark("Wheel from AppKit", windowID: remoteWindow?.info.id)
            if vertical != 0, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                surfaceView.wheel(vertical)
            } else {
                surfaceView.cancelScroll()
            }
        }
        if vertical != 0 {
            target?.send(.mouseWheel(vertical: true, units: vertical))
        }
        if horizontal != 0 {
            target?.send(.mouseWheel(vertical: false, units: horizontal))
        }
        if event.phase == .ended || event.momentumPhase == .ended {
            horizontalScroll = ScrollDelta()
            verticalScroll = ScrollDelta()
        }
    }

    /// Pinching zooms, as Ctrl and the wheel do in Windows.
    override func magnify(with event: NSEvent) {
        if event.phase == .began || event.phase == .cancelled { pinch = PinchZoom() }
        defer { if event.phase == .ended || event.phase == .cancelled { endPinch() } }
        guard !inputPaused, event.phase != .cancelled, isOnContent(event) else { return }
        surfaceView.cancelScroll()
        if event.phase == .began { pointerMoved(event) }
        let units = pinch.units(event.magnification)
        guard units != 0 else { return }
        if !pinchHoldsControl, !event.modifierFlags.contains(.control) {
            pinchHoldsControl = true
            target?.send(.key(code: UInt16(kVK_Control), pressed: true))
        }
        target?.send(.mouseWheel(vertical: true, units: units))
    }

    private func endPinch() {
        guard pinchHoldsControl else { return }
        pinchHoldsControl = false
        target?.send(.key(code: UInt16(kVK_Control), pressed: false))
        for code in controlKeys.subtracting(suppressedModifiers) { target?.send(.key(code: code, pressed: true)) }
    }

    /// Swiping between pages with three fingers. macOS reports a swipe with two as scrolling,
    /// and only Windows knows whether there is anything to scroll.
    override func swipe(with event: NSEvent) {
        guard event.deltaX != 0 else { return }
        let direction: RemoteInput.Button = event.deltaX > 0 ? .back : .forward
        button(direction, pressed: true, event: event)
        button(direction, pressed: false, event: event)
    }

    // MARK: Dropped files

    private func droppedFiles(_ sender: NSDraggingInfo) -> [URL]? {
        guard target?.onDrop != nil, !inputPaused, remoteWindow?.info.isTransient == false,
              sender.draggingSourceOperationMask.contains(.copy) else { return nil }
        let files = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        return DroppedFiles.accepted(files) ? files : nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedFiles(sender) == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let files = droppedFiles(sender), let remoteWindow else { return false }
        target?.drop(files, on: remoteWindow)
        return true
    }

    // MARK: Keyboard

    /// Command shortcuts go to Windows, as Ctrl shortcuts by default, before the Mac menus
    /// see them. A few stay with the Mac: Quit, Hide, Minimize and window cycling.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.contains(.command), window?.isKeyWindow == true else {
            return false
        }
        if window is WorkspaceWindow, window?.firstResponder !== self { return false }
        // ⌃⌘F, wherever the layout has F.
        if event.modifierFlags.contains(.control), event.keyCode == KeyboardLayout.keyCode(for: "f") ?? 0x03 { return false }
        let keptByTheMac: Set<UInt16> = [0x0C, 0x04, 0x2E, 0x32] // Q, H, M, `
        if keptByTheMac.contains(event.keyCode) {
            return false
        }
        // Settings, which only Kafes itself has. An app with its own Dock icon gets Ctrl+,.
        if event.charactersIgnoringModifiers == ",", NSApp.delegate is AppDelegate,
           event.modifierFlags.isDisjoint(with: [.control, .option, .shift]) {
            return false
        }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        // RDP can replay queued input on a different focus after a resize
        // reconnect. Keep releasing earlier keys, but don't start new input.
        guard !inputPaused else { return }
        surfaceView.cancelScroll()
        if target?.textShortcuts == true, !hasMarkedText(),
           let shortcut = TextShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags) {
            press(shortcut, modifiers: event.modifierFlags)
            return
        }
        let command = event.modifierFlags.contains(.command)
        let desktopText = shouldTranslateDesktopKey(event)
        if !command, !pressedKeys.contains(event.keyCode), desktopText || target?.textInput == .inputMethod {
            if desktopText {
                useRightOption(as: .text)
                // Backspace and Escape cancel a local accent without
                // deleting text or dismissing a Windows dialog.
                if hasMarkedText(), event.keyCode == 0x33 || event.keyCode == 0x35 {
                    inputContext?.discardMarkedText()
                    setComposition("")
                    return
                }
                if !hasMarkedText(), let text = event.characters, !text.isEmpty,
                   text.rangeOfCharacter(from: .controlCharacters) == nil {
                    target?.send(.text(text))
                    return
                }
            }
            eventBeingInterpreted = event
            defer { eventBeingInterpreted = nil }
            if inputContext?.handleEvent(event) == true {
                return
            }
        }
        send(event, pressed: true)
        if command {
            // AppKit does not deliver key-up events while Command is held.
            send(event, pressed: false)
        } else {
            pressedKeys.insert(event.keyCode)
        }
    }

    override func keyUp(with event: NSEvent) {
        if pressedKeys.remove(event.keyCode) != nil {
            send(event, pressed: false)
        }
    }

    private func shouldTranslateDesktopKey(_ event: NSEvent) -> Bool {
        guard target?.textInput == .desktopLayout,
              event.modifierFlags.isDisjoint(with: [.command, .control, .numericPad]) else { return false }
        if event.modifierFlags.contains(.option), rightOption == nil || event.modifierFlags.rawValue & 0x0020 != 0 {
            return false
        }
        if hasMarkedText() { return true }
        guard event.specialKey == nil else { return false }
        // Space is layout-independent and participates in shortcuts such as Shift+Space.
        if event.keyCode == 0x31, event.characters == " " { return false }
        return !event.modifierFlags.contains(.option) || event.characters != event.charactersIgnoringModifiers
    }

    private func send(_ event: NSEvent, pressed: Bool) {
        if pressed {
            useRightOption(as: .alt)
            restoreModifiers()
        }
        target?.send(.key(code: KeyboardLayout.keyCode(for: event), pressed: pressed))
    }

    private func useRightOption(as use: OptionUse) {
        guard let previous = rightOption, previous != use else { return }
        if previous == .alt || use == .alt {
            target?.send(.key(code: 0x3D, pressed: use == .alt))
        }
        rightOption = use
    }

    /// Presses the shortcut's Windows keys without the Mac modifiers held for it.
    private func press(_ shortcut: TextShortcut, modifiers: NSEvent.ModifierFlags) {
        func tap(_ code: UInt16) {
            target?.send(.key(code: code, pressed: true))
            target?.send(.key(code: code, pressed: false))
        }
        let control = UInt16(kVK_Control)
        let option = modifiers.contains(.option)
        if !option, shortcut.control {
            // ⌘ already holds Ctrl.
            restoreModifiers()
            return tap(shortcut.key)
        }
        // Alt pressed and released on its own would open the window's menu bar, so press
        // Ctrl before letting go of it.
        if shortcut.control { target?.send(.key(code: control, pressed: true)) }
        for code in option ? [UInt16(kVK_Option), UInt16(kVK_RightOption)] : [UInt16(kVK_Command), UInt16(kVK_RightCommand)] {
            if code == UInt16(kVK_RightOption), let use = rightOption {
                if use == .alt { target?.send(.key(code: code, pressed: false)) }
                rightOption = .text
            } else if modifiers.rawValue & (Self.modifierBits[code] ?? 0) != 0, suppressedModifiers.insert(code).inserted {
                target?.send(.key(code: code, pressed: false))
            }
        }
        tap(shortcut.key)
        if shortcut.control { target?.send(.key(code: control, pressed: false)) }
    }

    private func restoreModifiers() {
        for code in suppressedModifiers { target?.send(.key(code: code, pressed: true)) }
        suppressedModifiers.removeAll()
    }

    private func pressModifier(_ code: UInt16) {
        if code == 0x3D, target?.textInput == .desktopLayout {
            rightOption = .pending
        } else {
            if code == kVK_Control || code == kVK_Command { controlKeys.insert(code) }
            target?.send(.key(code: code, pressed: true))
        }
    }

    // Device-dependent modifier flags, left and right respectively.
    private static let modifierBits: [UInt16: UInt] = [
        0x3B: 0x0001, 0x3E: 0x2000, // Control
        0x38: 0x0002, 0x3C: 0x0004, // Shift
        0x37: 0x0008, 0x36: 0x0010, // Command
        0x3A: 0x0020, 0x3D: 0x0040, // Option
    ]

    override func flagsChanged(with event: NSEvent) {
        if event.keyCode == 0x39 {
            guard !inputPaused else { return }
            // Caps Lock reports each toggle once; Windows toggles on a full key press.
            target?.send(.key(code: event.keyCode, pressed: true))
            target?.send(.key(code: event.keyCode, pressed: false))
            return
        }
        guard let deviceBit = Self.modifierBits[event.keyCode] else { return }
        let pressed = event.modifierFlags.rawValue & deviceBit != 0
        if pressed {
            if inputPaused { deferredModifiers.insert(event.keyCode) } else { pressModifier(event.keyCode) }
            return
        }
        let sharedControl = controlKeys.remove(event.keyCode) != nil
        if deferredModifiers.remove(event.keyCode) != nil || suppressedModifiers.remove(event.keyCode) != nil { return }
        if event.keyCode == 0x3D, let use = rightOption {
            rightOption = nil
            if use == .text { return }
            if use == .pending {
                // A standalone tap still opens the Windows menu.
                guard !inputPaused else { return }
                target?.send(.key(code: event.keyCode, pressed: true))
            }
        }
        target?.send(.key(code: event.keyCode, pressed: false))
        if sharedControl, pinchHoldsControl {
            target?.send(.key(code: UInt16(kVK_Control), pressed: true))
        }
    }

    /// Reapply only modifiers still held when Windows finishes resizing.
    func resumeModifiers() {
        for code in deferredModifiers { pressModifier(code) }
        deferredModifiers.removeAll()
    }

    /// Forgets held keys after the session released them all.
    func keysWereReleased() {
        pressedKeys.removeAll()
        deferredModifiers.removeAll()
        suppressedModifiers.removeAll()
        rightOption = nil
        controlKeys.removeAll()
        pinchHoldsControl = false
        if !markedText.isEmpty {
            inputContext?.discardMarkedText()
            setComposition("")
        }
    }

    private func setComposition(_ text: String) {
        markedText = text
        compositionLabel.stringValue = text
        compositionLabel.isHidden = text.isEmpty
        compositionLabel.sizeToFit()
        positionComposition()
    }

    private var inputFrame: CGRect? {
        guard let frame = target?.textInputFrame, let window,
              window.convertToScreen(convert(bounds, to: nil)).intersects(frame) else { return nil }
        return frame
    }

    func inputAreaChanged() {
        if !markedText.isEmpty { positionComposition() }
        inputContext?.invalidateCharacterCoordinates()
    }

    private func positionComposition() {
        let size = compositionLabel.frame.size
        var origin = CGPoint(x: 8, y: bounds.height - size.height - 8)
        if let window, let inputFrame {
            origin = convert(window.convertFromScreen(inputFrame), from: nil).origin
        }
        compositionLabel.setFrameOrigin(CGPoint(
            x: max(0, min(origin.x, bounds.width - size.width)),
            y: max(0, min(origin.y, bounds.height - size.height))
        ))
    }
}

/// Dims a window and says why. Clicks still go to the window's content view.
private final class InterruptionView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        layer?.masksToBounds = true
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: "Reconnecting…")
        let row = NSStackView(views: [spinner, label])
        row.appearance = NSAppearance(named: .darkAqua)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

// The Edit menu, for apps that show their own menus inside the window.
extension RemoteContentView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        !inputPaused
    }

    @objc func undo(_ sender: Any?) { pressControl("z") }
    @objc func redo(_ sender: Any?) { pressControl("y") }
    @objc func cut(_ sender: Any?) { pressControl("x") }
    @objc func copy(_ sender: Any?) { pressControl("c") }
    @objc func paste(_ sender: Any?) { pressControl("v") }
    override func selectAll(_ sender: Any?) { pressControl("a") }

    private func pressControl(_ character: Character) {
        guard !inputPaused, let key = target?.keyCode(for: character) else { return }
        let control = UInt16(kVK_Control)
        for (code, pressed) in [(control, true), (key, true), (key, false), (control, false)] {
            target?.send(.key(code: code, pressed: pressed))
        }
    }
}

// The local input method handles composition. Use the Windows input area when
// available, otherwise keep the preedit text near the bottom of the window.
extension RemoteContentView: NSTextInputClient {
    private func plainText(_ string: Any) -> String {
        (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        setComposition("")
        guard !inputPaused else { return }
        target?.send(.text(plainText(string)))
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        setComposition(plainText(string))
    }

    func unmarkText() {
        setComposition("")
    }

    func hasMarkedText() -> Bool {
        !markedText.isEmpty
    }

    func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: markedText.utf16.count)
    }

    func selectedRange() -> NSRange {
        NSRange(location: markedText.utf16.count, length: 0)
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        if let inputFrame { return inputFrame }
        positionComposition()
        return window.convertToScreen(convert(compositionLabel.frame, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int {
        NSNotFound
    }

    /// The input method did not use the key, such as Return or an arrow: send it as a key.
    override func doCommand(by selector: Selector) {
        guard let event = eventBeingInterpreted, !inputPaused else { return }
        send(event, pressed: true)
        pressedKeys.insert(event.keyCode)
    }
}
