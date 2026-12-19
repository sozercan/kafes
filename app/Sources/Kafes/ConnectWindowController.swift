import AppKit
import AVFoundation

/// Sign in to a Windows PC, optionally on behalf of Dock or Spotlight launchers.
final class ConnectWindowController: NSWindowController, NSTextFieldDelegate, NSWindowDelegate {
    var onConnect: ((ConnectionSettings) -> Void)?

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
    private let usernameField = NSTextField()
    private let passwordField = NSSecureTextField()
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
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private let statusRow = NSStackView()
    private let defaults: UserDefaults
    private let keychain: Keychain.Operations
    private var retryPasswordLookup: String?
    private var launchers: [ProgramLaunchers.Target] = []
    var pendingLauncher: ProgramLaunchers.Target? { launchers.first }

    init(
        defaults: UserDefaults = .standard, keychain: Keychain.Operations = .init(),
        prompts: SharingPrompts = .init()
    ) {
        self.defaults = defaults
        self.keychain = keychain
        self.prompts = prompts
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.formWidth + 2 * Self.margin, height: 10),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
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

        let credentials = group([
            fieldRow("PC", symbol: "desktopcomputer", field: hostField, placeholder: "Name or IP address"),
            domainRow,
            fieldRow("User name", symbol: "person", field: usernameField, placeholder: "Name or email"),
            fieldRow("Password", symbol: "key", field: passwordField, placeholder: "Enter password"),
        ])
        sharingSummary.font = .systemFont(ofSize: 12)
        sharingSummary.textColor = .secondaryLabelColor
        sharingSummary.lineBreakMode = .byTruncatingTail
        sharingSummary.widthAnchor.constraint(equalToConstant: Self.formWidth).isActive = true
        let account = NSStackView(views: [credentials, savePasswordBox, sharingSummary])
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
        statusRow.addArrangedSubview(spinner)
        statusRow.addArrangedSubview(statusLabel)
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
        field.lineBreakMode = field === passwordField ? .byClipping : .byTruncatingMiddle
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
                let line = row === domainRow ? domainLine : NSBox()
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
        domainRow.isHidden = options.isHidden && domainField.stringValue.isEmpty
        domainLine.isHidden = domainRow.isHidden
        updateSharingSummary()
        window?.recalculateKeyViewLoop()
        sizeToFit()
    }

    private func sizeToFit() {
        guard let window, let content = window.contentView else { return }
        window.setContentSize(NSSize(width: content.bounds.width, height: content.fittingSize.height))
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
            guard let folder = prompts.chooseFolder(), host == hostField.stringValue else { return }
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
        microphoneSwitch.state = defaults.bool(forKey: "microphone." + host.lowercased()) ? .on : .off
        cameraSwitch.state = defaults.bool(forKey: "camera." + host.lowercased()) ? .on : .off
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
        loadSharing()
        audioSwitch.state = defaults.object(forKey: "audio") as? Bool ?? true ? .on : .off
        videoSwitch.state = defaults.object(forKey: "video") as? Bool ?? true ? .on : .off
        commandSwitch.state = defaults.object(forKey: "commandAsControl") as? Bool ?? true ? .on : .off
        savePasswordBox.state = defaults.object(forKey: "savePassword") as? Bool ?? true ? .on : .off
        loadSavedPassword()
    }

    private func loadSavedPassword() {
        guard savePasswordBox.state == .on, !hostField.stringValue.isEmpty,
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
        if field === hostField { loadSharing() }
        if field === hostField || field === usernameField || field === domainField {
            retryPasswordLookup = nil
            passwordField.stringValue = ""
        }
        if field === passwordField { retryPasswordLookup = nil }
        if field !== passwordField, connectButton.isEnabled, pendingLauncher != nil {
            launchers = []
            show(status: "")
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        let field = notification.object as? NSTextField
        if field === hostField || field === usernameField || field === domainField {
            loadSavedPassword()
        }
    }

    func fill(host: String, username: String, password: String) {
        retryPasswordLookup = nil
        hostField.stringValue = host
        loadSharing()
        usernameField.stringValue = username
        passwordField.stringValue = password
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
            password: passwordField.stringValue,
            domain: trimmed(domainField),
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
        guard allowCapture(.audio, control: microphoneSwitch, name: "Microphone"),
              allowCapture(.video, control: cameraSwitch, name: "Camera") else { return }
        let account = Keychain.account(host: settings.host, username: settings.username, domain: settings.domain)
        let saving = savePasswordBox.state == .on
        Keychain.reconcileSavedAccounts(
            defaults: defaults, forgetting: saving ? nil : account, rename: keychain.rename, remove: keychain.remove
        )
        defaults.set(settings.host, forKey: "host")
        defaults.set(settings.username, forKey: "username")
        defaults.set(settings.domain, forKey: "domain")
        settings.clipboard.save(for: settings.host, defaults: defaults)
        defaults.set(settings.audio, forKey: "audio")
        defaults.set(settings.video, forKey: "video")
        defaults.set(settings.sharing.microphone, forKey: "microphone." + settings.host.lowercased())
        defaults.set(settings.sharing.camera, forKey: "camera." + settings.host.lowercased())
        defaults.set(settings.commandAsControl, forKey: "commandAsControl")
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
        onConnect?(settings)
    }

    func show(status: String, busy: Bool = false) {
        pendingPermission = nil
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
