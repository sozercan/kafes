import AppKit
import CKafes
import IOSurface

/// What a remote window's view needs from its owner.
protocol RemoteInputTarget: AnyObject {
    var control: RemoteControl { get }
    var geometry: DesktopGeometry { get }
    func pointerLocation(for event: NSEvent?) -> CGPoint
    var cursor: NSCursor { get }
    var textInputFrame: CGRect? { get }
    /// Whether the selected keyboard input source composes text (an input method).
    var usesInputMethod: Bool { get }
    var usesDesktopTextInput: Bool { get }
    /// The pointer moved with the left button down. `true` when the window follows it on
    /// the Mac, so the server must not see the move.
    func pointerDragged(in window: RemoteWindow) -> Bool
    /// The left button is about to come up.
    func buttonReleasing(in window: RemoteWindow)
}

/// One remote window: a borderless Mac window showing the window's pixels.
final class RemoteWindow: NSWindow {
    var info: RemoteWindowInfo
    let remoteView: RemoteContentView
    /// Whether any pixels arrived yet; the window stays off screen until then.
    var hasPixels = false
    /// Where the left button last went down, and the window's whole frame and shown part
    /// then. `nil` when the window was not shown.
    private(set) var press: (pointer: CGPoint, frame: KafesRect, visible: KafesRect)?
    /// The move or resize the Mac is doing, while the server waits for its result.
    var moveSize: LocalMoveSize?
    /// Counts moves and resizes, so a late timeout leaves a newer one alone.
    var moveSizeCount = 0

    init(info: RemoteWindowInfo, target: RemoteInputTarget) {
        self.info = info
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
        collectionBehavior = info.isTransient ? [.transient, .ignoresCycle] : [.managed]
        level = info.isTransient ? .popUpMenu : .normal
        contentView = remoteView
        initialFirstResponder = remoteView
    }

