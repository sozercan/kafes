import SwiftUI

struct ConnectView: View {
    let appWindow: AppWindow
    @EnvironmentObject private var connection: Connection

    /// Saved only to connect: a pasted pairing code is here for a moment, and it is a secret.
    @State private var host = UserDefaults.standard.string(forKey: "lastHost") ?? ""
    // Editing the account in another scene must not replace this scene’s login.
    @State private var username = UserDefaults.standard.string(forKey: "lastUsername") ?? ""
    @State private var domain = UserDefaults.standard.string(forKey: "lastDomain") ?? ""
    @AppStorage("mode") private var mode = ConnectionSettings.Mode.apps
    @State private var savesPassword = UserDefaults.standard.object(forKey: "savesPassword") as? Bool ?? true
    @AppStorage("startProgram") private var startProgram = ""
    @AppStorage("recentPrograms") private var recents = ""
    @State private var usesTailcat = false
    /// The pairing code or address of a Tailcat server. Empty to use the saved one.
    @State private var address = ""
    @State private var copiedKey = false
    @State private var addressHost = ""
    @State private var usesWorkAccount = false
    @State private var staysSignedIn = true
    /// While Kafes prepares a connection, and the sign-in that is a part of it.
    @State private var preparing: SavedPC?
    @State private var preparation: Task<Void, Never>?
    @State private var signIn: WorkAccount?
    @State private var place = Place()
    @State private var replacement: Replacement?

    /// Another PC than before answers for a name. The user decides.
    private struct Replacement {
        let identity: EntraEnrollment
        let answer: CheckedContinuation<Bool, Never>
    }

    /// Tells which window of the app this form is in.
    private final class Place { weak var view: UIView? }

    private struct PlaceView: UIViewRepresentable {
        let place: Place

        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.isUserInteractionEnabled = false
            place.view = view
            return view
        }

