import CKafes
import SwiftUI

@main
struct KafesApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @Environment(\.scenePhase) private var phase
    @StateObject private var connection = Connection.shared

    init() {
        kafes_init_logging(ProcessInfo.processInfo.environment["KAFES_LOG"] ?? "warn")
        kafes_prepare_connection()
        PrintedDocuments.register()
        TailcatTunnel.register()
        NotificationTaps.register()
        kafes_screen_clear(true)
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            RootView().environmentObject(connection)
        }
        .commands {
            // Windows gets the shortcuts of these menus, such as ⌘N and ⌘Z.
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .saveItem) {}
            CommandGroup(replacing: .printItem) {}
            CommandGroup(replacing: .undoRedo) {}
            CommandGroup(replacing: .pasteboard) {}
            CommandGroup(replacing: .textEditing) {}
            CommandGroup(replacing: .textFormatting) {}
        }
        .onChange(of: phase) { _, phase in
            switch phase {
            case .background: connection.enteredBackground()
            case .active:
                connection.becameActive()
                PrintedDocuments.shared.showNext()
            default: break
            }
        }
    }
}

/// One window of the app: the connection form, or Windows once connected.
struct RootView: View {
    @EnvironmentObject private var connection: Connection
    @State private var appWindow = AppWindow()
    @Environment(\.displayScale) private var scale
    #if DEBUG
    @State private var mockFold = ProcessInfo.processInfo.environment["KAFES_MOCK_FOLD"]
    #endif

    var body: some View {
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            let full = displaySize(CGSize(width: proxy.size.width + insets.leading + insets.trailing,
                                          height: proxy.size.height + insets.top + insets.bottom))
            let layout = SessionLayout(
                size: full, insets: (insets.top, insets.leading, insets.trailing),
                fold: fold(proxy)?.offsetBy(dx: insets.leading, dy: insets.top)
            )
            let pixels = PixelSize(width: layout.canvas.width * scale, height: layout.canvas.height * scale)
            Group {
                if connection.phase == .disconnected {
                    ConnectView(appWindow: appWindow)
                } else {
                    WorkspaceView(appWindow: appWindow, layout: layout, size: full)
                        .id(appWindow.id)
                        .ignoresSafeArea()
                }
            }
            .onChange(of: PixelSize(width: full.width * scale, height: full.height * scale), initial: true) { _, whole in appWindow.whole = whole }
            .onChange(of: pixels, initial: true) { _, pixels in
                if connection.phase == .disconnected { connection.resize(appWindow, to: pixels) }
            }
            #if DEBUG
            .overlay(alignment: .topLeading) {
                if ProcessInfo.processInfo.environment["KAFES_MOCK_POSTURES"] == "1" {
                    Button("Change posture") {
                        switch mockFold {
                        case "book": mockFold = "closed"
                        case "closed": mockFold = "1"
                        case "1": mockFold = nil
                        default: mockFold = "book"
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 72).padding(.leading, 48)
                }
            }
            #endif
        }
        .ignoresSafeArea(.keyboard)
        .onAppear {
            appWindow = connection.add(appWindow)
            #if DEBUG
            connectToMockHost()
            #endif
        }
        .onDisappear { connection.remove(appWindow) }
        .onOpenURL { url in if url.isFileURL { connection.open([url], in: appWindow) } }
        .alert(item: $connection.problem) { problem in
            guard let (certificate, settings) = problem.retry else {
                return Alert(title: Text(problem.title), message: Text(problem.message))
            }
            return Alert(
                title: Text(problem.title), message: Text(problem.message),
                primaryButton: .destructive(Text("Trust and Connect")) {
                    connection.trust(certificate, settings: settings, from: appWindow)
                },
                secondaryButton: .cancel()
            )
        }
    }

    /// The crease of an iPhone Duo while it is partly folded.
    private func fold(_ proxy: GeometryProxy) -> CGRect? {
        #if DEBUG
        // The simulator cannot be folded from a test.
        if mockFold == "book" {
            return CGRect(x: proxy.size.width / 2 - 10, y: 0, width: 20, height: proxy.size.height)
        }
        if mockFold == "1" {
            return CGRect(x: 0, y: proxy.size.height / 2 - 10, width: proxy.size.width, height: 20)
        }
        #endif
        // Xcode 26 does not know about the fold.
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) { return proxy.reservedRegions(kind: .division).first?.frame }
        #endif
        return nil
    }

    private func displaySize(_ size: CGSize) -> CGSize {
        #if DEBUG
        if mockFold == "closed" { return CGSize(width: min(390, size.width), height: size.height) }
        #endif
        return size
    }

    #if DEBUG
    /// Development aid: connect to the mock host, which takes any login without authentication.
    private func connectToMockHost() {
        let environment = ProcessInfo.processInfo.environment
        guard let host = environment["KAFES_MOCK_HOST"], !host.isEmpty, connection.phase == .disconnected else { return }
        var settings = ConnectionSettings(host: host, username: "kafes", password: "kafes")
        settings.insecure = true
        settings.mode = environment["KAFES_MOCK_DESKTOP"] == "1" ? .desktop : .apps
        // Wait for the first layout, which decides the size of the desktop.
        DispatchQueue.main.async { connection.connect(settings, from: appWindow) }
    }
    #endif
}