    override var canBecomeKey: Bool {
        !info.isTransient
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
    private struct Buffer {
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
            if dirty.count < 8 {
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
        layer.minificationFilter = window is WorkspaceWindow ? .linear : .nearest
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

/// Shows a remote window's pixels and turns Mac input into session input.
final class RemoteContentView: NSView {
    /// The window manager; gone once the session ended, after which input is dropped.
    private weak var target: RemoteInputTarget?
    var remoteWindow: RemoteWindow? { window as? RemoteWindow }
    private let surfaceView = SurfaceView()
    private let compositionLabel = NSTextField(labelWithString: "")
    private(set) var surface: WindowSurface?
    /// Keys whose press went out as a scancode, so their release does too.
    private var pressedKeys = Set<UInt16>()
    private var deferredModifiers = Set<UInt16>()
    // After a desktop layout change, left Option remains Windows Alt.
    // Wait for the chord to decide whether right Option produces text.
    private enum OptionUse { case pending, text, alt }
    private var rightOption: OptionUse?
    private var markedText = ""
    private var eventBeingInterpreted: NSEvent?
    private var horizontalScroll = ScrollDelta()
    private var verticalScroll = ScrollDelta()

    init(target: RemoteInputTarget) {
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
        surface = bitmap
        surfaceView.surface = bitmap
    }

    /// A scaled graphics surface can have more pixels than the window. Fit it to the
    /// whole window so clipping at a desktop edge only changes which part is shown.
    func setContentFrame(_ frame: CGRect) {
        if surfaceView.frame != frame { surfaceView.cancelScroll() }
        surfaceView.frame = frame
    }

    // MARK: Mouse

    private var resizingDesktop: Bool { (window as? WorkspaceWindow)?.awaitingResize == true }

    private func button(_ button: UInt8, pressed: Bool, event: NSEvent) {
        surfaceView.cancelScroll()
        // Always finish a drag that started before the resize.
        guard let target, !pressed || !resizingDesktop else { return }
        if pressed { useRightOption(as: .alt) }
        let point = target.pointerLocation(for: event)
        if pressed, button == 0 { remoteWindow?.leftButtonPressed(at: point) }
        let position = target.geometry.desktopPoint(for: point)
        target.control.mouseButton(x: position.x, y: position.y, button: button, pressed: pressed)
    }

    private func pointerMoved(_ event: NSEvent) {
        guard let target, !resizingDesktop else { return }
        let position = target.geometry.desktopPoint(for: target.pointerLocation(for: event))
        target.control.mouseMove(x: position.x, y: position.y)
    }

    /// Mac button numbers 2, 3 and 4 are middle, back and forward.
    private func otherButton(_ event: NSEvent) -> UInt8? {
        switch event.buttonNumber {
        case 2: return 1
        case 3: return 3
        case 4: return 4
        default: return nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        button(0, pressed: true, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let remoteWindow {
            target?.buttonReleasing(in: remoteWindow)
            remoteWindow.leftButtonReleased()
        }
        button(0, pressed: false, event: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        button(2, pressed: true, event: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        button(2, pressed: false, event: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if let number = otherButton(event) {
            button(number, pressed: true, event: event)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        if let number = otherButton(event) {
            button(number, pressed: false, event: event)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        target?.cursor.set()
        pointerMoved(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if let remoteWindow, target?.pointerDragged(in: remoteWindow) == true {
            return
        }
        pointerMoved(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        pointerMoved(event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        pointerMoved(event)
    }

    override func cursorUpdate(with event: NSEvent) {
        target?.cursor.set()
    }

    override func scrollWheel(with event: NSEvent) {
        guard !resizingDesktop else { return }
        if event.phase == .began || event.phase == .cancelled || event.momentumPhase == .cancelled {
            horizontalScroll = ScrollDelta()
            verticalScroll = ScrollDelta()
            if event.phase != .began {
                surfaceView.cancelScroll()
                return
            }
        }
        // A wheel mouse has no gesture phases. The pointer could have moved
        // to a different pane while we were waiting for the new desktop.
        if event.phase == .began || window is WorkspaceWindow { pointerMoved(event) }
        let precise = event.hasPreciseScrollingDeltas
        let vertical = verticalScroll.units(event.scrollingDeltaY, precise: precise)
        let horizontal = horizontalScroll.units(-event.scrollingDeltaX, precise: precise)
        if vertical != 0 || horizontal != 0 {
            useRightOption(as: .alt)
            FrameTrace.mark("Wheel from AppKit", windowID: remoteWindow?.info.id)
            if vertical != 0, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                surfaceView.wheel(vertical)
            } else {
                surfaceView.cancelScroll()
            }
        }
        if vertical != 0 {
            target?.control.mouseWheel(vertical: true, units: vertical)
        }
        if horizontal != 0 {
            target?.control.mouseWheel(vertical: false, units: horizontal)
        }
        if event.phase == .ended || event.momentumPhase == .ended {
            horizontalScroll = ScrollDelta()
            verticalScroll = ScrollDelta()
        }
    }

    // MARK: Keyboard

    /// Command shortcuts go to Windows, as Ctrl shortcuts by default, before the Mac menus
    /// see them. A few stay with the Mac: Quit, Hide, Minimize and window cycling.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.contains(.command), window?.isKeyWindow == true else {
            return false
        }
        if window is WorkspaceWindow {
            guard window?.firstResponder === self else { return false }
            if event.keyCode == 0x03, event.modifierFlags.contains(.control) { return false } // ⌃⌘F
        }
        let keptByTheMac: Set<UInt16> = [0x0C, 0x04, 0x2E, 0x32] // Q, H, M, `
        if keptByTheMac.contains(event.keyCode) {
            return false
        }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        // RDP can replay queued input on a different focus after a resize
        // reconnect. Keep releasing earlier keys, but don't start new input.
        guard !resizingDesktop else { return }
        surfaceView.cancelScroll()
        let command = event.modifierFlags.contains(.command)
        let desktopText = shouldTranslateDesktopKey(event)
        if !command, !pressedKeys.contains(event.keyCode), desktopText || target?.usesInputMethod == true {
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
                    target?.control.text(text)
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
        guard target?.usesDesktopTextInput == true,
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
        if pressed { useRightOption(as: .alt) }
        target?.control.key(macKeyCode: KeyboardLayout.keyCode(for: event), pressed: pressed)
    }

    private func useRightOption(as use: OptionUse) {
        guard let previous = rightOption, previous != use else { return }
        if previous == .alt || use == .alt {
            target?.control.key(macKeyCode: 0x3D, pressed: use == .alt)
        }
        rightOption = use
    }

    private func pressModifier(_ code: UInt16) {
        if code == 0x3D, target?.usesDesktopTextInput == true {
            rightOption = .pending
        } else {
            target?.control.key(macKeyCode: code, pressed: true)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        // The device-dependent flag bits tell the left and right modifier keys apart.
        let deviceBit: UInt
        switch event.keyCode {
        case 0x3B: deviceBit = 0x0001 // Left Control
        case 0x38: deviceBit = 0x0002 // Left Shift
        case 0x3C: deviceBit = 0x0004 // Right Shift
        case 0x37: deviceBit = 0x0008 // Left Command
        case 0x36: deviceBit = 0x0010 // Right Command
        case 0x3A: deviceBit = 0x0020 // Left Option
        case 0x3D: deviceBit = 0x0040 // Right Option
        case 0x3E: deviceBit = 0x2000 // Right Control
        case 0x39:
            guard !resizingDesktop else { return }
            // Caps Lock reports each toggle once; Windows toggles on a full key press.
            target?.control.key(macKeyCode: event.keyCode, pressed: true)
            target?.control.key(macKeyCode: event.keyCode, pressed: false)
            return
        default:
            return
        }
        let pressed = event.modifierFlags.rawValue & deviceBit != 0
        if pressed {
            if resizingDesktop { deferredModifiers.insert(event.keyCode) } else { pressModifier(event.keyCode) }
            return
        }
        if deferredModifiers.remove(event.keyCode) != nil { return }
        if event.keyCode == 0x3D, let use = rightOption {
            rightOption = nil
            if use == .text { return }
            if use == .pending {
                // A standalone tap still opens the Windows menu.
                guard !resizingDesktop else { return }
                target?.control.key(macKeyCode: event.keyCode, pressed: true)
            }
        }
        target?.control.key(macKeyCode: event.keyCode, pressed: false)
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
        rightOption = nil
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

// The local input method handles composition. Use the Windows input area when
// available, otherwise keep the preedit text near the bottom of the window.
extension RemoteContentView: NSTextInputClient {
    private func plainText(_ string: Any) -> String {
        (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        setComposition("")
        guard !resizingDesktop else { return }
        target?.control.text(plainText(string))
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
        guard let event = eventBeingInterpreted, !resizingDesktop else { return }
        send(event, pressed: true)
        pressedKeys.insert(event.keyCode)
    }
}
