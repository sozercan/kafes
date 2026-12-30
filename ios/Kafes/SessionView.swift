import SwiftUI

/// Windows in full screen, with one button for everything else.
struct SessionView: View {
    @ObservedObject var appWindow: AppWindow
    let frame: CGRect
    let size: CGSize
    let pad: CGRect?
    let split: Bool
    let canSplit: Bool
    let thumbPad: Binding<Bool>?
    let visible: Bool

    @EnvironmentObject private var connection: Connection
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsKeyboard = false
    @State private var canvas = CanvasReference()
    @State private var sharesScreen = false
    @State private var showsSettings = false
    @State private var zoomed = false
    @State private var precision = false
    /// Where the button is, as a part of its area, so that it stays visible as that changes.
    @State private var button = UnitPoint(x: 1, y: 0.5)
    @State private var buttonOffset = CGSize.zero
    /// What the on-screen keyboard and its bar cover at the bottom.
    @State private var covered: CGFloat = 0

    private var launcher: Bool {
        !connection.isDesktop && appWindow.windowID == nil && appWindow.opening == nil && connection.phase == .connected
    }

    private var laptop: Bool { pad != nil && thumbPad == nil }
    private var deck: Bool { laptop && !launcher && !showsKeyboard && covered < 60 && connection.phase == .connected }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black
            RemoteCanvasView(connection: connection, appWindow: appWindow, reference: canvas,
                             showsKeyboard: $showsKeyboard, zoomed: $zoomed, precision: precision, visible: visible)
                .frame(width: frame.width, height: frame.height)
                .offset(x: frame.minX, y: frame.minY)
            if let trackpad = pad, !launcher, !showsKeyboard, visible, connection.phase == .connected {
                controls(height: trackpad.height)
                    .frame(width: trackpad.width, height: trackpad.height)
                    .offset(x: trackpad.minX, y: trackpad.minY)
            }
            if launcher && visible {
                // Move the same search field above the fold when the keyboard covers it.
                let lower = laptop && covered < (pad?.height ?? 0) - 120
                let destination = lower ? pad ?? frame : frame
                let obscured = max(0, covered - (size.height - destination.maxY))
                if lower {
                    RunningApps(appWindow: appWindow)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                }
                launcherView(separate: lower || (split && appWindow.primary === appWindow && appWindow.companion?.windowID == nil))
                    .frame(width: destination.width, height: max(0, destination.height - obscured))
                    .offset(x: destination.minX, y: destination.minY)
            }
            Group {
                if connection.phase != .connected {
                    ProgressPanel(title: connection.settings?.host ?? "Kafes",
                                  text: connection.phase == .interrupted ? "Reconnecting…" : "Connecting…",
                                  note: connection.settings?.tunnel?.allowNote, isOverPicture: connection.phase == .interrupted) {
                        connection.disconnect()
                    }
                } else if connection.isDesktop, connection.desktopWindow !== appWindow {
                    ContentUnavailableView {
                        Label("The Windows desktop is in another window", systemImage: "macwindow.on.rectangle")
                    } actions: {
                        Button("Show Windows Apps Instead") { connection.switchMode() }.glassButton()
                    }
                    .background(Color.page)
                } else if !connection.isDesktop, let opening = appWindow.opening {
                    ProgressPanel(title: opening.title, text: "Opening…", isOverPicture: false) { connection.stopWaiting(in: appWindow) }
                }
            }
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
            // The card has all there is to do until then.
            if connection.phase != .connecting && !deck && visible { menuButton }
            if connection.presenting != nil && visible && !deck {
                Button("Stop Sharing", systemImage: "stop.circle.fill") { connection.stopPresenting() }
                    .buttonStyle(.borderedProminent).tint(.red).padding(8).offset(x: frame.minX, y: frame.minY)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            guard let window = canvas.canvas?.window,
                  let screen = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            // An iPad can show this window anywhere on the screen.
            let frame = window.convert(screen, from: window.screen.coordinateSpace)
            // One that floats leaves room beside it.
            let isDocked = frame.minX <= 1 && frame.maxX >= window.bounds.width - 1
            withAnimation(reduceMotion ? nil : .snappy) { covered = isDocked ? max(0, window.bounds.height - frame.minY) : 0 }
        }
        .sheet(isPresented: $sharesScreen) { ScreenShare() }
        .sheet(isPresented: $showsSettings) {
            if let settings = connection.settings {
                NavigationStack {
                    SettingsPage(host: settings.host, tailcat: settings.tunnel != nil, appWindow: appWindow) {}
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { showsSettings = false } }
                        }
                }
            }
        }
        // A broadcast goes on while the connection comes back, and this can stop it.
        .onChange(of: connection.phase) { _, phase in if phase != .connected, phase != .interrupted { sharesScreen = false } }
        .onChange(of: visible && connection.focused === appWindow && !launcher) { _, active in
            if active { canvas.canvas?.becomeFirstResponder() }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        // The taskbar is where the Home gesture starts.
        .defersSystemGestures(on: .all)
    }

    private func launcherView(separate: Bool) -> some View {
        LauncherView(appWindow: appWindow, trailing: separate || frame.maxX < size.width - diameter ? 0 : diameter,
                     separate: separate, canSplit: canSplit, compact: thumbPad != nil)
    }

    private func controls(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            if deck {
                HStack(spacing: 12) {
                    Button("Show Keyboard", systemImage: "keyboard") { showsKeyboard = true }
                        .labelStyle(.iconOnly).font(.title2).frame(width: 44, height: 48)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(connection.apps, id: \.id) { app in
                                Button { connection.show(app.id, in: appWindow) } label: {
                                    Label(app.title, systemImage: connection.icon(for: app.id))
                                        .lineLimit(1).frame(maxWidth: 152).padding(.horizontal, 12).frame(height: 40)
                                        .background(app.id == appWindow.windowID ? Color.accentColor : .tile, in: Capsule())
                                }
                            }
                        }
                    }
                    MeetingControls(appWindow: appWindow, share: { sharesScreen = true })
                    menu
                }
                .buttonStyle(.plain).padding(.horizontal, 14).frame(height: 54)
                if height >= 200 { DeckKeys(canvas: canvas).frame(height: 60) }
            }
            TrackpadView(canvas: canvas, swipe: swipe)
        }
    }

    private func swipe(_ direction: UISwipeGestureRecognizer.Direction) {
        guard !connection.isDesktop else { return }
        if direction == .up { return connection.showLauncher(in: appWindow) }
        // The server's z-order changes after every switch. Cycle in stable order.
        let ids = connection.apps.map(\.id).sorted()
        guard let index = ids.firstIndex(where: { $0 == appWindow.windowID }), ids.count > 1 else { return }
        connection.show(ids[(index + (direction == .left ? 1 : ids.count - 1)) % ids.count], in: appWindow)
    }

    private let diameter: CGFloat = 48

    /// Where the center of the button can be. Beside the camera of a closed iPhone Duo there is
    /// a strip without a picture, where the button covers nothing.
    private var buttonArea: CGRect {
        let margin = diameter / 2 + 8
        let left = max(margin, frame.minX / 2)
        let right = max(margin, (size.width - frame.maxX) / 2)
        return CGRect(x: left, y: frame.minY + margin + 16,
                      width: size.width - left - right,
                      height: max(0, min(frame.height, size.height - covered - frame.minY) - 2 * (margin + 16)))
    }

    private var menu: some View {
        let isDesktop = connection.isDesktop
        return KafesMenu(
            showsKeyboard: showsKeyboard, isDesktop: isDesktop,
            apps: connection.apps.map { .init(id: $0.id, title: $0.title, isShown: $0.id == appWindow.windowID) },
            showsApp: appWindow.windowID != nil,
            options: .init(split: split, canSplit: canSplit, zoomed: zoomed, precision: precision, thumb: thumbPad?.wrappedValue),
            canShareScreen: connection.settings?.choices.extras.screen == true && (connection.phase == .connected || connection.phase == .interrupted),
            canOpenWindow: supportsMultipleWindows && connection.canOpenWindow,
            diameter: diameter
        ) { choice in
            switch choice {
            case .keyboard: connection.focus(appWindow); showsKeyboard.toggle()
            case .zoom: canvas.canvas?.toggleReadable()
            case .precision: precision.toggle()
            case .thumb: thumbPad?.wrappedValue.toggle()
            case .split:
                if split { connection.focus(appWindow); appWindow.primary.expanded = true }
                else { connection.split(appWindow) }
            case .swap: connection.swapPanes(in: appWindow)
            case let .app(id): connection.show(id, in: appWindow)
            case .allApps: connection.showLauncher(in: appWindow)
            case .close: connection.closeApp(in: appWindow)
            case .shareScreen: sharesScreen = true
            case .newWindow: openWindow(id: "main")
            case .otherMode: connection.switchMode()
            case .settings: showsSettings = true
            case .disconnect: connection.disconnect()
            }
        }
        .equatable()
        .accessibilityLabel("Kafes menu")
        .accessibilityIdentifier("menu")
    }

    private var menuButton: some View {
        menu
            .accessibilityHint("Show the keyboard, switch windows or disconnect. Drag to move this button.")
            .accessibilityAction(named: "Move to left edge") { button.x = 0 }
            .accessibilityAction(named: "Move to right edge") { button.x = 1 }
            .accessibilityAction(named: "Reset position") { button = UnitPoint(x: 1, y: 0.5) }
            .position(x: buttonArea.minX + buttonArea.width * button.x, y: buttonArea.minY + buttonArea.height * button.y)
            .offset(buttonOffset)
            .highPriorityGesture(DragGesture(minimumDistance: 8)
                .onChanged { buttonOffset = $0.translation }
                .onEnded { drag in
                    defer { buttonOffset = .zero }
                    if thumbPad != nil, !connection.isDesktop, connection.apps.count > 1,
                       abs(drag.translation.width) > 44, abs(drag.translation.height) < 24, abs(drag.velocity.width) > 180 {
                        return swipe(drag.translation.width < 0 ? .left : .right)
                    }
                    func part(_ start: CGFloat, _ change: CGFloat, _ length: CGFloat) -> CGFloat {
                        length > 0 ? min(max(start + change / length, 0), 1) : start
                    }
                    button = UnitPoint(x: part(button.x, drag.translation.width, buttonArea.width),
                                       y: part(button.y, drag.translation.height, buttonArea.height))
                })
    }
}

