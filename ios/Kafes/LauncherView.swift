import SwiftUI

/// What to open in an app window that shows no Windows app.
struct LauncherView: View {
    @ObservedObject var appWindow: AppWindow
    /// Room for the Kafes button, where it would cover something.
    let trailing: CGFloat
    @EnvironmentObject private var connection: Connection
    @AppStorage("recentPrograms") private var recents = ""
    @State private var search = ""
    @State private var choosesFiles = false

    var body: some View {
        ZStack {
            Backdrop()
            if let installed = connection.installed {
                Observing(installed: installed) { page($0) }
            } else {
                page([])
            }
        }
    }

    /// The list of apps comes some time after the connection.
    private struct Observing<Content: View>: View {
        @ObservedObject var installed: InstalledApps
        @ViewBuilder let content: ([InstalledApp]) -> Content
        var body: some View { content(installed.apps) }
    }

    /// Two next to each other on an iPhone, and room for more of the title on an iPad.
    private let paneWidth: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 180 : 130

    private var text: String { search.trimmingCharacters(in: .whitespaces) }

    /// Those that Kafes offers by itself, and what the user ran before.
    private var known: [Program] { (Program.builtIn + Program.recent(recents)).map { connection.program($0.id) } }

    private func page(_ installed: [InstalledApp]) -> some View {
        let all = text.isEmpty ? installed : installed.filter { $0.name.localizedStandardContains(text) }
        let known = known
        let favorites = text.isEmpty ? known : known.filter { $0.title.localizedStandardContains(text) }
        return ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                if appWindow.isLaunching {
                    HStack(spacing: 14) {
                        PaneMark(size: 22, isWorking: true)
                        Text("Opening…").font(.headline)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 14)
                    .glass(in: Capsule())
                    .transition(.opacity)
                }
                if text.isEmpty, !connection.apps.isEmpty {
                    section("Open now") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: paneWidth, maximum: 260), spacing: 16)], alignment: .leading, spacing: 20) {
                            ForEach(connection.apps, id: \.id) { app in
                                WindowPane(title: app.title, window: connection.windows[app.id]) { connection.show(app.id, in: appWindow) }
                            }
                        }
                    }
                }
                if !favorites.isEmpty {
                    section(text.isEmpty ? "Apps" : "Found") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72, maximum: 88), spacing: 12, alignment: .topLeading)], alignment: .leading, spacing: 22) {
                            ForEach(favorites) { program in
                                AppIcon(program: program, image: icon(of: program, installed)) { open(program.id) }
                            }
                        }
                    }
                }
                if !all.isEmpty {
                    section("All apps on this PC") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12)], alignment: .leading, spacing: 2) {
                            ForEach(all, id: \.id) { row($0) }
                        }
                    }
                }
                if !text.isEmpty {
                    // Also with something found: the name of a program can be a part of the name of an app.
                    Button {
                        let program = text
                        search = ""
                        open(program)
                    } label: {
                        Label("Run “\(text)”", systemImage: "arrow.forward.circle.fill").padding(.vertical, 4)
                    }
                    .glassButton()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .padding(.trailing, trailing)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
            .animation(.snappy, value: appWindow.isLaunching)
        }
        .scrollDismissesKeyboard(.immediately)
        .floating(at: .top) { bar(installed) }
    }

    /// Finds an app, or runs what Windows knows by a name or path.
    private func bar(_ installed: [InstalledApp]) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.75))
                TextField("Search or run", text: $search, prompt: Text("Search or run").foregroundStyle(.white.opacity(0.7)))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.go)
                    .onSubmit { run(installed) }
                if !search.isEmpty {
                    Button("Clear", systemImage: "xmark.circle.fill") { search = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 50)
            .glass(in: Capsule(), isInteractive: true)
            Button("Open Files…", systemImage: "doc") { choosesFiles = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .frame(width: 50, height: 50)
                .contentShape(Circle())
                .glass(in: Circle(), isInteractive: true)
                .fileImporter(isPresented: $choosesFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) {
                    switch $0 {
                    case let .success(urls): connection.open(urls, in: appWindow)
                    case let .failure(error):
                        connection.problem = .init(title: "Could not open the files", message: error.localizedDescription)
                    }
                }
        }
        .padding(.horizontal, 24)
        .padding(.trailing, trailing)
        .padding(.top, 16)
        .frame(maxWidth: 820)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title3.weight(.semibold)).fontWidth(.expanded).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func row(_ app: InstalledApp) -> some View {
        Button { open(app.program) } label: {
            HStack(spacing: 14) {
                Group {
                    if let image = app.icon.flatMap(UIImage.init(data:)) {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else {
                        Image(systemName: "app").foregroundStyle(.secondary)
                    }
                }
                .frame(width: 28, height: 28)
                Text(app.name).lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    /// Windows has the real icon of most of them.
    private func icon(of program: Program, _ installed: [InstalledApp]) -> UIImage? {
        installed.first { Program.isSame(program.id, as: $0.id) }?.icon.flatMap(UIImage.init(data:))
    }

    /// The first of those that are found, or the text itself, such as a path.
    private func run(_ installed: [InstalledApp]) {
        let text = text
        guard !text.isEmpty else { return }
        search = ""
        open(known.first { $0.title.localizedStandardContains(text) }?.id
            ?? installed.first { $0.name.localizedStandardContains(text) }?.program ?? text)
    }

    private func open(_ program: String) {
        if !Program.builtIn.contains(where: { $0.id == program }) {
            recents = Program.recents(recents, adding: program)
            KafesShortcuts.updateAppShortcutParameters()
        }
        connection.launch(program, in: appWindow)
    }
}

/// A Windows app that is open, as it looks now.
private struct WindowPane: View {
    let title: String
    let window: RemoteWindow?
    let show: () -> Void
    @Environment(\.displayScale) private var scale
    @State private var picture: UIImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        Button(action: show) {
            VStack(alignment: .leading, spacing: 10) {
                Color.white.opacity(0.08)
                    .overlay(alignment: .top) {
                        if let picture {
                            Image(uiImage: picture).resizable().scaledToFill()
                        } else {
                            Image(systemName: "macwindow").font(.largeTitle).foregroundStyle(.secondary)
                                .frame(maxHeight: .infinity)
                        }
                    }
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.7), .white.opacity(0.12)], startPoint: .top, endPoint: .bottom),
                                                lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
                Text(title).font(.footnote.weight(.medium)).lineLimit(1).padding(.horizontal, 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressedPane())
        .task(id: window.map(ObjectIdentifier.init)) { await follow() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isButton)
    }

    /// Windows goes on with what it does, such as a call.
    private func follow() async {
        picture = nil
        var (paints, shown) = (-1, CGRect.null)
        while !Task.isCancelled {
            if let window, let visible = window.info.visible?.cgRect, window.paints != paints || visible != shown,
               let image = snapshot(of: window, visible) {
                (paints, shown) = (window.paints, visible)
                // Much smaller than the window, which can fill the screen.
                let width = min(image.size.width, 260 * scale)
                let size = CGSize(width: width, height: width * image.size.height / image.size.width)
                if let small = await image.byPreparingThumbnail(ofSize: size), !Task.isCancelled { picture = small }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Without what is out of view, which Windows does not vouch for.
    private func snapshot(of window: RemoteWindow, _ visible: CGRect) -> UIImage? {
        let frame = window.info.frame.cgRect
        guard let surface = window.surface, !frame.isEmpty else { return nil }
        let (x, y) = (CGFloat(surface.width) / frame.width, CGFloat(surface.height) / frame.height)
        let part = CGRect(x: (visible.minX - frame.minX) * x, y: (visible.minY - frame.minY) * y,
                          width: visible.width * x, height: visible.height * y).integral
        return surface.makeImage()?.cropping(to: part).map(UIImage.init(cgImage:))
    }
}

private struct AppIcon: View {
    let program: Program
    let image: UIImage?
    let open: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: open) {
            VStack(spacing: 8) {
                Group {
                    if let image {
                        Image(uiImage: image).resizable().scaledToFit().padding(12).frame(width: 64, height: 64).background(.white.opacity(0.92))
                    } else {
                        Image(systemName: program.symbol).font(.system(size: 28, weight: .medium)).foregroundStyle(.white)
                            .frame(width: 64, height: 64).background(program.color.gradient)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom),
                                            lineWidth: 1))
                Text(program.title).font(.caption).lineLimit(1).minimumScaleFactor(0.85)
            }
            .frame(width: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressedPane())
        .accessibilityLabel(program.title)
    }
}

/// Gives way a little under the finger.
private struct PressedPane: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
    }
}
