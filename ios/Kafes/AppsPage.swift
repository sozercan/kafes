import SwiftUI

/// The apps of a PC, like a Home Screen. Kafes starts with it, and shows it again once connected.
struct AppsPage<Title: View, Controls: View>: View {
    /// What the PC listed, now or the last time.
    let installed: [InstalledApp]
    /// Windows apps that are open.
    var windows: [RemoteWindowInfo] = []
    /// What is on its way, and `nil` for nothing.
    var opening: String?
    /// Room for the Kafes button, where it would cover something.
    var trailing: CGFloat = 0
    /// The one for icons on the Home Screen, which can only connect to a PC that is saved.
    var pc: SavedPC?
    var show: (RemoteWindowInfo) -> Void = { _ in }
    let open: (String) -> Void
    var openDesktop: (() -> Void)?
    var beside: ((String) -> Void)?
    var showBeside: ((UInt32) -> Void)?
    var onSearchFocus: () -> Void = {}
    var compact = false
    @ViewBuilder let title: Title
    /// Next to the search field, or in its place.
    @ViewBuilder let controls: (_ search: AnyView) -> Controls

    @EnvironmentObject private var connection: Connection
    @AppStorage("recentPrograms") private var recents = ""
    @State private var search = ""
    @FocusState private var editingSearch: Bool
    @State private var forHomeScreen: HomeScreenApp?
    @State private var pairing: Program?

    /// Two next to each other on an iPhone, and room for more of the title on an iPad.
    private var paneWidth: CGFloat { compact ? 130 : 180 }

    private var text: String { search.trimmingCharacters(in: .whitespaces) }

    private var favorites: [Program] {
        Program.favorites(in: installed, recents: recents)
    }

    private var all: [Program] { installed.map(Program.installed) }

    /// What the search finds, each once.
    private var found: [Program] {
        Program.search(text, favorites: favorites, installed: installed)
    }