/// The menu of the round button. iOS loses a tap in an open menu that it builds again, so that
/// only happens when something in it changes, and not each time that the connection does.
private struct KafesMenu: View, Equatable {
    struct App: Identifiable, Equatable {
        let id: UInt32
        let title: String
        let isShown: Bool
    }

    enum Choice { case keyboard, app(UInt32), allApps, close, shareScreen, newWindow, otherMode, settings, disconnect, split, swap, zoom, precision, thumb }

    struct Options: Equatable {
        let split, canSplit, zoomed, precision: Bool
        let thumb: Bool?
    }

    let showsKeyboard: Bool
    let isDesktop: Bool
    let apps: [App]
    let showsApp: Bool
    let options: Options
    let canShareScreen: Bool
    let canOpenWindow: Bool
    let diameter: CGFloat
    let choose: (Choice) -> Void

    /// `choose` does the same for as long as the view is there.
    static func == (a: KafesMenu, b: KafesMenu) -> Bool {
        a.showsKeyboard == b.showsKeyboard && a.isDesktop == b.isDesktop && a.apps == b.apps && a.showsApp == b.showsApp
            && a.canShareScreen == b.canShareScreen && a.canOpenWindow == b.canOpenWindow && a.diameter == b.diameter && a.options == b.options
    }

