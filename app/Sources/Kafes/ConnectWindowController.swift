import AppKit
import AVFoundation
import SwiftUI

/// Sign in to a Windows PC, optionally on behalf of Dock or Spotlight launchers.
final class ConnectWindowController: NSWindowController, NSTextFieldDelegate, NSWindowDelegate {
    var onConnect: ((ConnectionSettings) -> Void)?
    var confirmRegistration: (String, String, UUID, UUID?) -> Bool = { host, username, client, previous in
        let alert = NSAlert("Use a new Microsoft app registration for “\(host)”?", """
        Microsoft identifies accounts differently for each registration. Kafes can’t verify that \(username) is the same person as before.

        Continue only if you verified the account and client ID with your administrator. This gives the account access to the saved launchers for this PC.

        Client ID: \(client.uuidString)
        """)
        if let previous {
            alert.informativeText += "\n\nYou’ll also need to verify the saved account with client ID \(previous.uuidString)."
        }
        return alert.confirm("Use New Registration")
    }
    var confirmReplacement: (EntraEnrollment) -> Bool = { identity in
        let alert = NSAlert("Replace the pairing for “\(identity.pc)”?", """
        The Tailcat server key, device, tenant or signing certificate changed. Verify the change with your administrator before continuing. Kafes saves it after a successful connection.

        Tenant: \(identity.tenant.uuidString)
        Device: \(identity.device.uuidString)
        """)
        return alert.confirm("Use New Pairing")
    }

    struct SharingPrompts {
        var status: (AVMediaType) -> AVAuthorizationStatus = AVCaptureDevice.authorizationStatus
        var request: (AVMediaType, @escaping @MainActor @Sendable (Bool) -> Void) -> Void = { type, reply in
            AVCaptureDevice.requestAccess(for: type) { granted in
                DispatchQueue.main.async { reply(granted) }
            }
        }
        var chooseFolder: @MainActor () -> URL? = {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.prompt = "Share Folder"
            panel.message = "Windows apps can read, change and delete files in this folder for this connection."
            return panel.runModal() == .OK ? panel.url : nil
        }
    }

    var confirmRemoval: (SavedPC) -> Bool = { pc in
        let alert = NSAlert("Remove “\(pc.host)” from Kafes?",
                            "This also deletes the password or Microsoft sign-in Kafes saved for \(pc.loginName). Nothing changes on the PC.")
        return alert.confirm("Remove")
    }

    private static let formWidth: CGFloat = 364
    private static let margin: CGFloat = 24

