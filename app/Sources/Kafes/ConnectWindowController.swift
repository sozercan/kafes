import AppKit

/// Sign in to a Windows PC, optionally on behalf of Dock or Spotlight launchers.
final class ConnectWindowController: NSWindowController, NSTextFieldDelegate {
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
    var forgetSignIn: (String, String) -> Bool = EntraRequest.forget
    private let credentialLine = NSBox()
    private lazy var passwordRow = fieldRow("Password", symbol: "key", field: passwordField, placeholder: "Enter password")
    private let domainField = NSTextField()
    private let launcherLabel = NSTextField(labelWithString: "")
    private let optionsButton = NSButton(title: "Options", target: nil, action: nil)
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
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private let statusRow = NSStackView()
    private let defaults: UserDefaults
    private let keychain: Keychain.Operations
    private let tailcat: Tailcat
    private var retryPasswordLookup: String?
    private var addressHost: String?
    private var choseEntra = false
    private var launchers: [ProgramLaunchers.Target] = []
    var pendingLauncher: ProgramLaunchers.Target? { launchers.first }

    init(defaults: UserDefaults = .standard, keychain: Keychain.Operations = .init(), tailcat: Tailcat = Tailcat()) {
        self.defaults = defaults
        self.keychain = keychain
        self.tailcat = tailcat
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.formWidth + 2 * Self.margin, height: 10),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Kafes"
        window.isReleasedWhenClosed = false
        super.init(window: window)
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
        entraBox.toolTip = "Use your work account and Company Portal through macOS system sign-in."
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
        let account = NSStackView(views: [route, credentials, entraBox, rememberRow, savePasswordBox])
        account.orientation = .vertical
        account.alignment = .leading
        account.spacing = 12

        clipboardMenu.addItems(withTitles: ClipboardMode.allCases.map(\.title))
        clipboardMenu.toolTip = "Choose what can be copied between this Mac and Windows in either direction."
        commandSwitch.toolTip = "⌘C, ⌘V, ⌘S and other shortcuts work in Windows apps as they do on a Mac."
        optionsButton.isBordered = false
        optionsButton.setButtonType(.pushOnPushOff)
        optionsButton.imagePosition = .imageLeading
        optionsButton.target = self
        optionsButton.action = #selector(updateOptions)
        connectButton.controlSize = .large
        connectButton.keyEquivalent = "\r"
        connectButton.target = self
        connectButton.action = #selector(connectClicked)
        let actions = NSStackView(views: [optionsButton, NSView(), connectButton])

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.preferredMaxLayoutWidth = Self.formWidth - 24
        spinner.isHidden = true
        statusRow.addArrangedSubview(spinner)
        statusRow.addArrangedSubview(statusLabel)
        statusRow.isHidden = true

        let stack = NSStackView(views: [header, account, statusRow, actions, options])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 20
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
        if control is NSSwitch { control.controlSize = .small }
        let row = NSStackView(views: [NSTextField(labelWithString: title), NSView(), control])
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