    var body: some View {
        Menu {
            Button(showsKeyboard ? "Hide Keyboard" : "Show Keyboard", systemImage: "keyboard") { choose(.keyboard) }
            if showsApp || isDesktop {
                Button(options.zoomed ? "Fit to Screen" : "Readable Size", systemImage: options.zoomed ? "minus.magnifyingglass" : "plus.magnifyingglass") { choose(.zoom) }
                Button(options.precision ? "Direct Touch" : "Precision Magnifier", systemImage: "scope") { choose(.precision) }
                if let thumb = options.thumb {
                    Button(thumb ? "Hide Thumb Trackpad" : "Thumb Trackpad", systemImage: "rectangle.bottomthird.inset.filled") { choose(.thumb) }
                }
            }
            if options.canSplit {
                Button(options.split ? "Expand This Side" : "Side by Side", systemImage: "rectangle.split.2x1") { choose(.split) }
                if options.split { Button("Swap Sides", systemImage: "arrow.left.arrow.right") { choose(.swap) } }
            }
            if !isDesktop {
                Section {
                    ForEach(apps) { app in
                        Button(app.title, systemImage: app.isShown ? "checkmark" : "macwindow") { choose(.app(app.id)) }
                            .accessibilityAddTraits(app.isShown ? .isSelected : [])
                    }
                    Button("All Apps", systemImage: "square.grid.2x2") { choose(.allApps) }
                    if showsApp { Button("Close This App", systemImage: "xmark") { choose(.close) } }
                }
            }
            Section {
                if canShareScreen {
                    Button("Share Screen…", systemImage: "rectangle.inset.filled.badge.record") { choose(.shareScreen) }
                }
                if canOpenWindow { Button("New Window", systemImage: "rectangle.split.2x1") { choose(.newWindow) } }
                Button(isDesktop ? "Switch to Windows Apps" : "Switch to Windows Desktop",
                       systemImage: isDesktop ? "macwindow.on.rectangle" : "desktopcomputer") { choose(.otherMode) }
                    .accessibilityHint("Reconnects to this PC.")
                Button("Settings", systemImage: "gearshape") { choose(.settings) }
                Button("Disconnect", systemImage: "eject", role: .destructive) { choose(.disconnect) }
            }
        } label: {
            Image(systemName: "square.grid.2x2.fill").font(.system(size: 19)).foregroundStyle(.white)
                .frame(width: diameter, height: diameter)
                .contentShape(Circle())
                .glass(in: Circle(), tint: .glassShade, isInteractive: true)
        }
        // Also where it opens upward.
        .menuOrder(.fixed)
    }
}