    private let hostField = NSTextField()
    private lazy var route = NSSegmentedControl(labels: ["Direct", "Tailcat"], trackingMode: .selectOne,
                                                target: self, action: #selector(routeChanged))
    private let addressField = NSSecureTextField()
    private lazy var addressRow = fieldRow("Tailcat", symbol: "lock", field: addressField, placeholder: "Pairing code")
    private lazy var copyKey = NSButton(title: "Copy Mac key", target: self, action: #selector(copyPublicKey))
    private let usernameField = NSTextField()
    private let passwordField = NSSecureTextField()
    private lazy var entraBox = NSButton(checkboxWithTitle: "Sign in with Microsoft Entra", target: self, action: #selector(signInChanged))
    private let rememberBox = NSButton(checkboxWithTitle: "Keep me signed in", target: nil, action: nil)
    private lazy var forgetButton = NSButton(title: "Forget Sign-In", target: self, action: #selector(forgetClicked))
    private lazy var rememberRow = NSStackView(views: [rememberBox, forgetButton])
    var forgetSignIn: (String, String) -> OSStatus = EntraRequest.forget
    private lazy var passwordRow = fieldRow("Password", symbol: "key", field: passwordField, placeholder: "Enter password")
    private let domainField = NSTextField()
    private let launcherLabel = NSTextField(labelWithString: "")
    private let optionsButton = NSButton(title: "Options", target: nil, action: nil)
    private let sharingButton = NSButton(title: "Sharing", target: nil, action: nil)
    private let sharingSummary = NSTextField(labelWithString: "")
    private lazy var domainRow = fieldRow("Domain", symbol: "network", field: domainField, placeholder: "Optional")
    private lazy var savePasswordBox = NSButton(checkboxWithTitle: "Save password in Keychain", target: self, action: #selector(savePasswordClicked))
    private let clipboardMenu = NSPopUpButton()
    private lazy var options = group([optionRow("Clipboard", control: clipboardMenu)])
    private let savedPCs = SavedPCList.Model()
    private lazy var sidebar = NSHostingView(rootView: SavedPCList(model: savedPCs))
    private lazy var sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: 0)
    private let microphoneSwitch = NSSwitch()
    private let cameraSwitch = NSSwitch()
    private let screenSwitch = NSSwitch()
    private let printerSwitch = NSSwitch()
    private let folderLabel = NSTextField(labelWithString: "")
    private lazy var folderButton = NSButton(title: "Choose…", target: self, action: #selector(chooseFolder))
    private var sharedFolder: URL?
    private lazy var sharing: NSView = {
        var rows = [
            optionRow("Share microphone", control: microphoneSwitch),
            optionRow("Share camera", control: cameraSwitch),
        ]
        // The picker of macOS that chooses the window or screen.
        if #available(macOS 14, *) { rows.append(optionRow("Share Mac screen as a camera", control: screenSwitch)) }
        rows += [
            optionRow("Share default Mac printer", control: printerSwitch),
            optionRow(folderLabel, control: folderButton),
        ]
        return group(rows)
    }()
    private let sharingNote = NSTextField(wrappingLabelWithString: "")
    private let prompts: SharingPrompts
    private var pendingPermission: UUID?
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private lazy var safariPaste = NSButton(title: "Paste Safari URL", target: self, action: #selector(pasteSafariURL))
    private lazy var connectButton = NSButton(title: "Connect", target: self, action: #selector(connectClicked))
    private lazy var statusRow = column([NSStackView(views: [spinner, statusLabel]), safariPaste], spacing: 8)
    private let defaults: UserDefaults
    private let keychain: Keychain.Operations
    private let tailcat: Tailcat
    private let safariClipboard: () -> String?
    private var safariCallback: ((String?) throws -> Void)?
    private var forgetWarning: (account: String, message: String)?
    private var retryPasswordLookup: String?
    private var addressHost: String?
    private var choseEntra = false
    private var launchers: [ProgramLaunchers.Target] = []
    var pendingLauncher: ProgramLaunchers.Target? { launchers.first { $0.pc != nil } }

    init(
        defaults: UserDefaults = .standard, keychain: Keychain.Operations = .init(),
        tailcat: Tailcat = Tailcat(), prompts: SharingPrompts = .init(),
        safariClipboard: @escaping () -> String? = { NSPasteboard.general.string(forType: .string) }
    ) {
        SavedPC.migrate(defaults)
        self.defaults = defaults
        self.keychain = keychain
        self.tailcat = tailcat
        self.prompts = prompts
        self.safariClipboard = safariClipboard
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.formWidth + 2 * Self.margin, height: 10),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        #if KAFES_ENTRA_BROKER
        // MSAL requires a presenter whose view is attached to the sign-in window.
        if let content = window.contentView {
            let presenter = NSViewController()
            presenter.view = content
            window.contentViewController = presenter
        }
        #endif
        window.title = "Kafes"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent()
        loadSavedSettings()
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    private func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    private func buildContent() {
        guard let window, let content = window.contentView else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.initialFirstResponder = hostField

        let title = NSTextField(labelWithString: "Connect to Windows")
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        launcherLabel.isHidden = true
        for label in [launcherLabel, sharingSummary, sharingNote] {
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            let width = label === launcherLabel ? Self.formWidth - 60 : Self.formWidth
            label.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        launcherLabel.lineBreakMode = .byTruncatingTail
        sharingSummary.lineBreakMode = .byTruncatingTail
        let heading = column([title, launcherLabel], spacing: 3)
        heading.setHuggingPriority(.required, for: .vertical)
        let header = NSStackView(views: [NSImageView(image: StartMenu.icon(size: 46)), heading])
        header.spacing = 14

        route.segmentDistribution = .fillEqually
        route.setAccessibilityLabel("Connection")
        route.setToolTip("Connect over your network using the PC’s name or IP address.", forSegment: 0)
        route.setToolTip("Use Kafes Helper or your own Tailcat server to reach the PC away from home.", forSegment: 1)
        route.widthAnchor.constraint(equalToConstant: Self.formWidth).isActive = true
        copyKey.controlSize = .small
        copyKey.toolTip = "Copy this Mac’s public key for the Tailcat server’s allowlist."
        addressRow.addArrangedSubview(copyKey)
        addressField.toolTip = "Paste the pairing code from Kafes Helper on the PC, or the address of a Tailcat server. Kafes saves it in Keychain."
        entraBox.toolTip = EntraMode.current?.browserStatus
        rememberBox.toolTip = "Save a Microsoft renewal credential in Keychain for this PC and account."
        forgetButton.controlSize = .small
        forgetButton.toolTip = "Remove this Microsoft sign-in from Kafes without changing Company Portal or Tailcat."
        rememberRow.spacing = 16
        let credentials = group([
            fieldRow("PC", symbol: "desktopcomputer", field: hostField, placeholder: "Name or IP address"),
            addressRow,
            domainRow,
            fieldRow("User name", symbol: "person", field: usernameField, placeholder: "Name or email"),
            passwordRow,
        ])
        let account = column([route, credentials, entraBox, rememberRow, savePasswordBox, sharingSummary], spacing: 12)

        hostField.toolTip = tailcat.helper == nil ? "Enter a PC name or IP address, including :port for a custom port."
            : "Enter a PC name or IP address (optionally with :port), or paste a pairing code from Kafes Helper."
        domainField.toolTip = #"For CORP\alex, enter CORP here and alex in User name. Leave this blank for a local account."#
        passwordField.toolTip = "Use your Windows account password, not your Windows Hello PIN."
        savePasswordBox.toolTip = "Turn this off and connect to remove the saved password for this account."
        sharingButton.toolTip = "Choose which devices and folder Windows can use."
        microphoneSwitch.toolTip = "Let Windows apps record from this Mac’s microphone. Audio playback is a separate setting."
        cameraSwitch.toolTip = "Let Windows apps use the Mac’s default camera."
        screenSwitch.toolTip = "Choose Mac Screen as the camera in Windows. macOS then asks which window or screen to share."
        printerSwitch.toolTip = "Choose Mac Printer in Windows to print to this Mac’s default printer. Windows needs Microsoft Print to PDF."
        clipboardMenu.addItems(withTitles: ClipboardMode.allCases.map(\.title))
        clipboardMenu.toolTip = "Applies in both directions. Kafes remembers this choice for this PC and port."
        for button in [optionsButton, sharingButton] {
            button.isBordered = false
            button.setButtonType(.pushOnPushOff)
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(toggleSection)
        }
        folderLabel.lineBreakMode = .byTruncatingMiddle
        folderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        connectButton.controlSize = .large
        connectButton.keyEquivalent = "\r"
        let actions = NSStackView(views: [optionsButton, sharingButton, NSView(), connectButton])
        actions.spacing = 16

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isSelectable = true
        statusLabel.preferredMaxLayoutWidth = Self.formWidth - 24
        spinner.isHidden = true
        safariPaste.controlSize = .small
        safariPaste.toolTip = "Copy the full address from Safari after signing in, then click here to finish."
        safariPaste.isHidden = true
        statusRow.isHidden = true

        let stack = column([header, account, statusRow, actions, options, sharing, sharingNote], spacing: 20)
        stack.setCustomSpacing(8, after: sharing)
        stack.edgeInsets = NSEdgeInsets(top: 40, left: Self.margin, bottom: Self.margin, right: Self.margin)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        let material = NSVisualEffectView()
        material.material = .sidebar
        // The list scrolls, so only the form decides the window's height.
        sidebar.sizingOptions = []
        for view in [material, sidebar] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        content.addSubview(material)
        material.addSubview(sidebar)
        savedPCs.select = { [weak self] in self?.select($0) }
        savedPCs.connect = { [weak self] in self?.connect(to: $0) }
        savedPCs.remove = { [weak self] in self?.remove($0) }
        // Return in the filter may select a match, but must never connect to the old account.
        savedPCs.searchFocusChanged = { [weak self] searching in self?.connectButton.keyEquivalent = searching ? "" : "\r" }
        NSLayoutConstraint.activate([
            sidebarWidth,
            material.topAnchor.constraint(equalTo: content.topAnchor),
            material.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            material.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebar.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            sidebar.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            // Below the window's buttons.
            sidebar.topAnchor.constraint(equalTo: material.topAnchor, constant: 28),
            sidebar.bottomAnchor.constraint(equalTo: material.bottomAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: material.trailingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            actions.widthAnchor.constraint(equalTo: credentials.widthAnchor),
            connectButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 100),
        ])
    }

    private func fieldRow(_ title: String, symbol: String, field: NSTextField, placeholder: String) -> NSStackView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let label = NSTextField(labelWithString: title)
        label.textColor = .secondaryLabelColor
        label.widthAnchor.constraint(equalToConstant: 78).isActive = true
        field.setAccessibilityLabel(title)
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder, attributes: [.foregroundColor: NSColor.tertiaryLabelColor]
        )
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.lineBreakMode = field is NSSecureTextField ? .byClipping : .byTruncatingMiddle
        field.delegate = self
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [icon, label, field])
        row.heightAnchor.constraint(equalToConstant: 42).isActive = true
        return row
    }

    private func optionRow(_ title: String, control: NSControl) -> NSStackView {
        control.setAccessibilityLabel(title)
        return optionRow(NSTextField(labelWithString: title), control: control)
    }

    private func optionRow(_ label: NSTextField, control: NSControl) -> NSStackView {
        if control is NSSwitch { control.controlSize = .small }
        let row = NSStackView(views: [label, NSView(), control])
        row.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return row
    }

    private func group(_ rows: [NSView]) -> NSBox {
        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = 12
        box.fillColor = .labelColor.withAlphaComponent(0.045)
        box.borderColor = .separatorColor
        box.borderWidth = 0.5
        box.contentViewMargins = NSSize(width: 14, height: 1)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 0
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = NSBox()
                line.boxType = .separator
                line.bind(.hidden, to: row, withKeyPath: #keyPath(NSView.isHidden))
                stack.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        box.contentView = stack
        box.widthAnchor.constraint(equalToConstant: Self.formWidth).isActive = true
        return box
    }

    @objc private func toggleSection(_ sender: NSButton) {
        if sender === optionsButton { sharingButton.state = .off } else { optionsButton.state = .off }
        updateOptions()
    }

    private func updateOptions() {
        options.isHidden = optionsButton.state == .off
        sharing.isHidden = sharingButton.state == .off
        sharingNote.isHidden = sharing.isHidden
        for button in [optionsButton, sharingButton] {
            let chevron = button.state == .off ? "chevron.right" : "chevron.down"
            button.image = NSImage(systemSymbolName: chevron, accessibilityDescription: nil)
        }
        // Never hide which account a saved password or launcher belongs to.
        domainRow.isHidden = usingEntra || (options.isHidden && domainField.stringValue.isEmpty)
        updateSharingSummary()
        window?.recalculateKeyViewLoop()
        sizeToFit()
    }

    private func sizeToFit() {
        guard let window, let content = window.contentView else { return }
        let width = Self.formWidth + 2 * Self.margin + sidebarWidth.constant
        // The title bar stays where it is.
        let height = content.fittingSize.height
        var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: height))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(frame, display: true)
    }

    // MARK: Saved PCs

    private func updateSavedPCs() {
        savedPCs.pcs = SavedPC.all(in: defaults)
        let current = enteredPC
        savedPCs.selection = savedPCs.pcs.first { $0 == current }
        sidebar.isHidden = savedPCs.pcs.isEmpty
        sidebarWidth.constant = savedPCs.pcs.isEmpty ? 0 : SavedPCList.width
    }

    /// Fills the form for a saved PC, or empties it for a new one.
    private func select(_ pc: SavedPC?) {
        guard connectButton.isEnabled else { return }
        fillAccount(pc ?? SavedPC(host: "", username: "", domain: ""))
        if let launcher = pendingLauncher, launcher.host != host || launcher.username != username || launcher.domain != domain {
            launchers.removeAll { $0.pc != nil }
        }
        show(status: "")
        if pc == nil { window?.makeFirstResponder(hostField) }
    }

    /// Returns `false` while the form is busy, such as with a question about the microphone.
    @discardableResult
    func connect(to pc: SavedPC, launching target: ProgramLaunchers.Target? = nil) -> Bool {
        guard connectButton.isEnabled else { return false }
        select(pc)
        if let target {
            launchers.append(target)
            show(status: "")
        }
        guard usingEntra || !passwordField.stringValue.isEmpty else {
            show(status: "Enter the Windows password for \(pc.loginName), not a PIN.")
            window?.makeFirstResponder(passwordField)
            return true
        }
        connectClicked()
        return true
    }

    func remove(_ pc: SavedPC) {
        guard connectButton.isEnabled, confirmRemoval(pc) else { return }
        let account = pc.account
        let entraKey = "entraLogin." + account.lowercased()
        // Keep the PC while its sign-in is still there, to try again.
        // A later password sign-in clears `entraLogin`, but not the Microsoft sign-in.
        let entraAccount = Self.entraAccount(host: pc.host, username: pc.username)
        // It has no domain, so it can belong to another saved account.
        let isShared = SavedPC.all(in: defaults).contains {
            $0 != pc && Self.entraAccount(host: $0.host, username: $0.username) == entraAccount
                && defaults.bool(forKey: "entraLogin." + $0.accountKey)
        }
        let mayHaveSignIn = !isShared && (defaults.bool(forKey: entraKey)
            || ["entraForget.", "entraProfile."].contains { defaults.object(forKey: $0 + entraAccount) != nil })
        if mayHaveSignIn, let failure = forgetSavedSignIn(host: pc.host, username: pc.username) {
            return show(status: failure.localizedDescription)
        }
        defaults.removeObject(forKey: entraKey)
        defaults.removeObject(forKey: Self.savePasswordKey(account))
        let current = pc == enteredPC
        pc.remove(from: defaults)
        Keychain.reconcileSavedAccounts(
            defaults: defaults, forgetting: account, rename: keychain.rename, remove: keychain.remove
        )
        if pc == SavedPC(host: defaults.string(forKey: "host") ?? "", username: defaults.string(forKey: "username") ?? "",
                         domain: defaults.string(forKey: "domain") ?? "") {
            for key in ["host", "username", "domain"] { defaults.removeObject(forKey: key) }
        }
        if current { select(nil) }
        show(status: "")
    }

    /// Windows accepted this account, so offer it again.
    func remember(_ settings: ConnectionSettings) {
        guard !settings.insecure else { return }
        // A direct connection says nothing about the pairing.
        if settings.tunnel != nil { defaults.removeObject(forKey: Self.unpairedKey(settings.host)) }
        settings.pc.save(in: defaults)
        updateSavedPCs()
        sizeToFit()
    }

    private var host: String { hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var username: String { usernameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var domain: String { domainField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var address: String { addressField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var enteredPC: SavedPC { SavedPC(host: host, username: username, domain: domain) }
    private var routeKey: String { "tailcat." + host.lowercased() }
    private var setupKey: String { "entraSetup." + host.lowercased() }
    /// Set for a PC with a new saved address and no connection since. It may still have to allow this Mac.
    private static func unpairedKey(_ host: String) -> String { "tailcatUnpaired." + host.lowercased() }

    private var usingTailcat: Bool { route.selectedSegment == 1 }
    private var usingEntra: Bool { usingTailcat && entraBox.state == .on }
    private var savedEntra: Bool { defaults.bool(forKey: "entraLogin." + enteredPC.accountKey) }

    private static func entraAccount(host: String, username: String) -> String {
        Keychain.account(host: host, username: username, domain: "").lowercased()
    }
    private var entraAccount: String { Self.entraAccount(host: host, username: username) }
    private var rememberKey: String { "rememberEntra." + entraAccount }
    private var pendingForgetKey: String { "entraForget." + entraAccount }
    private var remembersEntra: Bool { defaults.object(forKey: rememberKey) as? Bool != false }
    private var hasSignInToForget: Bool {
        defaults.bool(forKey: pendingForgetKey) || (remembersEntra && defaults.object(forKey: "entraProfile." + entraAccount) != nil)
    }

    private func loadRememberChoice() {
        rememberBox.state = remembersEntra ? .on : .off
        forgetButton.isHidden = !hasSignInToForget
        if forgetWarning?.account != entraAccount { forgetWarning = nil }
    }

    private func forgetSavedSignIn(host: String, username: String) -> SessionError? {
        let error = EntraRequest.forgetError(forgetSignIn(host, username))
        let key = "entraForget." + Self.entraAccount(host: host, username: username)
        if error == nil { defaults.removeObject(forKey: key) } else { defaults.set(true, forKey: key) }
        return error
    }

    @objc private func forgetClicked() {
        forgetWarning = nil
        if let error = forgetSavedSignIn(host: host, username: username) {
            return show(status: error.localizedDescription)
        }
        defaults.set(false, forKey: rememberKey)
        loadRememberChoice()
        show(status: "Removed the saved Microsoft sign-in for this PC and account.")
    }

    func savedProfile(for settings: ConnectionSettings) -> String? {
        // Rust verifies the credential against the actual device, tenant and
        // resolved client before sending a renewal request.
        guard let setup = settings.entraSetup, let client = EntraEnrollment.renewalClient(setup) else { return nil }
        do {
            if let profiles = try EntraProfiles.load(for: settings, defaults: defaults) {
                return profiles.subjects[client.uuidString]
            }
            guard let saved = defaults.string(forKey: "entraSetup." + settings.host.lowercased()),
                  try EntraEnrollment.verified(saved, host: settings.host).registration == client else { return nil }
            return defaults.string(forKey: "entraProfile." + settings.accountKey)
        } catch {
            return nil
        }
    }

    // Verify before starting RDP. Commit the candidate only after Windows connects.
    func verifyProfile(
        _ id: String?, for settings: ConnectionSettings, broker: Bool = EntraMode.current?.usesBroker == true
    ) throws -> EntraProfiles.Check {
        guard let id, !id.isEmpty, let setup = settings.entraSetup else {
            throw SessionError(message: "Missing Microsoft Entra account identity.")
        }
        let identity = try EntraEnrollment.verified(setup, host: settings.host)
        let client = identity.registration
        func confirmChange(from previous: UUID?) throws {
            guard confirmRegistration(settings.host, settings.username, client, previous) else {
                throw SessionError(message: "Registration change cancelled. Kafes kept the previous sign-in and launchers.")
            }
        }
        if var saved = try EntraProfiles.load(for: settings, defaults: defaults) {
            guard saved.tenant == identity.tenant else { throw EntraProfiles.mismatch }
            if let previous = saved.subjects[client.uuidString] {
                guard previous == id else { throw EntraProfiles.mismatch }
            } else {
                try confirmChange(from: nil)
                saved.subjects[client.uuidString] = id
            }
            return .init(saved)
        }

        var profiles = EntraProfiles(enrollment: identity, profile: id)
        guard let stored = defaults.object(forKey: "entraProfile." + settings.accountKey) else { return .init(profiles) }
        guard let legacy = stored as? String, !legacy.isEmpty else { throw EntraProfiles.mismatch }
        if legacy == id { return .init(profiles) }
        guard let oldSetup = defaults.string(forKey: "entraSetup." + settings.host.lowercased()) else {
            throw EntraProfiles.mismatch
        }
        let old = try EntraEnrollment.verified(oldSetup, host: settings.host)
        guard old.tenant == identity.tenant, old.registration != client else { throw EntraProfiles.mismatch }
        // The legacy profile didn't record its callback; a broker can't guess it.
        if broker {
            throw SessionError(message: "Connect once with the current Kafes version using the original client ID and callback, then retry with Company Portal.")
        }
        // Use the verified current PC. Only the registration comes from the prior enrollment.
        let proofSetup = try EntraEnrollment.setup(
            host: settings.host, supplied: nil, saved: setup,
            clientID: old.registration.uuidString, serverKey: identity.serverKey
        )
        try confirmChange(from: old.registration)
        profiles.subjects[old.registration.uuidString] = legacy
        return .init(profiles, verification: (proofSetup, legacy))
    }

    // Remember the public setup and account identifier only after the PC proves its identity.
    func rememberEnrollment(for settings: ConnectionSettings) throws {
        guard !settings.insecure else { return }
        guard let tunnel = settings.tunnel, let setup = tunnel.entraSetup, let profiles = settings.entraProfiles else {
            defaults.removeObject(forKey: "entraLogin." + settings.accountKey)
            return
        }
        try tailcat.rememberPairing(tunnel, host: settings.host)
        if tunnel.pendingPairing != nil {
            settings.sharing.save(host: settings.host, tailcat: settings.tunnel != nil, defaults: defaults)
            loadDeviceSharing()
        }
        try profiles.save(for: settings, defaults: defaults)
        defaults.set(setup, forKey: "entraSetup." + settings.host.lowercased())
        defaults.set(true, forKey: "entraLogin." + settings.accountKey)
        saveAccount(for: settings)
        // Keep future account lookups in sync with the verified Entra account.
        domainField.stringValue = settings.domain
        choseEntra = false
        loadRememberChoice()
        updateRoute()
    }

    @objc private func signInChanged() {
        choseEntra = entraBox.state == .on
        retryPasswordLookup = nil
        passwordField.stringValue = ""
        updateRoute()
        if !usingEntra { loadSavedPassword() }
        show(status: "")
    }

    private func loadRoute() {
        loadRememberChoice()
        choseEntra = false
        entraBox.state = savedEntra ? .on : .off
        route.selectedSegment = defaults.bool(forKey: routeKey) || entraBox.state == .on ? 1 : 0
        addressField.stringValue = ""
        addressHost = nil
        updateRoute()
        loadSharing()
    }

    private func updateRoute() {
        // Keep a saved tunnel visible even if this build has no helper.
        route.isHidden = tailcat.helper == nil && !usingTailcat
        addressRow.isHidden = !usingTailcat
        entraBox.isHidden = !usingTailcat
        passwordRow.isHidden = usingEntra
        savePasswordBox.isHidden = usingEntra
        rememberRow.isHidden = !usingEntra
        connectButton.title = usingEntra ? "Sign In" : "Connect"
        usernameField.placeholderString = usingEntra ? "Work email" : "Name or email"
        optionsButton.toolTip = usingEntra ? "Choose what to share through the clipboard."
            : "Choose what to share through the clipboard or enter a Windows domain."
        if usingEntra {
            passwordField.stringValue = ""
            retryPasswordLookup = nil
        }
        let saved = usingEntra ? defaults.string(forKey: setupKey) != nil : defaults.object(forKey: routeKey) != nil
        addressField.placeholderString = saved ? "Saved in Keychain" : "Pairing code"
        updateOptions()
    }

    @objc private func routeChanged() {
        addressField.stringValue = ""
        loadDeviceSharing()
        let leavingEntra = passwordRow.isHidden && !usingEntra
        updateRoute()
        if leavingEntra { loadSavedPassword() }
        show(status: "")
    }

    @objc private func copyPublicKey() {
        do {
            let key = try tailcat.publicKey()
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(key, forType: .string) else {
                return show(status: "Couldn’t copy the Mac public key. Try Copy Mac key again.")
            }
            show(status: "Mac public key copied. Allow this key on your Tailcat server.")
        } catch {
            show(status: error.localizedDescription)
        }
    }

    private func updateSharingControls() {
        let hasHost = !host.isEmpty
        for control in [microphoneSwitch, cameraSwitch, screenSwitch, printerSwitch, folderButton] {
            control.isEnabled = hasHost && connectButton.isEnabled
        }
        let devices: String
        if #available(macOS 14, *) { devices = "Microphone, camera and screen" } else { devices = "Microphone and camera" }
        sharingNote.stringValue = hasHost
            ? "\(devices) choices are saved separately for Direct and Tailcat on this PC. Printer and folder sharing last for this connection only."
            : "Enter a PC name or address to choose what to share."
    }

    private func updateSharingSummary() {
        var names: [String] = []
        if microphoneSwitch.state == .on { names.append("microphone") }
        if cameraSwitch.state == .on { names.append("camera") }
        if screenSwitch.state == .on { names.append("Mac screen") }
        if printerSwitch.state == .on { names.append("printer") }
        if sharedFolder != nil { names.append("folder") }
        sharingSummary.stringValue = "Sharing " + ListFormatter.localizedString(byJoining: names)
        sharingSummary.toolTip = sharingSummary.stringValue
        sharingSummary.isHidden = !sharing.isHidden || names.isEmpty
        folderLabel.stringValue = sharedFolder?.path ?? "Folder (read and write)"
        folderLabel.toolTip = sharedFolder?.path
        folderButton.title = sharedFolder == nil ? "Choose…" : "Stop Sharing"
        folderButton.toolTip = sharedFolder == nil ? "Windows apps can read, edit and delete files in the folder you choose."
            : #"Open \\tsclient\Mac in Windows File Explorer to see this folder."#
        folderButton.setAccessibilityLabel(sharedFolder == nil ? "Choose shared folder" : "Stop sharing folder")
    }

    @objc private func chooseFolder() {
        if sharedFolder == nil {
            let host = hostField.stringValue
            let connection = route.selectedSegment
            let address = addressField.stringValue
            guard let folder = prompts.chooseFolder(), host == hostField.stringValue,
                  connection == route.selectedSegment, address == addressField.stringValue else { return }
            sharedFolder = folder
        } else {
            sharedFolder = nil
        }
        updateSharingSummary()
    }

    func windowWillClose(_ notification: Notification) {
        resetTemporarySharing()
    }

    // Don't carry a grant to a new destination after an edit or a launcher request.
    private func loadSharing() {
        let mode = ClipboardMode.saved(for: host, defaults: defaults)
        clipboardMenu.selectItem(at: Int(mode.rawValue))
        loadDeviceSharing()
    }

    private func loadDeviceSharing() {
        // A newly entered address may lead to a different PC with the same name.
        let saved = address.isEmpty ? DeviceSharing(host: host, tailcat: usingTailcat, defaults: defaults) : DeviceSharing()
        microphoneSwitch.state = saved.microphone ? .on : .off
        cameraSwitch.state = saved.camera ? .on : .off
        screenSwitch.state = saved.screen ? .on : .off
        resetTemporarySharing()
    }

    private func resetTemporarySharing() {
        if pendingPermission != nil { show(status: "") }
        printerSwitch.state = .off
        sharedFolder = nil
        updateSharingControls()
        updateOptions()
    }

    private func loadSavedSettings() {
        Keychain.reconcileSavedAccounts(defaults: defaults, rename: keychain.rename, remove: keychain.remove)
        hostField.stringValue = defaults.string(forKey: "host") ?? ""
        usernameField.stringValue = defaults.string(forKey: "username") ?? ""
        domainField.stringValue = defaults.string(forKey: "domain") ?? ""
        loadRoute()
        loadSavePasswordChoice()
        loadSavedPassword()
        updateSavedPCs()
        sizeToFit()
    }

    /// The account the box was last set for.
    private var savePasswordAccount: String?
    private static func savePasswordKey(_ account: String) -> String { "savePassword." + account.lowercased() }

    /// Each account keeps its own choice. Another one starts with the last choice made.
    private func loadSavePasswordChoice() {
        let account = enteredPC.account
        // The user may have changed it since.
        guard account != savePasswordAccount else { return }
        savePasswordAccount = account
        let last = defaults.object(forKey: "savePassword") as? Bool ?? true
        // A password can be from before Kafes kept the choice for each account.
        let saving = defaults.object(forKey: Self.savePasswordKey(account)) as? Bool
            ?? (last || !Keychain.isPendingAccount(account, defaults: defaults) && keychain.read(account) != nil)
        savePasswordBox.state = saving ? .on : .off
    }

    @objc private func savePasswordClicked() {
        defaults.set(savePasswordBox.state == .on, forKey: "savePassword")
    }

    private func loadSavedPassword() {
        guard !usingEntra, savePasswordBox.state == .on, !hostField.stringValue.isEmpty,
              !usernameField.stringValue.isEmpty, passwordField.stringValue.isEmpty else {
            return
        }
        let account = Keychain.account(
            host: hostField.stringValue, username: usernameField.stringValue, domain: domainField.stringValue
        )
        guard !Keychain.isPendingAccount(account, defaults: defaults), let password = keychain.read(account) else {
            retryPasswordLookup = account
            return
        }
        retryPasswordLookup = nil
        passwordField.stringValue = password
    }

    /// A separate open event can arrive while the user is typing or while
    /// Windows is signing in. Only the first request may populate the form.
    func prepareLaunchers(_ targets: [ProgramLaunchers.Target], connecting: Bool = false) {
        guard !targets.isEmpty else { return }
        if pendingLauncher == nil, !connecting, let pc = targets.lazy.compactMap(\.pc).first { fillAccount(pc) }
        launchers.append(contentsOf: targets)
        guard !connecting else { return }
        show(status: "")
        showWindow(nil)
    }

    private func fillAccount(_ target: SavedPC) {
        if hostField.stringValue != target.host || usernameField.stringValue != target.username
            || domainField.stringValue != target.domain {
            retryPasswordLookup = nil
            passwordField.stringValue = ""
        }
        hostField.stringValue = target.host
        usernameField.stringValue = target.username
        domainField.stringValue = target.domain
        loadSavePasswordChoice()
        loadRoute()
        loadSavedPassword()
    }

    /// A sign-out ends the Windows session. Replay its requests ahead of any
    /// launchers still waiting for a connection, without changing the form.
    func restoreLaunchers(_ targets: [ProgramLaunchers.Target]) {
        launchers.insert(contentsOf: targets, at: 0)
    }

    /// Keep the selection across failed connections and consume it only once.
    func takeLaunchers(for session: ConnectionSettings) -> [ProgramLaunchers.Target] {
        defer { launchers = [] }
        return launchers.filter { $0.matches(session.persistentPC) }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === passwordField { retryPasswordLookup = nil; return }
        if field === addressField || field === hostField, let code = Tailcat.PairingCode(field.stringValue) {
            return fill(code)
        }
        if field === addressField {
            addressHost = host.isEmpty ? nil : host
            return loadDeviceSharing()
        }
        if field === hostField {
            if let addressHost, addressHost.lowercased() != host.lowercased() {
                addressField.stringValue = ""
                self.addressHost = nil
            }
            // Never silently switch from a tunnel to a direct connection while typing.
            if defaults.bool(forKey: routeKey) { route.selectedSegment = 1 }
            loadSharing()
        }
        retryPasswordLookup = nil
        passwordField.stringValue = ""
        if field !== domainField { loadRememberChoice() }
        let saved = savedEntra
        let active = saved || choseEntra
        if field === hostField || active != usingEntra {
            if saved, !usingTailcat {
                route.selectedSegment = 1
                loadDeviceSharing()
            }
            entraBox.state = active ? .on : .off
            updateRoute()
        }
        if connectButton.isEnabled, pendingLauncher != nil {
            launchers.removeAll { $0.pc != nil }
            show(status: "")
        }
        updateSavedPCs()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        let field = notification.object as? NSTextField
        if field === hostField || field === usernameField || field === domainField {
            if field === hostField, !addressField.stringValue.isEmpty {
                addressHost = host
            }
            loadSavePasswordChoice()
            loadSavedPassword()
        }
    }

    private func fill(_ code: Tailcat.PairingCode) {
        // The PC names its Windows account, not the work account for Microsoft Entra.
        let entra = usingEntra
        let keepsUser = code.user.isEmpty || entra && !username.isEmpty
        fillAccount(SavedPC(host: code.pc, username: keepsUser ? username : code.user, domain: entra ? "" : code.domain))
        launchers.removeAll { !$0.matches(enteredPC) }
        route.selectedSegment = 1
        if entra {
            entraBox.state = .on
            choseEntra = true
        }
        updateRoute()
        addressField.stringValue = code.address
        addressHost = host
        loadDeviceSharing()
        updateSavedPCs()
        show(status: "\(usingEntra ? "Check your work email and sign in" : "Enter your Windows password and connect"). The PC then asks to allow this Mac.")
        window?.makeFirstResponder(usingEntra || username.isEmpty ? usernameField : passwordField)
    }

    func fill(host: String, username: String, password: String) {
        retryPasswordLookup = nil
        hostField.stringValue = host
        usernameField.stringValue = username
        loadSavePasswordChoice()
        loadRoute()
        passwordField.stringValue = usingEntra ? "" : password
    }

    /// Request only devices explicitly selected for this PC, before starting RDP.
    /// A new launcher or a closed window cancels the pending sign-in.
    private func allowCapture(_ type: AVMediaType, control: NSSwitch, name: String) -> Bool {
        guard control.state == .on else { return true }
        switch prompts.status(type) {
        case .authorized:
            return true
        case .notDetermined:
            show(status: "Waiting for \(name.lowercased()) access…", busy: true)
            let id = UUID()
            pendingPermission = id
            prompts.request(type) { [weak self] granted in
                guard let self, self.pendingPermission == id else { return }
                self.show(status: "")
                if granted, self.prompts.status(type) == .authorized {
                    self.connectClicked()
                } else {
                    self.captureDenied(control, name: name)
                }
            }
        default:
            captureDenied(control, name: name)
        }
        return false
    }

    private func captureDenied(_ control: NSSwitch, name: String) {
        control.state = .off
        updateSharingSummary()
        show(status: "\(name) sharing turned off. Allow Kafes in System Settings → Privacy & Security → \(name), then turn sharing back on, or connect without it.")
    }

    @objc func connectClicked() {
        guard connectButton.isEnabled else { return }
        var settings = ConnectionSettings(
            host: host,
            username: username,
            password: usingEntra ? "" : passwordField.stringValue,
            domain: usingEntra ? "" : domain,
            commandAsControl: Preference.commandAsControl.isOn(in: defaults),
            insecure: false,
            clipboard: ClipboardMode(rawValue: UInt32(clamping: clipboardMenu.indexOfSelectedItem)) ?? .text,
            audio: Preference.audio.isOn(in: defaults),
            removeEcho: Preference.removeEcho.isOn(in: defaults),
            video: Preference.video.isOn(in: defaults),
            gpuVideo: Preference.gpuVideo.isOn(in: defaults),
            notifications: Preference.windowsNotifications.isOn(in: defaults),
            sharing: DeviceSharing(
                microphone: microphoneSwitch.state == .on,
                camera: cameraSwitch.state == .on,
                screen: screenSwitch.state == .on,
                folder: sharedFolder,
                printer: printerSwitch.state == .on
            )
        )
        guard !settings.host.isEmpty else {
            show(status: "Enter the name or IP address of your Windows PC.")
            window?.makeFirstResponder(hostField)
            return
        }
        if settings.host.contains("#") || (settings.host.hasPrefix("tc") && !settings.host.contains(".") && settings.host.count >= 54) {
            show(status: "This looks like an incomplete pairing code. Paste the full code from Kafes Helper or enter the PC name.")
            hostField.selectText(nil)
            return
        }
        guard !settings.username.isEmpty else {
            show(status: usingEntra ? "Enter your work email in User name." : "Enter your Windows user name or email.")
            window?.makeFirstResponder(usernameField)
            return
        }
        guard allowCapture(.audio, control: microphoneSwitch, name: "Microphone"),
              allowCapture(.video, control: cameraSwitch, name: "Camera") else { return }
        do { settings.tunnel = try prepareTunnel() }
        catch { return show(status: error.localizedDescription) }
        if settings.entraSetup != nil {
            settings.rememberEntra = rememberBox.state == .on
            let shouldForget = !settings.rememberEntra && hasSignInToForget
            defaults.set(settings.rememberEntra, forKey: rememberKey)
            if shouldForget {
                forgetWarning = forgetSavedSignIn(host: settings.host, username: settings.username).map {
                    (entraAccount, $0.localizedDescription)
                }
            }
            loadRememberChoice()
        } else {
            preparePassword(for: &settings)
            saveAccount(for: settings)
        }
        settings.clipboard.save(for: settings.host, defaults: defaults)
        if settings.tunnel?.pendingPairing == nil {
            settings.sharing.save(host: settings.host, tailcat: settings.tunnel != nil, defaults: defaults)
        }
        onConnect?(settings)
    }

    private func prepareTunnel() throws -> Tailcat.Tunnel? {
        guard usingTailcat else {
            if defaults.bool(forKey: routeKey) { defaults.set(false, forKey: routeKey) }
            return nil
        }
        let tunnel = try tailcat.tunnel(host: host, address: address, isUnpaired: defaults.bool(forKey: Self.unpairedKey(host)),
                                        useEntra: usingEntra, savedSetup: defaults.string(forKey: setupKey),
                                        confirmReplacement: confirmReplacement)
        // An Entra pairing is only saved once it works, so a retry without it is for the old one.
        if tunnel.macNumber != nil, tunnel.pendingPairing == nil { defaults.set(true, forKey: Self.unpairedKey(host)) }
        defaults.set(true, forKey: routeKey)
        addressField.stringValue = ""
        // A blank retry after failed Entra enrollment goes back to the saved peer.
        if tunnel.pendingPairing != nil { loadDeviceSharing() }
        updateRoute()
        return tunnel
    }

    // These three fields select one Keychain account on launch. An Entra
    // attempt has an empty domain, so save it only after Windows connects.
    private func saveAccount(for settings: ConnectionSettings) {
        defaults.set(settings.host, forKey: "host")
        defaults.set(settings.username, forKey: "username")
        defaults.set(settings.domain, forKey: "domain")
    }

    private func preparePassword(for settings: inout ConnectionSettings) {
        let account = settings.pc.account
        let saving = savePasswordBox.state == .on
        Keychain.reconcileSavedAccounts(
            defaults: defaults, forgetting: saving ? nil : account, rename: keychain.rename, remove: keychain.remove
        )
        defaults.set(saving, forKey: Self.savePasswordKey(account))
        guard saving else { retryPasswordLookup = nil; return }
        guard !Keychain.isPendingAccount(account, defaults: defaults) else { return }
        if !settings.password.isEmpty {
            _ = keychain.save(settings.password, account)
        } else if retryPasswordLookup == account, let password = keychain.read(account) {
            // Only retry a failed lookup while the password field is untouched.
            retryPasswordLookup = nil
            settings.password = password
            passwordField.stringValue = password
        }
    }

    func showSafariPaste(_ action: @escaping (String?) throws -> Void) {
        safariCallback = action
        safariPaste.isHidden = false
        sizeToFit()
    }

    @objc private func pasteSafariURL() {
        guard let safariCallback else { return }
        do {
            try safariCallback(safariClipboard())
            self.safariCallback = nil
            safariPaste.isHidden = true
            show(status: "Completing Microsoft sign-in…", busy: true)
        } catch {
            show(status: error.localizedDescription, busy: true)
        }
    }

    func show(status: String, busy: Bool = false) {
        pendingPermission = nil
        if !busy {
            safariCallback = nil
            safariPaste.isHidden = true
        }
        launcherLabel.isHidden = launchers.isEmpty
        if !launchers.isEmpty {
            let names = launchers.flatMap { launcher in
                launcher.files.isEmpty ? [StartMenuShortcuts.Entry(program: launcher.program).name]
                    : launcher.files.map(\.lastPathComponent)
            }
            let prefix = names.count == 1 ? "Open " : "Open \(names.count) items · "
            launcherLabel.stringValue = prefix + names.joined(separator: ", ")
            launcherLabel.toolTip = launchers.map { launcher in
                launcher.files.isEmpty ? launcher.program : launcher.files.map(\.path).joined(separator: "\n")
            }.joined(separator: "\n")
        }
        var message = status
        if let warning = forgetWarning, warning.account == entraAccount, !status.contains(warning.message) {
            message = status.isEmpty ? warning.message : "\(status)\n\(warning.message)"
        }
        let announce = !message.isEmpty && message != statusLabel.stringValue && window?.isKeyWindow == true
        statusLabel.stringValue = message
        statusRow.isHidden = message.isEmpty && !busy
        let controls: [NSControl] = [
            hostField, usernameField, domainField, passwordField, savePasswordBox, clipboardMenu,
            route, addressField, copyKey, entraBox, rememberBox, forgetButton,
            optionsButton, connectButton, sharingButton,
        ]
        for control in controls { control.isEnabled = !busy }
        savedPCs.busy = busy
        updateSavedPCs()
        updateSharingControls()
        spinner.isHidden = !busy
        if busy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        sizeToFit()
        if announce, let window {
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
        }
    }
}
