import AppKit
import AVFoundation
import Security

/// Sign in to a Windows PC, optionally on behalf of Dock or Spotlight launchers.
final class ConnectWindowController: NSWindowController, NSTextFieldDelegate, NSWindowDelegate {
    var onConnect: ((ConnectionSettings) -> Void)?
    var confirmRegistration: (String, String, UUID, UUID?) -> Bool = { host, username, client, previous in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Use a new Microsoft app registration for “\(host)”?"
        alert.informativeText = """
        Microsoft identifies accounts differently for each registration. Kafes can’t verify that \(username) is the same person as before.

        Continue only if you verified the account and client ID with your administrator. This gives the account access to the saved launchers for this PC.

        Client ID: \(client.uuidString)
        """
        if let previous {
            alert.informativeText += "\n\nYou’ll also need to verify the saved account with client ID \(previous.uuidString)."
        }
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Use New Registration")
        return alert.runModal() == .alertSecondButtonReturn
    }
    var confirmReplacement: (EntraEnrollment) -> Bool = { identity in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Replace the pairing for “\(identity.pc)”?"
        alert.informativeText = """
        The Tailcat server key, device, tenant or signing certificate changed. Verify the change with your administrator before continuing. Kafes saves it after a successful connection.

        Tenant: \(identity.tenant.uuidString)
        Device: \(identity.device.uuidString)
        """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Use New Pairing")
        return alert.runModal() == .alertSecondButtonReturn
    }