private struct ProgressPanel: View {
    let title: String
    let text: String
    var note: String?
    /// Whether there is a picture from before to dim, and not nothing yet.
    let isOverPicture: Bool
    let cancel: () -> Void

    var body: some View {
        if isOverPicture {
            Color.black.opacity(0.4).overlay {
                content.padding(28).glass(in: RoundedRectangle(cornerRadius: 34, style: .continuous)).padding(24)
            }
        } else {
            Color.page.overlay { content.padding(24) }
        }
    }

    private var content: some View {
        VStack(spacing: 20) {
            ProgressView().controlSize(.large).accessibilityHidden(true)
            VStack(spacing: 4) {
                Text(title).font(.headline).lineLimit(2).truncationMode(.middle).minimumScaleFactor(0.8)
                Text(text).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .accessibilityElement(children: .combine)
            if let note { Text(note).font(.footnote).multilineTextAlignment(.center) }
            // Glass does not go on glass.
            if isOverPicture {
                Button("Cancel", role: .cancel, action: cancel)
            } else {
                Button("Cancel", role: .cancel, action: cancel).buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: 320)
    }
}

/// Lets the trackpad below the fold reach the canvas above it.
@MainActor
final class CanvasReference {
    weak var canvas: RemoteCanvas?
}

private struct RemoteCanvasView: UIViewRepresentable {
    let connection: Connection
    let appWindow: AppWindow
    let reference: CanvasReference
    @Binding var showsKeyboard: Bool
    @Binding var zoomed: Bool
    let precision, visible: Bool

    func makeUIView(context: Context) -> RemoteCanvas {
        let canvas = RemoteCanvas(connection: connection, appWindow: appWindow)
        reference.canvas = canvas
        return canvas
    }

    func updateUIView(_ canvas: RemoteCanvas, context: Context) {
        canvas.onKeyboardHidden = { showsKeyboard = false }
        canvas.onZoomChanged = { zoomed = $0 }
        canvas.precision = precision
        canvas.visible = visible
        canvas.showsKeyboard = showsKeyboard
    }
}

private struct DeckKeys: UIViewRepresentable {
    let canvas: CanvasReference

    func makeUIView(context: Context) -> KeyBar {
        KeyBar(deck: true) { [weak canvas] in canvas?.canvas?.perform($0) }
    }

    func updateUIView(_ view: KeyBar, context: Context) {
        canvas.canvas?.deck = view
        view.selected = canvas.canvas?.sticky ?? []
    }
}

/// The lower half of an iPhone Duo that is partly folded like a laptop.
private struct TrackpadView: UIViewRepresentable {
    let canvas: CanvasReference
    let swipe: (UISwipeGestureRecognizer.Direction) -> Void

    func makeUIView(context: Context) -> Pad {
        Pad(canvas: canvas)
    }

    func updateUIView(_ view: Pad, context: Context) { view.swipe = swipe }

    final class Pad: UIView {
        private let reference: CanvasReference
        private let pane = CALayer()
        var swipe: ((UISwipeGestureRecognizer.Direction) -> Void)?

        init(canvas: CanvasReference) {
            reference = canvas
            super.init(frame: .zero)
            backgroundColor = .black
            pane.backgroundColor = UIColor(white: 1, alpha: 0.07).cgColor
            pane.borderColor = UIColor(white: 1, alpha: 0.16).cgColor
            pane.borderWidth = 1
            pane.cornerCurve = .continuous
            layer.addSublayer(pane)
            isAccessibilityElement = true
            accessibilityLabel = "Trackpad"
            accessibilityHint = "Slide one finger to move the pointer, tap to click, or use two fingers to scroll or right-click."
            accessibilityIdentifier = "trackpad"
            accessibilityTraits = .allowsDirectInteraction
            let move = UIPanGestureRecognizer(target: self, action: #selector(moved(_:)))
            move.maximumNumberOfTouches = 1
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
            scroll.minimumNumberOfTouches = 2
            scroll.maximumNumberOfTouches = 2
            addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
            for direction: UISwipeGestureRecognizer.Direction in [.left, .right, .up] {
                let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
                swipe.direction = direction
                swipe.numberOfTouchesRequired = 3
                addGestureRecognizer(swipe)
            }
            let rightTap = UITapGestureRecognizer(target: self, action: #selector(rightTapped))
            rightTap.numberOfTouchesRequired = 2
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            hold.minimumPressDuration = 0.35
            for gesture in [move, scroll, rightTap, hold, UITapGestureRecognizer(target: self, action: #selector(tapped))] {
                addGestureRecognizer(gesture)
            }
        }

        required init?(coder: NSCoder) {
            fatalError("not used")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pane.frame = bounds.insetBy(dx: 12, dy: 12)
            pane.cornerRadius = min(32, pane.bounds.height / 2)
            CATransaction.commit()
        }

        @objc private func moved(_ gesture: UIPanGestureRecognizer) {
            reference.canvas?.movePointer(by: gesture.translation(in: self))
            gesture.setTranslation(.zero, in: self)
        }

        @objc private func scrolled(_ gesture: UIPanGestureRecognizer) { reference.canvas?.scrollPointer(gesture) }
        @objc private func swiped(_ gesture: UISwipeGestureRecognizer) { swipe?(gesture.direction) }
        @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
            reference.canvas?.zoomPointer(gesture.scale)
            gesture.scale = 1
        }
        @objc private func held(_ gesture: UILongPressGestureRecognizer) { reference.canvas?.holdPointer(gesture) }
        @objc private func tapped() { reference.canvas?.tapPointer(.left) }
        @objc private func rightTapped() { reference.canvas?.tapPointer(.right) }
    }
}
