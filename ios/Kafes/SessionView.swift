import SwiftUI

/// Windows in full screen, with one button for everything else.
struct SessionView: View {
    @ObservedObject var appWindow: AppWindow
    let layout: SessionLayout
    let size: CGSize

    @EnvironmentObject private var connection: Connection
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var showsKeyboard = false
    @State private var canvas = CanvasReference()
    @State private var sharesScreen = false
    @State private var showsSettings = false
    /// Where the button is, as a part of its area, so that it stays visible as that changes.
    @State private var button = UnitPoint(x: 1, y: 0.5)
    @State private var buttonOffset = CGSize.zero
    /// What the on-screen keyboard and its bar cover at the bottom.
    @State private var covered: CGFloat = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black
            RemoteCanvasView(connection: connection, appWindow: appWindow, reference: canvas,
                             showsKeyboard: $showsKeyboard)
                .frame(width: layout.canvas.width, height: layout.canvas.height)
                .offset(x: layout.canvas.minX, y: layout.canvas.minY)
            if let trackpad = layout.trackpad {
                TrackpadView(canvas: canvas)
                    .frame(width: trackpad.width, height: trackpad.height)
                    .offset(x: trackpad.minX, y: trackpad.minY)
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
                } else if !connection.isDesktop, appWindow.windowID == nil {
                    // Beside the camera of a closed iPhone Duo, the button has a place of its own.
                    LauncherView(appWindow: appWindow, trailing: layout.canvas.maxX < size.width - diameter ? 0 : diameter)
                        // The trackpad can be below it.
                        .padding(.bottom, max(0, covered - (size.height - layout.canvas.maxY)))
                }
            }
            .frame(width: layout.canvas.width, height: layout.canvas.height)
            .offset(x: layout.canvas.minX, y: layout.canvas.minY)
            // The card has all there is to do until then.
            if connection.phase != .connecting { menuButton }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            guard let window = canvas.canvas?.window,
                  let screen = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            // An iPad can show this window anywhere on the screen.
            let frame = window.convert(screen, from: window.screen.coordinateSpace)
            // One that floats leaves room beside it.
            let isDocked = frame.minX <= 1 && frame.maxX >= window.bounds.width - 1
            withAnimation(.snappy) { covered = isDocked ? max(0, window.bounds.height - frame.minY) : 0 }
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
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        // The taskbar is where the Home gesture starts.
        .defersSystemGestures(on: .all)
    }

    private let diameter: CGFloat = 48

    /// Where the center of the button can be. Beside the camera of a closed iPhone Duo there is
    /// a strip without a picture, where the button covers nothing.
    private var buttonArea: CGRect {
        let margin = diameter / 2 + 8
        let left = max(margin, layout.canvas.minX / 2)
        let right = max(margin, (size.width - layout.canvas.maxX) / 2)
        return CGRect(x: left, y: layout.canvas.minY + margin + 16,
                      width: size.width - left - right,
                      height: max(0, min(layout.canvas.height, size.height - covered - layout.canvas.minY) - 2 * (margin + 16)))
    }

    private var menuButton: some View {
        Menu {
            Button(showsKeyboard ? "Hide Keyboard" : "Show Keyboard", systemImage: "keyboard") { showsKeyboard.toggle() }
            if !connection.isDesktop {
                Section {
                    ForEach(connection.apps, id: \.id) { app in
                        Button(app.title, systemImage: app.id == appWindow.windowID ? "checkmark" : "macwindow") {
                            connection.show(app.id, in: appWindow)
                        }
                    }
                    Button("All Apps", systemImage: "square.grid.2x2") { connection.showLauncher(in: appWindow) }
                    if appWindow.windowID != nil {
                        Button("Close This App", systemImage: "xmark") { connection.closeApp(in: appWindow) }
                    }
                }
            }
            Section {
                if connection.settings?.screen == true, connection.phase == .connected || connection.phase == .interrupted {
                    Button("Share Screen…", systemImage: "rectangle.inset.filled.badge.record") { sharesScreen = true }
                }
                // There are two columns. More windows, which iOS can open, have to share the first.
                if supportsMultipleWindows, !connection.isDesktop, connection.appWindows.count < Columns.count {
                    Button("New Window", systemImage: "rectangle.split.2x1") { openWindow(id: "main") }
                }
                Button(connection.isDesktop ? "Switch to Windows Apps" : "Switch to Windows Desktop",
                       systemImage: connection.isDesktop ? "macwindow.on.rectangle" : "desktopcomputer") {
                    connection.switchMode()
                }
                Button("Settings", systemImage: "gearshape") { showsSettings = true }
                Button("Disconnect", systemImage: "eject", role: .destructive) { connection.disconnect() }
            }
        } label: {
            Image(systemName: "square.grid.2x2.fill").font(.system(size: 19)).foregroundStyle(.white)
                .frame(width: diameter, height: diameter)
                .contentShape(Circle())
                .glass(in: Circle(), tint: .glassShade, isInteractive: true)
        }
        // Also where it opens upward.
        .menuOrder(.fixed)
        .accessibilityLabel("Kafes menu")
        .accessibilityIdentifier("menu")
        .position(x: buttonArea.minX + buttonArea.width * button.x, y: buttonArea.minY + buttonArea.height * button.y)
        .offset(buttonOffset)
        .highPriorityGesture(DragGesture(minimumDistance: 8)
            .onChanged { buttonOffset = $0.translation }
            .onEnded { drag in
                func part(_ start: CGFloat, _ change: CGFloat, _ length: CGFloat) -> CGFloat {
                    length > 0 ? min(max(start + change / length, 0), 1) : start
                }
                button = UnitPoint(x: part(button.x, drag.translation.width, buttonArea.width),
                                   y: part(button.y, drag.translation.height, buttonArea.height))
                buttonOffset = .zero
            })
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
            ProgressView().controlSize(.large)
            VStack(spacing: 4) {
                Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.6)
                Text(text).foregroundStyle(.secondary)
            }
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

    func makeUIView(context: Context) -> RemoteCanvas {
        let canvas = RemoteCanvas(connection: connection, appWindow: appWindow)
        reference.canvas = canvas
        return canvas
    }

    func updateUIView(_ canvas: RemoteCanvas, context: Context) {
        canvas.onKeyboardHidden = { showsKeyboard = false }
        canvas.showsKeyboard = showsKeyboard
    }
}

/// The lower half of an iPhone Duo that is partly folded like a laptop.
private struct TrackpadView: UIViewRepresentable {
    let canvas: CanvasReference

    func makeUIView(context: Context) -> Pad {
        Pad(canvas: canvas)
    }

    func updateUIView(_ view: Pad, context: Context) {}

    final class Pad: UIView {
        private let reference: CanvasReference
        private let pane = CALayer()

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
            accessibilityIdentifier = "trackpad"
            accessibilityTraits = .allowsDirectInteraction
            let move = UIPanGestureRecognizer(target: self, action: #selector(moved(_:)))
            move.maximumNumberOfTouches = 1
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
            scroll.minimumNumberOfTouches = 2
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

        @objc private func scrolled(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began { reference.canvas?.startScrolling() }
            reference.canvas?.scroll(by: gesture.translation(in: self))
            gesture.setTranslation(.zero, in: self)
        }

        @objc private func held(_ gesture: UILongPressGestureRecognizer) { reference.canvas?.holdPointer(gesture) }
        @objc private func tapped() { reference.canvas?.tapPointer(.left) }
        @objc private func rightTapped() { reference.canvas?.tapPointer(.right) }
    }
}