    @objc private func updateOptions() {
        options.isHidden = optionsButton.state == .off
        let chevron = options.isHidden ? "chevron.right" : "chevron.down"
        optionsButton.image = NSImage(systemSymbolName: chevron, accessibilityDescription: nil)
        // Never hide which account a saved password or launcher belongs to.
        domainRow.isHidden = usingEntra || (options.isHidden && domainField.stringValue.isEmpty)
        domainLine.isHidden = domainRow.isHidden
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

    private func loadRememberChoice() {
        rememberBox.state = defaults.object(forKey: rememberKey) as? Bool == false ? .off : .on
        forgetButton.isHidden = rememberBox.state == .off || defaults.object(forKey: "entraProfile." + entraAccount) == nil
    }

    @objc private func forgetClicked() {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = usernameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard forgetSignIn(host, username) else {
            return show(status: "Could not remove the sign-in. Unlock Keychain and try again.")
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
    func verifyProfile(_ id: String?, for settings: ConnectionSettings) throws -> EntraProfiles.Check {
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
        defaults.set(true, forKey: "entraLogin." + settings.accountKey)
        // Keep future account lookups in sync with the verified Entra account.
        domainField.stringValue = settings.domain
        choseEntra = false
        try profiles.save(for: settings, defaults: defaults)
        defaults.set(setup, forKey: "entraSetup." + settings.host.lowercased())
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

    // File sharing is an opt-in for one PC. Don't carry it into a new
    // connection when a launcher or an edit changes the destination.
    private func loadClipboardMode() {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = ClipboardMode.saved(for: host, defaults: defaults)
        clipboardMenu.selectItem(at: Int(mode.rawValue))
    }

    private func loadSavedSettings() {
        Keychain.reconcileSavedAccounts(defaults: defaults, rename: keychain.rename, remove: keychain.remove)
        hostField.stringValue = defaults.string(forKey: "host") ?? ""
        usernameField.stringValue = defaults.string(forKey: "username") ?? ""
        domainField.stringValue = defaults.string(forKey: "domain") ?? ""
        loadRoute()
        loadClipboardMode()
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
        loadClipboardMode()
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
        }
        if field === hostField {
            loadClipboardMode()
            if let addressHost, addressHost.lowercased() != host.lowercased() {
                addressField.stringValue = ""
                self.addressHost = nil
            }
            // Never silently switch from a tunnel to a direct connection while typing.
            if defaults.bool(forKey: routeKey) { route.selectedSegment = 1 }
        }
        if field === hostField || field === usernameField || field === domainField {
            retryPasswordLookup = nil
            passwordField.stringValue = ""
            if field !== domainField { loadRememberChoice() }
            let saved = savedEntra
            let active = saved || choseEntra
            if field === hostField || active != usingEntra {
                if saved { route.selectedSegment = 1 }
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
        loadClipboardMode()
        passwordField.stringValue = usingEntra ? "" : password
    }

    @objc func connectClicked() {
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
            video: videoSwitch.state == .on
        )
        guard !settings.host.isEmpty, !settings.username.isEmpty else {
            show(status: "Enter a PC name or address and your Windows user name.")
            return
        }
        if settings.host.contains("#") || (settings.host.hasPrefix("tc") && !settings.host.contains(".") && settings.host.count >= 54) {
            show(status: "Enter the Windows name in PC and paste the secret address in the Tailcat field.")
            return
        }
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
            updateRoute()
        } else if defaults.bool(forKey: routeKey) {
            defaults.set(false, forKey: routeKey)
        }
        if usingEntra {
            settings.rememberEntra = rememberBox.state == .on
            if !settings.rememberEntra, defaults.object(forKey: rememberKey) as? Bool != false,
               defaults.object(forKey: "entraProfile." + settings.accountKey) != nil, !forgetSignIn(settings.host, settings.username) {
                return show(status: "Could not remove the sign-in. Unlock Keychain and try again.")
            }
            defaults.set(settings.rememberEntra, forKey: rememberKey)
            loadRememberChoice()
        } else {
            preparePassword(for: &settings)
        }
        defaults.set(settings.host, forKey: "host")
        defaults.set(settings.username, forKey: "username")
        defaults.set(settings.domain, forKey: "domain")
        settings.clipboard.save(for: settings.host, defaults: defaults)
        defaults.set(settings.audio, forKey: "audio")
        defaults.set(settings.video, forKey: "video")
        defaults.set(settings.commandAsControl, forKey: "commandAsControl")
        onConnect?(settings)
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

    func show(status: String, busy: Bool = false) {
        launcherLabel.isHidden = launchers.isEmpty
        if !launchers.isEmpty {
            let names = launchers.map { StartMenuShortcuts.Entry(program: $0.program).name }
            let prefix = names.count == 1 ? "Open " : "Open \(names.count) apps · "
            launcherLabel.stringValue = prefix + names.joined(separator: ", ")
            launcherLabel.toolTip = launchers.map(\.program).joined(separator: "\n")
        }
        statusLabel.stringValue = status
        statusRow.isHidden = status.isEmpty && !busy
        let controls: [NSControl] = [
            hostField, usernameField, domainField, passwordField, savePasswordBox, clipboardMenu,
            route, addressField, copyKey, entraBox, rememberBox, forgetButton,
            commandSwitch, audioSwitch, videoSwitch, optionsButton, connectButton,
        ]
        for control in controls { control.isEnabled = !busy }
        spinner.isHidden = !busy
        if busy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        sizeToFit()
    }
}