    var body: some View {
        ScrollView {
            Group {
                if text.isEmpty { apps } else { results }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.trailing, trailing)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        // An iPhone on its side has room for little above the keyboard.
        .toolbar(text.isEmpty ? .automatic : .hidden, for: .navigationBar)
        .scrollDismissesKeyboard(.immediately)
        .floatingBelow {
            VStack(spacing: 8) {
                if compact && text.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 16) {
                            ForEach(favorites) { entry in tile(entry) }
                        }.padding(.horizontal, 20)
                    }
                    .padding(.vertical, 8)
                    .background(Color.page)
                }
                controls(AnyView(searchField))
                    .padding(.horizontal, 20)
                    .padding(.trailing, trailing)
                    .padding(.bottom, 16)
                    .frame(maxWidth: 820)
            }
        }
        .background(Color.page.ignoresSafeArea())
        .sheet(item: $forHomeScreen) { HomeScreenGuide(app: $0) }
        .sheet(item: $pairing) { entry in
            if let pc {
                PairEditor(pc: pc, first: entry, programs: Program.searchAll(favorites: favorites, installed: installed))
            }
        }
    }

    private var apps: some View {
        VStack(alignment: .leading, spacing: 30) {
            title
            if let pc {
                PairShelf(pc: pc, open: open) { forHomeScreen = HomeScreenApp(pc: pc, program: $0) }
                    .id(pc.accountKey)
            }
            if !windows.isEmpty {
                section("Open") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: paneWidth, maximum: 260), spacing: 16)], alignment: .leading, spacing: 20) {
                        ForEach(windows, id: \.id) { app in
                            WindowPane(title: app.title, window: connection.windows[app.id]) { show(app) }
                                .contextMenu {
                                    if let showBeside {
                                        Button("Open on Other Side", systemImage: "rectangle.split.2x1") { showBeside(app.id) }
                                    }
                                }
                        }
                    }
                }
            }
            if !compact { tiles }
            if let openDesktop {
                Button(action: openDesktop) {
                    Label("Windows Desktop", systemImage: "desktopcomputer")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 52)
                        .background(Color.tile, in: Capsule())
                }
                .buttonStyle(PressedTile())
            }
            if !installed.isEmpty {
                section("All Apps") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12)], alignment: .leading, spacing: 2) {
                        ForEach(all) { row($0) }
                    }
                }
            }
        }
        .padding(.vertical, 20)
    }

    private var tiles: some View {
        section(windows.isEmpty ? nil : "Apps") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64, maximum: 92), spacing: 14, alignment: .topLeading)], alignment: .leading, spacing: 22) {
                ForEach(favorites) { entry in tile(entry) }
            }
        }
    }

    private func tile(_ entry: Program) -> some View {
        AppTile(title: entry.title, symbol: entry.symbol, icon: entry.image, isBusy: entry.id == opening) { start(entry.id) }
            .contextMenu { actions(entry) }
    }

    private var results: some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(found) { row($0) }
            // Also with something found: the name of a program can be a part of the name of an app.
            Button { start(text) } label: {
                HStack(spacing: 14) {
                    Image(systemName: "arrow.forward.circle").font(.title3).foregroundStyle(.secondary).frame(width: 28, height: 28)
                    Text("Run “\(text)”").lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 8)
    }

    /// Finds an app, or runs what Windows knows by a name or path.
    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search or run", text: $search)
                .focused($editingSearch)
                .onChange(of: editingSearch) { _, editing in if editing { onSearchFocus() } }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.go)
                // The first of those that are found, or the text itself, such as a path.
                .onSubmit {
                    guard !text.isEmpty else { return }
                    start(found.first?.id ?? text)
                }
            if !search.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { search = "" }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 50)
        .glass(in: Capsule(), isInteractive: true)
    }

    private func section<Content: View>(_ title: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title { Text(title).font(.headline).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader) }
            content()
        }
    }

    private func row(_ entry: Program) -> some View {
        Button { start(entry.id) } label: {
            HStack(spacing: 14) {
                Group {
                    if let image = entry.image {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else {
                        Image(systemName: entry.symbol).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 28, height: 28)
                Text(entry.title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .contextMenu { actions(entry) }
    }

    @ViewBuilder private func actions(_ entry: Program) -> some View {
        if let beside {
            Button("Open on Other Side", systemImage: "rectangle.split.2x1") { beside(entry.id) }
        }
        if let pc {
            Button("Create App Pair…", systemImage: "square.on.square") { pairing = entry }
            Button("Add to Home Screen…", systemImage: "plus.square.on.square") {
                forHomeScreen = HomeScreenApp(pc: pc, program: entry)
            }
        }
    }

    private func start(_ program: String) {
        search = ""
        if !Program.builtIn.contains(where: { $0.id == program }) {
            recents = Program.recents(recents, adding: program)
            KafesShortcuts.updateAppShortcutParameters()
        }
        open(program)
    }
}

/// The apps of the connected PC, in an app window that shows none of them.
struct LauncherView: View {
    @ObservedObject var appWindow: AppWindow
    let trailing: CGFloat
    let separate, canSplit, compact: Bool
    @EnvironmentObject private var connection: Connection
    @State private var opening: String?
    @State private var choosesFiles = false

    var body: some View {
        if let installed = connection.installed {
            Observing(installed: installed) { page($0) }
        } else {
            page([])
        }
    }

    /// The list of apps comes some time after the connection.
    private struct Observing<Content: View>: View {
        @ObservedObject var installed: InstalledApps
        @ViewBuilder let content: ([InstalledApp]) -> Content
        var body: some View { content(installed.apps) }
    }

    private func page(_ installed: [InstalledApp]) -> some View {
        AppsPage(
            installed: installed, windows: separate ? [] : connection.apps, opening: appWindow.isLaunching ? opening : nil, trailing: trailing,
            pc: connection.settings.flatMap { $0.insecure ? nil : $0.pc },
            show: { connection.show($0.id, in: appWindow) },
            open: { program in
                if AppPair.isPair(program) { connection.open(program, in: appWindow) }
                else if connection.launch(program, in: appWindow) { opening = program }
            },
            beside: canSplit ? { program in
                if let other = connection.split(appWindow) { connection.openExpected(program, in: other) }
            } : nil,
            showBeside: canSplit ? { id in
                if let other = connection.split(appWindow) { connection.show(id, in: other) }
            } : nil, onSearchFocus: { connection.focus(appWindow) }, compact: compact
        ) {
            HStack(spacing: 14) {
                Text(connection.settings?.host ?? "Kafes").font(.largeTitle.bold()).lineLimit(1).minimumScaleFactor(0.6)
                    .accessibilityAddTraits(.isHeader)
                // The tile that was tapped shows it by itself.
                if appWindow.isLaunching, opening == nil { ProgressView() }
            }
        } controls: { search in
            HStack(spacing: 12) {
                search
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
        }
        .onChange(of: appWindow.isLaunching) { _, isLaunching in if !isLaunching { opening = nil } }
    }
}

struct RunningApps: View {
    let appWindow: AppWindow
    @EnvironmentObject private var connection: Connection

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 18) {
                ForEach(connection.apps, id: \.id) { app in
                    WindowPane(title: app.title, window: connection.windows[app.id]) { connection.show(app.id, in: appWindow) }
                        .frame(maxWidth: 280)
                }
            }.padding(20)
        }
        .overlay {
            if connection.apps.isEmpty { Label("Choose an app below", systemImage: "arrow.down").foregroundStyle(.secondary) }
        }
        .background(Color.page)
    }
}

private struct AppTile: View {
    let title: String
    let symbol: String
    let icon: UIImage?
    let isBusy: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(spacing: 7) {
                ZStack {
                    if let icon {
                        Image(uiImage: icon).resizable().scaledToFit().frame(width: 40, height: 40)
                    } else {
                        Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(.primary)
                    }
                }
                .opacity(isBusy ? 0.25 : 1)
                .overlay { if isBusy { ProgressView() } }
                .frame(width: 64, height: 64)
                .background(Color.tile, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                // The icon says whose it is.
                Text(title.hasPrefix("Microsoft ") ? String(title.dropFirst(10)) : title).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressedTile())
        .accessibilityLabel(title)
        .accessibilityValue(isBusy ? "Opening" : "")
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
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: show) {
            VStack(alignment: .leading, spacing: 8) {
                Color.tile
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
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                Text(title).font(.footnote).lineLimit(1).padding(.horizontal, 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressedTile())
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
               let snapshot = window.visibleImage() {
                let image = UIImage(cgImage: snapshot)
                (paints, shown) = (window.paints, visible)
                // Much smaller than the window, which can fill the screen.
                let width = min(image.size.width, 260 * scale)
                let size = CGSize(width: width, height: width * image.size.height / image.size.width)
                if let small = await image.byPreparingThumbnail(ofSize: size), !Task.isCancelled { picture = small }
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
