import SwiftUI

/// Windows in full screen, with one button for everything else.
struct SessionView: View {
    @ObservedObject var appWindow: AppWindow
    let layout: SessionLayout
    let size: CGSize

    @EnvironmentObject private var connection: Connection
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @AppStorage("touchMode") private var touchMode = TouchMode.direct
    @State private var showsKeyboard = false
    @State private var canvas = CanvasReference()
    @State private var sharesScreen = false
    /// Where the button is, as a part of its area, so that it stays visible as that changes.
    @State private var button = UnitPoint(x: 1, y: 0.5)
    @State private var buttonOffset = CGSize.zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black
            RemoteCanvasView(connection: connection, appWindow: appWindow, reference: canvas,
                             touchMode: touchMode, showsKeyboard: $showsKeyboard)
                .frame(width: layout.canvas.width, height: layout.canvas.height)
                .offset(x: layout.canvas.minX, y: layout.canvas.minY)
            if let trackpad = layout.trackpad {
                TrackpadView(canvas: canvas)
                    .frame(width: trackpad.width, height: trackpad.height)
                    .offset(x: trackpad.minX, y: trackpad.minY)
            }
            Group {
                if connection.phase != .connected {
                    ProgressPanel(text: connection.phase == .interrupted ? "Reconnecting…" : "Connecting…",
                                  note: connection.settings?.tunnel?.allowNote) {
                        connection.disconnect()
                    }
                } else if connection.isDesktop, connection.desktopWindow !== appWindow {
                    ContentUnavailableView {
                        Label("The Windows desktop is in another window", systemImage: "macwindow.on.rectangle")
                    } actions: {
                        Button("Show Windows Apps Instead") { connection.switchMode() }
                    }
                } else if !connection.isDesktop, appWindow.windowID == nil {
                    LauncherView(appWindow: appWindow)
                }
            }
            .frame(width: layout.canvas.width, height: layout.canvas.height)
            .offset(x: layout.canvas.minX, y: layout.canvas.minY)
            menuButton
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .sheet(isPresented: $sharesScreen) { ScreenShare() }
        // A broadcast goes on while the connection comes back, and this can stop it.
        .onChange(of: connection.phase) { _, phase in if phase != .connected, phase != .interrupted { sharesScreen = false } }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        // The taskbar is where the Home gesture starts.
        .defersSystemGestures(on: .all)
    }

    private let diameter: CGFloat = 44

    /// Where the center of the button can be. Beside the camera of a closed iPhone Duo there is
    /// a strip without a picture, where the button covers nothing.
    private var buttonArea: CGRect {
        let margin = diameter / 2 + 8
        let left = max(margin, layout.canvas.minX / 2)
        let right = max(margin, (size.width - layout.canvas.maxX) / 2)
        return CGRect(x: left, y: layout.canvas.minY + margin + 16,
                      width: size.width - left - right, height: layout.canvas.height - 2 * (margin + 16))
    }

    private var menuButton: some View {
        Menu {
            Button(showsKeyboard ? "Hide Keyboard" : "Show Keyboard", systemImage: "keyboard") { showsKeyboard.toggle() }
            Picker("Touch", selection: $touchMode) {
                Label("Touch Directly", systemImage: "hand.point.up.left").tag(TouchMode.direct)
                Label("Use as Trackpad", systemImage: "cursorarrow.motionlines").tag(TouchMode.trackpad)
            }
            .pickerStyle(.inline)
            if !connection.isDesktop {
                Section("Windows Apps") {
                    ForEach(connection.apps, id: \.id) { app in
                        Button(app.title, systemImage: app.id == appWindow.windowID ? "checkmark" : "macwindow") {
                            connection.show(app.id, in: appWindow)
                        }
                    }
                    Button("Open App…", systemImage: "plus") { connection.showLauncher(in: appWindow) }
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
                Button("Disconnect", systemImage: "eject", role: .destructive) { connection.disconnect() }
            }
        } label: {
            Image(systemName: "square.grid.2x2.fill")
                .foregroundStyle(.white)
                .frame(width: diameter, height: diameter)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.3)))
                .opacity(0.8)
                .contentShape(Circle())
        }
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
    let text: String
    var note: String?
    let cancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.5)
            VStack(spacing: 16) {
                ProgressView()
                Text(text)
                if let note { Text(note).font(.footnote).multilineTextAlignment(.center) }
                Button("Cancel", role: .cancel, action: cancel).buttonStyle(.bordered)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        }
    }
}