        func updateUIView(_ view: UIView, context: Context) {}
    }

    @State private var password = ""
    @FocusState private var focus: Field?
    /// What to open there, or `nil` for what the options say.
    private enum Target: Equatable {
        case app(String), desktop
        /// A shortcut opens an app by itself then.
        case apps

        var program: String? { if case let .app(program) = self { program } else { nil } }
    }

    @State private var target: Target?
    /// As the PC of the start screen listed them last time.
    @State private var installed: [InstalledApp] = []
    @State private var request: ConnectRequest?
    /// `accountKey` of the PC that the user chose.
    @AppStorage("homePC") private var homePC = ""
    private enum Step: Hashable { case settings, form }

    /// What is on top of the apps.
    @State private var path: [Step] = []
    /// The PC that the form is for, or `nil` for a new one.
    @State private var edited: SavedPC?
    @State private var asksForPassword = false
    /// Whether to ask before the PC goes away.
    @State private var removes = false

    private enum Field { case host, username, password, domain, address }

    private var canConnect: Bool {
        preparing == nil && !host.trimmed.isEmpty && !username.trimmed.isEmpty && (signsIn || !password.isEmpty)
    }
    /// With a work account, which only works through Tailcat.
    private var signsIn: Bool { usesTailcat && usesWorkAccount }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let home { page(of: home) } else { form.navigationTitle("Connect to a PC").navigationBarTitleDisplayMode(.inline) }
            }
            .navigationDestination(for: Step.self) { step in
                switch step {
                case .settings: settingsPage
                case .form:
                    form.navigationTitle(edited?.host ?? "New PC").navigationBarTitleDisplayMode(.inline)
                        .task {
                            guard asksForPassword else { return }
                            asksForPassword = false
                            // Not before the form is in place.
                            try? await Task.sleep(for: .seconds(0.6))
                            guard !Task.isCancelled, focus == nil, !signsIn else { return }
                            focus = .password
                        }
                }
            }
            .alert(
                "Replace the pairing for “\(replacement?.identity.pc ?? "")”?",
                isPresented: Binding(get: { replacement != nil }, set: { _ in }), presenting: replacement
            ) { replacement in
                Button("Use New Pairing", role: .destructive) { answer(replacement, true) }
                Button("Cancel", role: .cancel) { answer(replacement, false) }
            } message: { replacement in
                Text("""
                The Tailcat server key, device, tenant or signing certificate changed. Verify the change with your \
                administrator before continuing. Kafes saves it after a successful connection.

                Tenant: \(replacement.identity.tenant.uuidString)
                Device: \(replacement.identity.device.uuidString)
                """)
            }
        }
        .background(PlaceView(place: place))
        // A password must never go to another PC or account than the one it was entered for.
        .onChange(of: entered, initial: true) {
            fillPassword(for: entered)
            staysSignedIn = WorkAccount.staysSignedIn(entered)
            // Another account on the same PC can have connected directly since.
            if WorkAccount.isUsed(for: entered) { (usesTailcat, usesWorkAccount) = (true, true) }
        }
        // Another window of this app can remove the PC.
        .onChange(of: connection.savedPCs) { before, now in
            if before.contains(entered), !now.contains(entered) { password = "" }
        }
        .onChange(of: host.trimmed, initial: true) { _, host in
            if let code = Tailcat.PairingCode(host) { return fill(code) }
            // An address belongs to the PC it was entered for.
            if addressHost.lowercased() != host.lowercased() {
                // Another user of the PC goes on with what works for them.
                let user = username.trimmed.isEmpty ? nil : username.trimmed
                address = connection.unsavedPairing(for: host, username: user) ?? ""
                if !address.isEmpty { (usesTailcat, usesWorkAccount) = (true, true) }
            }
            // Never silently switch from a tunnel to a direct connection.
            if TailcatRoute.isUsed(host: host) { usesTailcat = true }
        }
        .onChange(of: address) { _, address in
            if let code = Tailcat.PairingCode(address) { return fill(code) }
            addressHost = host.trimmed
        }
        // A work account has no domain here, and is looked up without one.
        .onChange(of: signsIn, initial: true) { _, signsIn in if signsIn { domain = "" } }
        // A PC that is removed meanwhile would come back once it is connected.
        .onChange(of: connection.savedPCs) { before, now in
            guard let preparing, before.contains(preparing), !now.contains(preparing) else { return }
            preparation?.cancel()
            signIn?.cancel()
            if let replacement { answer(replacement, false) }
        }
        .onReceive(connection.$request) { request in Task { take(request) } }
        // Another window of this app connected, which this must not replace.
        .onDisappear {
            preparation?.cancel()
            signIn?.cancel()
            if let replacement { answer(replacement, false) }
        }
    }

    @ViewBuilder private var waitingFiles: some View {
        if !connection.waitingFiles.isEmpty {
            Label("Connect to open \(connection.waitingFiles.map(\.lastPathComponent).formatted()).", systemImage: "doc")
        }
    }

    /// The PC whose apps are here, whatever the form is for at the moment.
    private var home: SavedPC? {
        let last = UserDefaults.standard.string(forKey: "lastHost")?.lowercased()
        return connection.savedPCs.first { $0.accountKey == homePC }
            ?? connection.savedPCs.first { $0.host.lowercased() == last } ?? connection.savedPCs.first
    }

    private func page(of pc: SavedPC) -> some View {
        AppsPage(
            installed: installed,
            opening: preparing == pc ? target?.program : nil, pc: pc,
            open: { connect(to: pc, for: .app($0)) }, openDesktop: { connect(to: pc, for: .desktop) }
        ) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    if connection.savedPCs.count > 1 {
                        Menu { pcPicker(pc) } label: {
                            HStack(spacing: 8) {
                                pcName(pc)
                                Image(systemName: "chevron.down").font(.headline).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Choose a saved PC or account.")
                    } else {
                        pcName(pc)
                    }
                    if preparing != nil, target?.program == nil { ProgressView("Connecting…") }
                }
                if connection.savedPCs.contains(where: { $0 != pc && $0.host.lowercased() == pc.host.lowercased() }) {
                    Text(pc.loginName).foregroundStyle(.secondary)
                }
                waitingFiles.foregroundStyle(.secondary)
            }
        } controls: { search in
            if signIn == nil { search } else { signInNote }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: pc, initial: true) { _, pc in
            installed = InstalledApps.saved(for: pc)
        }
        .toolbar {
            Button("Settings", systemImage: "gearshape") { path = [.settings] }.disabled(preparing != nil)
        }
    }

    @ViewBuilder private var settingsPage: some View {
        if let home {
            SettingsPage(host: home.host, tailcat: TailcatRoute.isUsed(host: home.host), appWindow: appWindow) {
                Section {
                    ForEach(connection.savedPCs, id: \.self) { pc in
                        Button { showForm(of: pc) } label: {
                            HStack {
                                Label {
                                    Text(pc.host)
                                    Text(pc.loginName)
                                } icon: {
                                    Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                                }
                                Spacer()
                                if pc == home {
                                    Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
                                }
                                Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary).accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(pc.host), \(pc.loginName)")
                        .accessibilityAddTraits(pc == home ? .isSelected : [])
                        .accessibilityHint("Edit sign-in details or remove this PC.")
                    }
                    Button("Add PC", action: addPC)
                } header: { Text("Saved PCs") }
                Section { startPicker } footer: {
                    Text("The Connect arrow uses this choice for all PCs. Tapping an app opens it instead.")
                }
            }
            // What one PC gets is not for another.
            .id(home)
        }
    }

    private func pcName(_ pc: SavedPC) -> some View {
        Text(pc.host).font(.largeTitle.bold()).lineLimit(1).minimumScaleFactor(0.6).accessibilityAddTraits(.isHeader)
    }

    private func pcPicker(_ pc: SavedPC) -> some View {
        Picker("PC", selection: Binding(get: { pc }, set: { homePC = $0.accountKey })) {
            ForEach(connection.savedPCs, id: \.self) { pc in
                // Two users can have the same PC.
                let isAlone = connection.savedPCs.filter { $0.host.lowercased() == pc.host.lowercased() }.count == 1
                Text(isAlone ? pc.host : "\(pc.host) (\(pc.loginName))").tag(pc)
            }
        }
        .pickerStyle(.inline)
        .disabled(preparing != nil)
    }

    private var startPicker: some View {
        Picker("When I connect, open", selection: start) {
            Text("All Apps").tag("")
            Text("Windows Desktop").tag(Self.desktop)
            ForEach(startPrograms) { Text($0.title).tag($0.id) }
        }
    }

    /// The color that iOS has for these is hard to read.
    private func hint(_ text: String) -> Text { Text(text).foregroundStyle(Color(.secondaryLabel)) }

    private var form: some View {
        Form {
            waitingFiles
            Section {
                TextField("Name or address", text: $host, prompt: hint("Name or address"))
                    .keyboardType(.URL)
                    .accessibilityHint("Enter the PC name or IP address, or paste a Kafes Helper pairing code.")
                    .focused($focus, equals: .host)
                    .onSubmit { focus = .username }
                    .submitLabel(.next)
                TextField(signsIn ? "Work email" : "User name", text: $username, prompt: hint(signsIn ? "Work email" : "User name"))
                    .textContentType(.username)
                    .keyboardType(signsIn ? .emailAddress : .default)
                    .focused($focus, equals: .username)
                    .onSubmit { if signsIn { connect() } else { focus = .password } }
                    .submitLabel(signsIn ? .go : .next)
                if signsIn {
                    Toggle("Keep me signed in", isOn: $staysSignedIn)
                } else {
                    SecureField("Password", text: $password, prompt: hint("Password"))
                        .textContentType(.password)
                        .focused($focus, equals: .password)
                        .onSubmit(connect)
                        .submitLabel(.go)
                    TextField("Domain (optional)", text: $domain, prompt: hint("Domain (optional)"))
                        .focused($focus, equals: .domain)
                        .submitLabel(.done)
                        .onSubmit { focus = nil }
                    Toggle("Save password in Keychain", isOn: $savesPassword)
                }
                if TailcatTunnel.isAvailable || usesTailcat {
                    Picker("Connection", selection: $usesTailcat) {
                        Text("Directly").tag(false)
                        Text("Through Tailcat").tag(true)
                    }
                }
                if usesTailcat {
                    SecureField("Pairing code", text: $address, prompt: hint("Pairing code, or empty if saved"))
                        .focused($focus, equals: .address)
                        .submitLabel(.done)
                        .onSubmit { focus = nil }
                    Button(copiedKey ? "Public Key Copied" : "Copy Key of This Device",
                           systemImage: copiedKey ? "checkmark" : "doc.on.doc", action: copyKey)
                        .accessibilityHint("Copies this device’s public key for your Tailcat server.")
                        .task(id: copiedKey) {
                            guard copiedKey else { return }
                            try? await Task.sleep(for: .seconds(3))
                            copiedKey = false
                        }
                    Toggle("Sign in with Microsoft Entra", isOn: $usesWorkAccount)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(usesTailcat
                        ? "Paste the pairing code from Kafes Helper on the PC. A Tailcat server needs the key of this device instead."
                        : "For a direct connection, run setup.ps1 on the PC and sign out. For Kafes Helper, paste its pairing code into Name or address.")
                    if !signsIn {
                        Text("Use your Windows password, not your Windows Hello PIN.")
                        if !savesPassword { Text("Connecting with saving off removes this account’s saved password.") }
                    }
                    Link(usesTailcat ? "Tailcat setup instructions" : "Windows setup instructions",
                         destination: URL(string: usesTailcat ? "https://github.com/sozercan/kafes/blob/main/docs/tailcat.md"
                                                              : "https://github.com/sozercan/kafes#2-set-up-windows")!)
                    if edited != nil { Text("Changes on this page are saved once you connect with the arrow.") }
                }
            }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            // One that is not set up for single apps still shows its desktop.
            if edited == nil { Section { startPicker } }
            if let edited, connection.savedPCs.contains(edited) {
                Section {
                    Button("Remove PC…", role: .destructive) { removes = true }
                        .frame(maxWidth: .infinity)
                        .confirmationDialog("Remove \(edited.host)?", isPresented: $removes, titleVisibility: .visible) {
                            Button("Remove", role: .destructive) {
                                password = ""
                                connection.forget(edited)
                                path = []
                            }
                        } message: {
                            Text("Kafes forgets the sign-in for \(edited.loginName) on \(edited.host). Nothing changes on the PC.")
                        }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .modifier(PageWidth())
        .safeAreaInset(edge: .bottom) { signInNote.padding(.horizontal, 20).padding(.bottom, 8) }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if preparing != nil { ProgressView().accessibilityLabel("Preparing connection") } else {
                    Button("Connect", systemImage: "arrow.right", action: connect).disabled(!canConnect)
                }
            }
        }
    }

    /// What to do on the PC or in the browser meanwhile.
    @ViewBuilder private var signInNote: some View {
        if let signIn {
            VStack(spacing: 14) {
                Text(signIn.status).font(.subheadline).multilineTextAlignment(.center)
                Button("Cancel", action: signIn.cancel)
            }
            .padding(20)
            .frame(maxWidth: 420)
            .glass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
    }

    private func fill(_ code: Tailcat.PairingCode) {
        // The code turns Tailcat on, and with it a work account that was chosen before.
        let signsIn = usesWorkAccount
        host = code.pc
        // The PC names its Windows account, not the work account.
        if !code.user.isEmpty, !signsIn || username.trimmed.isEmpty { username = code.user }
        domain = signsIn ? "" : code.domain
        usesTailcat = true
        addressHost = code.pc
        address = code.address
        focus = username.trimmed.isEmpty || signsIn ? .username : .password
    }

    private func copyKey() {
        do {
            UIPasteboard.general.string = try Tailcat().publicKey()
            copiedKey = true
        }
        catch { connection.problem = .init(title: "Could not copy the key", message: error.localizedDescription) }
    }

    /// `nil` to connect directly.
    private func tunnel(to host: String) async throws -> Tailcat.Tunnel? {
        guard usesTailcat else {
            if TailcatRoute.isUsed(host: host) { TailcatRoute.setUsed(false, host: host) }
            return nil
        }
        func make(_ confirm: (EntraEnrollment) -> Bool) throws -> Tailcat.Tunnel {
            try Tailcat().tunnel(
                host: host, address: address.trimmed, isUnpaired: TailcatRoute.isUnpaired(host: host), useEntra: usesWorkAccount,
                savedSetup: WorkAccount.setup(host: host), confirmReplacement: confirm
            )
        }
        let replacements = connection.replacements[host.lowercased()]
        var changed: EntraEnrollment?
        let tunnel: Tailcat.Tunnel
        do {
            tunnel = try make { changed = $0; return false }
        } catch {
            guard let changed, await confirm(changed) else { throw error }
            // While that question was open, another window can have got another pairing.
            guard replacements == connection.replacements[host.lowercased()] else {
                throw SessionError(message: "Another window of Kafes replaced the pairing. Check what you share, then connect again.")
            }
            tunnel = try make { _ in true }
        }
        // The pairing of a work account is saved only once it works.
        if tunnel.macNumber != nil, tunnel.pendingPairing == nil { TailcatRoute.setUnpaired(true, host: host) }
        TailcatRoute.setUsed(true, host: host)
        // Until then, it stays here for another try.
        if tunnel.pendingPairing == nil {
            // What the last PC with this name got is not for a new one.
            if !address.trimmed.isEmpty {
                DeviceSharing().save(host: host, tailcat: true)
                connection.replacements[host.lowercased(), default: 0] += 1
            }
            address = ""
        }
        return tunnel
    }

    private func confirm(_ identity: EntraEnrollment) async -> Bool {
        await withCheckedContinuation { replacement = Replacement(identity: identity, answer: $0) }
    }

    private func answer(_ replacement: Replacement, _ accepted: Bool) {
        self.replacement = nil
        replacement.answer.resume(returning: accepted)
    }

    /// No program can have this name.
    private static let desktop = "\n"

    private var start: Binding<String> {
        Binding(get: { mode == .desktop ? Self.desktop : startProgram }, set: {
            mode = $0 == Self.desktop ? .desktop : .apps
            if $0 != Self.desktop { startProgram = $0 }
        })
    }

    private var startPrograms: [Program] {
        let offered = Program.builtIn + Program.recent(recents)
        let isOffered = startProgram.isEmpty || offered.contains { $0.id == startProgram }
        return isOffered ? offered : offered + [Program.named(startProgram)]
    }

    private var entered: SavedPC {
        SavedPC(host: host.trimmed, username: username.trimmed, domain: domain.trimmed)
    }

    private func fillPassword(for pc: SavedPC) {
        password = savedPassword(for: pc)
        // The choice was for the last PC. Connecting without it deletes the password of this one.
        if !password.isEmpty { savesPassword = true }
    }

    private func savedPassword(for pc: SavedPC) -> String {
        connection.savedPCs.contains(pc) && !Keychain.isPendingAccount(pc.account, defaults: .standard) ? Keychain.password(account: pc.account) ?? "" : ""
    }

    private func addPC() {
        guard preparing == nil else { return }
        (host, username, domain, password, address, addressHost) = ("", "", "", "", "", "")
        (usesTailcat, usesWorkAccount, target) = (false, false, nil)
        edited = nil
        path.append(.form)
    }

    private func showForm(of pc: SavedPC) {
        guard preparing == nil else { return }
        select(pc)
        (edited, target) = (pc, nil)
        path.append(.form)
    }

    private func connect(to pc: SavedPC, for target: Target?) {
        guard preparing == nil else { return }
        select(pc)
        self.target = target
        guard password.isEmpty, !signsIn else { return connect() }
        (edited, asksForPassword) = (pc, true)
        path = [.form]
    }

    /// For a shortcut, which cannot sign in with a work account by itself.
    private func take(_ request: ConnectRequest?) {
        guard let request, request.window === appWindow, request.state == .waiting else { return }
        request.state = .preparing
        // Another connection can be on its way.
        guard preparing == nil else { return request.state = .finished }
        connect(to: request.pc, for: request.opensApp ? .apps : nil)
        // The user can have to enter something first.
        if preparing == nil { request.state = .finished } else { self.request = request }
    }

    private func select(_ pc: SavedPC) {
        (host, username, domain) = (pc.host, pc.username, pc.domain)
        let isWorkAccount = WorkAccount.isUsed(for: pc)
        // A new pairing that did not work yet is what the user wants, and not the one before it.
        // It is only for work accounts, so one that has a password here keeps what works for it.
        address = connection.unsavedPairing(for: pc.host, username: isWorkAccount ? nil : pc.username) ?? ""
        usesWorkAccount = isWorkAccount || !address.isEmpty
        addressHost = pc.host
        usesTailcat = usesWorkAccount || TailcatRoute.isUsed(host: pc.host)
        staysSignedIn = WorkAccount.staysSignedIn(pc)
        fillPassword(for: pc)
    }

    private func connect() {
        guard canConnect else { return }
        // The keyboard would hide what to do on the PC.
        focus = nil
        UserDefaults.standard.set(savesPassword, forKey: "savesPassword")
        guard !TailcatRoute.isAddress(host.trimmed) else {
            connection.problem = .init(
                title: "That is not the name of a PC",
                message: "The pairing code looks incomplete. Copy all of it, and paste it here again."
            )
            return
        }
        UserDefaults.standard.set(host.trimmed, forKey: "lastHost")
        UserDefaults.standard.set(username.trimmed, forKey: "lastUsername")
        UserDefaults.standard.set(signsIn ? "" : domain.trimmed, forKey: "lastDomain")
        let name = host.trimmed
        var choices = Choices.saved(host: name, tailcat: usesTailcat)
        if usesTailcat, !address.trimmed.isEmpty {
            // It can be another PC with the same name, which gets nothing without being asked for.
            choices.capture = DeviceSharing()
            connection.setExtras(.init(), host: name, tailcat: true)
        } else {
            choices.extras = connection.extras(host: name, tailcat: usesTailcat)
        }
        let (mode, startup): (ConnectionSettings.Mode, ConnectionSettings.Startup?) = switch target {
        case let .app(program): (.apps, .requested(program))
        case .apps: (.apps, nil)
        case .desktop: (.desktop, nil)
        case nil: (self.mode, .saved(startProgram))
        }
        var settings = ConnectionSettings(
            host: name, username: username.trimmed, password: signsIn ? "" : password, domain: signsIn ? "" : domain.trimmed,
            mode: mode, choices: choices, savesPassword: savesPassword, startup: startup
        )
        let capture = choices.capture
        homePC = settings.accountKey
        let (signsIn, staysSignedIn) = (signsIn, staysSignedIn)
        preparing = settings.pc
        preparation = Task {
            defer {
                (preparing, signIn) = (nil, nil)
                request?.state = .finished
                request = nil
            }
            do { settings.tunnel = try await tunnel(to: settings.host) } catch {
                // Not over the connection of another window.
                guard !Task.isCancelled else { return }
                connection.problem = .init(title: "Could not connect through Tailcat", message: error.localizedDescription)
                return
            }
            // Also counts the address that was just saved here.
            let replacements = connection.replacements[settings.host.lowercased()] ?? 0
            // Another window can have got another PC for this name since, which gets nothing that
            // was chosen for this one.
            @MainActor func isReplaced() -> Bool {
                guard replacements != connection.replacements[settings.host.lowercased()] ?? 0 else { return false }
                connection.problem = .init(
                    title: "\(settings.host) has a new pairing",
                    message: "Another window of Kafes replaced it. Check what you share, then connect again."
                )
                return true
            }
            let refused = await capture.request()
            // Another window of this app can have connected meanwhile, or the PC is removed.
            guard connection.phase == .disconnected, !Task.isCancelled else { return }
            if let refused {
                connection.problem = .init(
                    title: "Kafes cannot use the \(refused)",
                    message: "Allow it in Settings → Apps → Kafes, or do not share it with this PC."
                )
                return
            }
            if isReplaced() { return }
            // What a PC with a new pairing gets is saved with the pairing.
            if settings.tunnel?.pendingPairing == nil { capture.save(host: settings.host, tailcat: settings.tunnel != nil) }
            guard signsIn else { return connection.connect(settings, from: appWindow) }
            let signIn = WorkAccount(settings: settings, staysSignedIn: staysSignedIn, window: place.view?.window)
            self.signIn = signIn
            do {
                let request = try await signIn.start(confirm: confirm)
                guard connection.phase == .disconnected, !Task.isCancelled, !isReplaced() else { return }
                connection.connect(signIn.settings, authorization: request, from: appWindow)
            } catch is CancellationError {
            } catch {
                connection.problem = .init(title: "Could not sign in", message: error.localizedDescription)
            }
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