    struct SharingPrompts {
        var status: (AVMediaType) -> AVAuthorizationStatus = AVCaptureDevice.authorizationStatus
        var request: (AVMediaType, @escaping (Bool) -> Void) -> Void = { type, reply in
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

    private static let formWidth: CGFloat = 364
    private static let margin: CGFloat = 24

    private let hostField = NSTextField()
    private let route = NSSegmentedControl(labels: ["Direct", "Tailcat"], trackingMode: .selectOne, target: nil, action: nil)
    private let addressField = NSSecureTextField()
    private let addressLine = NSBox()
    private lazy var addressRow = fieldRow("Tailcat", symbol: "lock", field: addressField, placeholder: "tc… address")
    private let copyKey = NSButton(title: "Copy Mac key", target: nil, action: nil)
    private let usernameField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let entraBox = NSButton(checkboxWithTitle: "Sign in with Microsoft Entra", target: nil, action: nil)
    private let rememberBox = NSButton(checkboxWithTitle: "Keep me signed in", target: nil, action: nil)
    private let forgetButton = NSButton(title: "Forget Sign-In", target: nil, action: nil)
    private lazy var rememberRow = NSStackView(views: [rememberBox, forgetButton])
    var forgetSignIn: (String, String) -> OSStatus = EntraRequest.forget
    private let credentialLine = NSBox()
    private lazy var passwordRow = fieldRow("Password", symbol: "key", field: passwordField, placeholder: "Enter password")
    private let domainField = NSTextField()
    private let launcherLabel = NSTextField(labelWithString: "")
    private let optionsButton = NSButton(title: "Options", target: nil, action: nil)
    private let sharingButton = NSButton(title: "Sharing", target: nil, action: nil)
    private let sharingSummary = NSTextField(labelWithString: "")
    private lazy var domainRow = fieldRow("Domain", symbol: "network", field: domainField, placeholder: "Optional")
    private let domainLine = NSBox()
    private let savePasswordBox = NSButton(checkboxWithTitle: "Save password in Keychain", target: nil, action: nil)
    private let clipboardMenu = NSPopUpButton()
    private let audioSwitch = NSSwitch()
    private let videoSwitch = NSSwitch()
    private let commandSwitch = NSSwitch()
    private lazy var options = group([
        optionRow("Clipboard", control: clipboardMenu),
        optionRow("Send ⌘ as Ctrl", control: commandSwitch),
        optionRow("Play Windows audio on this Mac", control: audioSwitch),
        optionRow("Hardware H.264 decoding", control: videoSwitch),
    ])
    private let microphoneSwitch = NSSwitch()
    private let cameraSwitch = NSSwitch()
    private let printerSwitch = NSSwitch()
    private let folderLabel = NSTextField(labelWithString: "")
    private let folderButton = NSButton(title: "Choose…", target: nil, action: nil)
    private var sharedFolder: URL?
    private lazy var sharing = group([
        optionRow("Share microphone", control: microphoneSwitch),
        optionRow("Share camera", control: cameraSwitch),
        optionRow("Share default Mac printer", control: printerSwitch),
        optionRow(folderLabel, control: folderButton),
    ])
    private let sharingNote = NSTextField(wrappingLabelWithString: "")
    private let prompts: SharingPrompts
    private var pendingPermission: UUID?
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let safariPaste = NSButton(title: "Paste Safari URL", target: nil, action: nil)
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private let statusRow = NSStackView()
    private let statusMessage = NSStackView()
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
    var pendingLauncher: ProgramLaunchers.Target? { launchers.first }

    init(
        defaults: UserDefaults = .standard, keychain: Keychain.Operations = .init(),
        tailcat: Tailcat = Tailcat(), prompts: SharingPrompts = .init(),
        safariClipboard: @escaping () -> String? = { NSPasteboard.general.string(forType: .string) }
    ) {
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

    private func buildContent() {
        guard let window, let content = window.contentView else { return }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.initialFirstResponder = hostField

        let title = NSTextField(labelWithString: "Connect to Windows")
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        launcherLabel.isHidden = true
        launcherLabel.font = .systemFont(ofSize: 12)
        launcherLabel.textColor = .secondaryLabelColor
        launcherLabel.lineBreakMode = .byTruncatingTail
        launcherLabel.widthAnchor.constraint(equalToConstant: Self.formWidth - 60).isActive = true
        let heading = NSStackView(views: [title, launcherLabel])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 3
        heading.setHuggingPriority(.required, for: .vertical)
        let header = NSStackView(views: [NSImageView(image: StartMenu.icon(size: 46)), heading])
        header.spacing = 14

        route.segmentDistribution = .fillEqually
        route.setAccessibilityLabel("Connection")
        route.target = self
        route.action = #selector(routeChanged)
        route.widthAnchor.constraint(equalToConstant: Self.formWidth).isActive = true
        copyKey.controlSize = .small
        copyKey.toolTip = "Copy this Mac’s public key for the Tailcat server’s allowlist."
        copyKey.target = self
        copyKey.action = #selector(copyPublicKey)
        addressRow.addArrangedSubview(copyKey)
        entraBox.target = self
        entraBox.action = #selector(signInChanged)
        entraBox.toolTip = EntraSignIn.browserStatus
        rememberBox.toolTip = "Save a Microsoft renewal credential in Keychain for this PC and account."
        forgetButton.controlSize = .small
        forgetButton.toolTip = "Remove this Microsoft sign-in from Kafes without changing Company Portal or Tailcat."
        forgetButton.target = self
        forgetButton.action = #selector(forgetClicked)
        rememberRow.spacing = 16
        let credentials = group([
            fieldRow("PC", symbol: "desktopcomputer", field: hostField, placeholder: "Name or IP address"),
            addressRow,
            domainRow,
            fieldRow("User name", symbol: "person", field: usernameField, placeholder: "Name or email"),
            passwordRow,
        ])
        sharingSummary.font = .systemFont(ofSize: 12)
        sharingSummary.textColor = .secondaryLabelColor
        sharingSummary.lineBreakMode = .byTruncatingTail
        sharingSummary.widthAnchor.constraint(equalToConstant: Self.formWidth).isActive = true
        let account = NSStackView(views: [route, credentials, entraBox, rememberRow, savePasswordBox, sharingSummary])
        account.orientation = .vertical
        account.alignment = .leading
        account.spacing = 12

        clipboardMenu.addItems(withTitles: ClipboardMode.allCases.map(\.title))
        clipboardMenu.toolTip = "Choose what can be copied between this Mac and Windows in either direction."
        commandSwitch.toolTip = "⌘C, ⌘V, ⌘S and other shortcuts work in Windows apps as they do on a Mac."
        for button in [optionsButton, sharingButton] {
            button.isBordered = false
            button.setButtonType(.pushOnPushOff)
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(toggleSection)
        }
        folderLabel.lineBreakMode = .byTruncatingMiddle
        folderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folderButton.target = self
        folderButton.action = #selector(chooseFolder)
        sharingNote.font = .systemFont(ofSize: 12)
        sharingNote.textColor = .secondaryLabelColor
        sharingNote.widthAnchor.constraint(equalToConstant: Self.formWidth).isActive = true
        connectButton.controlSize = .large
        connectButton.keyEquivalent = "\r"
        connectButton.target = self
        connectButton.action = #selector(connectClicked)
        let actions = NSStackView(views: [optionsButton, sharingButton, NSView(), connectButton])
        actions.spacing = 16

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.preferredMaxLayoutWidth = Self.formWidth - 24
        spinner.isHidden = true
        statusMessage.addArrangedSubview(spinner)
        statusMessage.addArrangedSubview(statusLabel)
        safariPaste.controlSize = .small
        safariPaste.target = self
        safariPaste.action = #selector(pasteSafariURL)
        safariPaste.isHidden = true
        statusRow.orientation = .vertical
        statusRow.alignment = .leading
        statusRow.spacing = 8
        statusRow.addArrangedSubview(statusMessage)
        statusRow.addArrangedSubview(safariPaste)
        statusRow.isHidden = true

        let stack = NSStackView(views: [header, account, statusRow, actions, options, sharing, sharingNote])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 20
        stack.setCustomSpacing(8, after: sharing)
        stack.edgeInsets = NSEdgeInsets(top: 40, left: Self.margin, bottom: Self.margin, right: Self.margin)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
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
                let line: NSBox
                if row === domainRow { line = domainLine }
                else if row === addressRow { line = addressLine }
                else if row === passwordRow { line = credentialLine }
                else { line = NSBox() }
                line.boxType = .separator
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
        domainLine.isHidden = domainRow.isHidden
        updateSharingSummary()
        window?.recalculateKeyViewLoop()
        sizeToFit()
    }

    private func sizeToFit() {
        guard let window, let content = window.contentView else { return }
        window.setContentSize(NSSize(width: content.bounds.width, height: content.fittingSize.height))
    }

    private var routeKey: String {
        "tailcat." + hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var usingEntra: Bool { route.selectedSegment == 1 && entraBox.state == .on }
    private var savedEntra: Bool {
        let account = Keychain.account(
            host: hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            username: usernameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: domainField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        return defaults.bool(forKey: "entraLogin." + account.lowercased())
    }

    private var setupKey: String {
        "entraSetup." + hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var entraAccount: String {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = usernameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return Keychain.account(host: host, username: username, domain: "").lowercased()
    }

    private var rememberKey: String { "rememberEntra." + entraAccount }
    private var pendingForgetKey: String { "entraForget." + entraAccount }

    private func loadRememberChoice() {
        rememberBox.state = defaults.object(forKey: rememberKey) as? Bool == false ? .off : .on
        forgetButton.isHidden = !defaults.bool(forKey: pendingForgetKey)
            && (rememberBox.state == .off || defaults.object(forKey: "entraProfile." + entraAccount) == nil)
        if forgetWarning?.account != entraAccount { forgetWarning = nil }
    }

    @objc private func forgetClicked() {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = usernameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        forgetWarning = nil
        if let error = EntraRequest.forgetError(forgetSignIn(host, username)) {
            defaults.set(true, forKey: pendingForgetKey)
            return show(status: error.localizedDescription)
        }
        defaults.removeObject(forKey: pendingForgetKey)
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
        _ id: String?, for settings: ConnectionSettings, redirect: String = EntraRequest.configuredRedirect
    ) throws -> EntraProfiles.Check {
        guard let id, !id.isEmpty, let setup = settings.entraSetup else {
            throw SessionError(message: "Missing Microsoft Entra account identity.")
        }
        let identity = try EntraEnrollment.verified(setup, host: settings.host)
        let client = identity.registration
        var profiles: EntraProfiles
        var verification: (setup: String, subject: String)?
        var previousClient: UUID?
        if let saved = try EntraProfiles.load(for: settings, defaults: defaults) {
            guard saved.tenant == identity.tenant else { throw EntraProfiles.mismatch }
            if let previous = saved.subjects[client.uuidString] {
                guard previous == id else { throw EntraProfiles.mismatch }
                return EntraProfiles.Check(saved)
            }
            profiles = saved
        } else {
            let legacyKey = "entraProfile." + settings.accountKey
            guard let stored = defaults.object(forKey: legacyKey) else {
                return EntraProfiles.Check(EntraProfiles(enrollment: identity, profile: id))
            }
            guard let legacy = stored as? String, !legacy.isEmpty else { throw EntraProfiles.mismatch }
            if legacy == id { return EntraProfiles.Check(EntraProfiles(enrollment: identity, profile: id)) }
            guard let oldSetup = defaults.string(forKey: "entraSetup." + settings.host.lowercased()) else {
                throw EntraProfiles.mismatch
            }
            let old = try EntraEnrollment.verified(oldSetup, host: settings.host)
            guard old.tenant == identity.tenant, old.registration != client else { throw EntraProfiles.mismatch }
            // A legacy profile doesn't record its callback. A broker build cannot
            // authenticate the old client or safely guess its browser callback.
            if EntraSignIn.usesBroker(redirect) {
                throw SessionError(message: "Connect once with the current Kafes version using the original client ID and callback, then retry with Company Portal.")
            }
            // Use the verified current PC. Only the registration comes from the prior enrollment.
            let proofSetup = try EntraEnrollment.setup(
                host: settings.host, supplied: nil, saved: setup,
                clientID: old.registration.uuidString, serverKey: identity.serverKey
            )
            verification = (proofSetup, legacy)
            previousClient = old.registration
            profiles = EntraProfiles(enrollment: old, profile: legacy)
        }
        guard confirmRegistration(settings.host, settings.username, client, previousClient) else {
            throw SessionError(message: "Registration change cancelled. Kafes kept the previous sign-in and launchers.")
        }
        profiles.subjects[client.uuidString] = id
        return EntraProfiles.Check(profiles, verification: verification)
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
            saveCaptureChoices(for: settings)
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
    }

    private func updateRoute() {
        let direct = route.selectedSegment == 0
        // Keep a saved tunnel visible even if this build has no helper.
        route.isHidden = tailcat.helper == nil && direct
        addressLine.isHidden = direct
        addressRow.isHidden = direct
        entraBox.isHidden = direct
        passwordRow.isHidden = usingEntra
        credentialLine.isHidden = usingEntra
        savePasswordBox.isHidden = usingEntra
        rememberRow.isHidden = !usingEntra
        connectButton.title = usingEntra ? "Sign In" : "Connect"
        if usingEntra {
            passwordField.stringValue = ""
            retryPasswordLookup = nil
        }
        addressField.toolTip = "Paste the secret Tailcat address from the Windows PC. Kafes saves it in Keychain."
        let saved = usingEntra ? defaults.string(forKey: setupKey) != nil : defaults.object(forKey: routeKey) != nil
        addressField.placeholderString = saved ? "Saved in Keychain" : "tc… address"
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
            NSPasteboard.general.setString(key, forType: .string)
            show(status: "Mac public key copied. Allow this key on your Tailcat server.")
        } catch {
            show(status: error.localizedDescription)
        }
    }

    private func updateSharingControls() {
        let hasHost = !hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        for control in [microphoneSwitch, cameraSwitch, printerSwitch, folderButton] {
            control.isEnabled = hasHost && connectButton.isEnabled
        }
        sharingNote.stringValue = hasHost
            ? "Microphone and camera choices are saved for this PC. Printer and folder sharing last for this connection only."
            : "Enter a PC name or address to choose what to share."
    }

    private func updateSharingSummary() {
        var names: [String] = []
        if microphoneSwitch.state == .on { names.append("microphone") }
        if cameraSwitch.state == .on { names.append("camera") }
        if printerSwitch.state == .on { names.append("printer") }
        if sharedFolder != nil { names.append("folder") }
        sharingSummary.stringValue = "Sharing " + ListFormatter.localizedString(byJoining: names)
        sharingSummary.isHidden = !sharing.isHidden || names.isEmpty
        folderLabel.stringValue = sharedFolder?.path ?? "Folder (read and write)"
        folderLabel.toolTip = sharedFolder?.path
        folderButton.title = sharedFolder == nil ? "Choose…" : "Stop Sharing"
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
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = ClipboardMode.saved(for: host, defaults: defaults)
        clipboardMenu.selectItem(at: Int(mode.rawValue))
        loadDeviceSharing()
    }

    private func captureKeys(for host: String, tailcat: Bool) -> (microphone: String, camera: String) {
        // Keep the existing Direct preferences separate from the saved Tailcat peer.
        let prefix = tailcat ? "tailcatCapture." : ""
        let pc = host.lowercased()
        return (prefix + "microphone." + pc, prefix + "camera." + pc)
    }

    private func saveCaptureChoices(for settings: ConnectionSettings) {
        let keys = captureKeys(for: settings.host, tailcat: settings.tunnel != nil)
        defaults.set(settings.sharing.microphone, forKey: keys.microphone)
        defaults.set(settings.sharing.camera, forKey: keys.camera)
    }

    private func loadDeviceSharing() {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let keys = captureKeys(for: host, tailcat: route.selectedSegment == 1)
        // A newly entered address may lead to a different PC with the same name.
        let saved = addressField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        microphoneSwitch.state = saved && defaults.bool(forKey: keys.microphone) ? .on : .off
        cameraSwitch.state = saved && defaults.bool(forKey: keys.camera) ? .on : .off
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
        loadSharing()
        audioSwitch.state = defaults.object(forKey: "audio") as? Bool ?? true ? .on : .off
        videoSwitch.state = defaults.object(forKey: "video") as? Bool ?? true ? .on : .off
        commandSwitch.state = defaults.object(forKey: "commandAsControl") as? Bool ?? true ? .on : .off
        savePasswordBox.state = defaults.object(forKey: "savePassword") as? Bool ?? true ? .on : .off
        loadSavedPassword()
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
        guard let target = targets.first else { return }
        if launchers.isEmpty, !connecting { fillLauncher(target) }
        launchers.append(contentsOf: targets)
        guard !connecting else { return }
        show(status: "")
        showWindow(nil)
    }

    private func fillLauncher(_ target: ProgramLaunchers.Target) {
        if hostField.stringValue != target.host || usernameField.stringValue != target.username
            || domainField.stringValue != target.domain {
            retryPasswordLookup = nil
            passwordField.stringValue = ""
        }
        hostField.stringValue = target.host
        usernameField.stringValue = target.username
        domainField.stringValue = target.domain
        loadRoute()
        loadSharing()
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
        return launchers.filter { $0.matches(session) }
    }

    func controlTextDidChange(_ notification: Notification) {
        let field = notification.object as? NSTextField
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if field === addressField {
            addressHost = host.isEmpty ? nil : host
            loadDeviceSharing()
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
        if field === hostField || field === usernameField || field === domainField {
            retryPasswordLookup = nil
            passwordField.stringValue = ""
            if field !== domainField { loadRememberChoice() }
            let saved = savedEntra
            let active = saved || choseEntra
            if field === hostField || active != usingEntra {
                if saved, route.selectedSegment != 1 {
                    route.selectedSegment = 1
                    loadDeviceSharing()
                }
                entraBox.state = active ? .on : .off
                updateRoute()
            }
        }
        if field === passwordField { retryPasswordLookup = nil }
        if field !== passwordField, field !== addressField, connectButton.isEnabled, pendingLauncher != nil {
            launchers = []
            show(status: "")
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        let field = notification.object as? NSTextField
        if field === hostField || field === usernameField || field === domainField {
            if field === hostField, !addressField.stringValue.isEmpty {
                addressHost = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            loadSavedPassword()
        }
    }

    func fill(host: String, username: String, password: String) {
        retryPasswordLookup = nil
        hostField.stringValue = host
        usernameField.stringValue = username
        loadRoute()
        loadSharing()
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
        show(status: "\(name) sharing turned off. Allow access in System Settings → Privacy & Security or connect without it.")
    }

    @objc func connectClicked() {
        guard connectButton.isEnabled else { return }
        let trimmed = { (field: NSTextField) in field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        var settings = ConnectionSettings(
            host: trimmed(hostField),
            username: trimmed(usernameField),
            password: usingEntra ? "" : passwordField.stringValue,
            domain: usingEntra ? "" : trimmed(domainField),
            commandAsControl: commandSwitch.state == .on,
            insecure: false,
            clipboard: ClipboardMode(rawValue: UInt32(clamping: clipboardMenu.indexOfSelectedItem)) ?? .text,
            audio: audioSwitch.state == .on,
            video: videoSwitch.state == .on,
            sharing: DeviceSharing(
                microphone: microphoneSwitch.state == .on,
                camera: cameraSwitch.state == .on,
                folder: sharedFolder,
                printer: printerSwitch.state == .on
            )
        )
        guard !settings.host.isEmpty, !settings.username.isEmpty else {
            show(status: "Enter a PC name or address and your Windows user name.")
            return
        }
        if settings.host.contains("#") || (settings.host.hasPrefix("tc") && !settings.host.contains(".") && settings.host.count >= 54) {
            show(status: "Enter the Windows name in PC and paste the secret address in the Tailcat field.")
            return
        }
        guard allowCapture(.audio, control: microphoneSwitch, name: "Microphone"),
              allowCapture(.video, control: cameraSwitch, name: "Camera") else { return }
        if route.selectedSegment == 1 {
            do {
                settings.tunnel = try tailcat.tunnel(
                    host: settings.host, address: trimmed(addressField), useEntra: usingEntra,
                    savedSetup: defaults.string(forKey: setupKey), confirmReplacement: confirmReplacement
                )
            } catch {
                show(status: error.localizedDescription)
                return
            }
            defaults.set(true, forKey: routeKey)
            addressField.stringValue = ""
            // A blank retry after failed Entra enrollment goes back to the saved peer.
            if settings.tunnel?.pendingPairing != nil { loadDeviceSharing() }
            updateRoute()
        } else if defaults.bool(forKey: routeKey) {
            defaults.set(false, forKey: routeKey)
        }
        if usingEntra {
            settings.rememberEntra = rememberBox.state == .on
            if !settings.rememberEntra {
                let shouldForget = defaults.bool(forKey: pendingForgetKey)
                    || (defaults.object(forKey: rememberKey) as? Bool != false
                        && defaults.object(forKey: "entraProfile." + settings.accountKey) != nil)
                defaults.set(false, forKey: rememberKey)
                if shouldForget {
                    if let error = EntraRequest.forgetError(forgetSignIn(settings.host, settings.username)) {
                        defaults.set(true, forKey: pendingForgetKey)
                        forgetWarning = (entraAccount, error.localizedDescription)
                    } else {
                        defaults.removeObject(forKey: pendingForgetKey)
                        forgetWarning = nil
                    }
                }
            } else {
                defaults.set(true, forKey: rememberKey)
            }
            loadRememberChoice()
        } else {
            preparePassword(for: &settings)
            saveAccount(for: settings)
        }
        settings.clipboard.save(for: settings.host, defaults: defaults)
        defaults.set(settings.audio, forKey: "audio")
        defaults.set(settings.video, forKey: "video")
        if settings.tunnel?.pendingPairing == nil { saveCaptureChoices(for: settings) }
        defaults.set(settings.commandAsControl, forKey: "commandAsControl")
        onConnect?(settings)
    }

    // These three fields select one Keychain account on launch. An Entra
    // attempt has an empty domain, so save it only after Windows connects.
    private func saveAccount(for settings: ConnectionSettings) {
        defaults.set(settings.host, forKey: "host")
        defaults.set(settings.username, forKey: "username")
        defaults.set(settings.domain, forKey: "domain")
    }

    private func preparePassword(for settings: inout ConnectionSettings) {
        let account = Keychain.account(host: settings.host, username: settings.username, domain: settings.domain)
        let saving = savePasswordBox.state == .on
        Keychain.reconcileSavedAccounts(
            defaults: defaults, forgetting: saving ? nil : account, rename: keychain.rename, remove: keychain.remove
        )
        defaults.set(saving, forKey: "savePassword")
        if !saving {
            retryPasswordLookup = nil
        } else if !Keychain.isPendingAccount(account, defaults: defaults) {
            if !settings.password.isEmpty {
                _ = keychain.save(settings.password, account)
            } else if retryPasswordLookup == account, let password = keychain.read(account) {
                // Only retry a failed lookup while the password field is untouched.
                retryPasswordLookup = nil
                settings.password = password
                passwordField.stringValue = password
            }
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
            let names = launchers.map { StartMenuShortcuts.Entry(program: $0.program).name }
            let prefix = names.count == 1 ? "Open " : "Open \(names.count) apps · "
            launcherLabel.stringValue = prefix + names.joined(separator: ", ")
            launcherLabel.toolTip = launchers.map(\.program).joined(separator: "\n")
        }
        let warning = forgetWarning?.account == entraAccount ? forgetWarning?.message : nil
        let message = warning.map { status.isEmpty ? $0 : (status.contains($0) ? status : "\(status)\n\($0)") } ?? status
        statusLabel.stringValue = message
        statusRow.isHidden = message.isEmpty && !busy
        let controls: [NSControl] = [
            hostField, usernameField, domainField, passwordField, savePasswordBox, clipboardMenu,
            route, addressField, copyKey, entraBox, rememberBox, forgetButton,
            commandSwitch, audioSwitch, videoSwitch, optionsButton, connectButton, sharingButton,
        ]
        for control in controls { control.isEnabled = !busy }
        updateSharingControls()
        spinner.isHidden = !busy
        if busy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        sizeToFit()
    }
}