/// Starts programs in an app window that shows none.
struct LauncherView: View {
    @ObservedObject var appWindow: AppWindow
    @EnvironmentObject private var connection: Connection
    @AppStorage("recentPrograms") private var recents = ""
    @State private var program = ""
    @State private var choosesFiles = false
    @State private var search = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if appWindow.isLaunching {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Opening…")
                    }
                }
                if !connection.apps.isEmpty {
                    grid("Open on the PC", connection.apps.map(\.id)) { id in
                        tile(connection.apps.first { $0.id == id }?.title ?? "", "macwindow", .gray) {
                            connection.show(id, in: appWindow)
                        }
                    }
                }
                grid("Open an app", (Program.builtIn + Program.recent(recents)).map(\.id)) { id in
                    let program = connection.program(id)
                    tile(program.title, program.symbol, program.color) { connection.launch(id, in: appWindow) }
                }
                if let installed = connection.installed {
                    InstalledAppsView(installed: installed, search: $search) { open($0) }
                }
                Button("Open Files…", systemImage: "doc") { choosesFiles = true }
                    .buttonStyle(.bordered)
                    .fileImporter(isPresented: $choosesFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) {
                        switch $0 {
                        case let .success(urls): connection.open(urls, in: appWindow)
                        case let .failure(error):
                            connection.problem = .init(title: "Could not open the files", message: error.localizedDescription)
                        }
                    }
                HStack {
                    TextField("Program name or path", text: $program)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.go)
                        .onSubmit(run)
                    Button("Run", action: run).buttonStyle(.borderedProminent)
                        .disabled(program.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(24)
            .padding(.trailing, 40)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .background(Color(white: 0.1))
    }

    private func grid<ID: Hashable, Tile: View>(_ title: String, _ ids: [ID], @ViewBuilder tile: @escaping (ID) -> Tile) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 12) {
                ForEach(ids, id: \.self, content: tile)
            }
        }
    }

    private func tile(_ title: String, _ symbol: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title).foregroundStyle(color).frame(height: 32)
                Text(title).font(.footnote).lineLimit(2).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 92)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }

    private func run() {
        let program = program.trimmingCharacters(in: .whitespaces)
        guard !program.isEmpty else { return }
        self.program = ""
        open(program)
    }

    private func open(_ program: String) {
        recents = Program.recents(recents, adding: program)
        KafesShortcuts.updateAppShortcutParameters()
        connection.launch(program, in: appWindow)
    }
}

/// Every app in the Start menu of the PC, once Windows listed them.
private struct InstalledAppsView: View {
    @ObservedObject var installed: InstalledApps
    @Binding var search: String
    let open: (String) -> Void

    private var found: [InstalledApp] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? installed.apps : installed.apps.filter { $0.name.localizedStandardContains(text) }
    }

    var body: some View {
        if !installed.apps.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("All apps").font(.headline)
                TextField("Search", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { if let first = found.first { open(first.program) } }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(found, id: \.id) { app in
                        Button { open(app.program) } label: {
                            HStack(spacing: 12) {
                                icon(app).frame(width: 24, height: 24)
                                Text(app.name).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(10)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder private func icon(_ app: InstalledApp) -> some View {
        if let image = app.icon.flatMap(UIImage.init(data:)) {
            Image(uiImage: image).resizable().scaledToFit()
        } else {
            Image(systemName: "app").foregroundStyle(.secondary)
        }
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
    let touchMode: TouchMode
    @Binding var showsKeyboard: Bool

    func makeUIView(context: Context) -> RemoteCanvas {
        let canvas = RemoteCanvas(connection: connection, appWindow: appWindow)
        reference.canvas = canvas
        return canvas
    }

    func updateUIView(_ canvas: RemoteCanvas, context: Context) {
        canvas.onKeyboardHidden = { showsKeyboard = false }
        canvas.touchMode = touchMode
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

        init(canvas: CanvasReference) {
            reference = canvas
            super.init(frame: .zero)
            backgroundColor = UIColor(white: 0.12, alpha: 1)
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
