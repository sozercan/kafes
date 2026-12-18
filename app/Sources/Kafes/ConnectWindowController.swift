import AppKit

/// The window that asks which PC to connect to and which program to start.
final class ConnectWindowController: NSWindowController, NSTextFieldDelegate {
    var onConnect: ((ConnectionSettings) -> Void)?

    private let hostField = NSTextField()
    private let usernameField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let domainField = NSTextField()
    private let programField = NSTextField()
    private let savePasswordBox = NSButton(checkboxWithTitle: "Save password in Keychain", target: nil, action: nil)
    private let clipboardMenu = NSPopUpButton()
    private let audioBox = NSButton(checkboxWithTitle: "Play Windows audio on this Mac", target: nil, action: nil)
    private let videoBox = NSButton(checkboxWithTitle: "Use hardware H.264 decoding", target: nil, action: nil)
    private let commandBox = NSButton(checkboxWithTitle: "Send ⌘ as Ctrl", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private var statusRow: NSView?
    private let defaults: UserDefaults
    private let keychain: Keychain.Operations
    private var retryPasswordLookup: String?
    private(set) var pendingLauncher: ProgramLaunchers.Target?
    private var additionalLaunchers: [ProgramLaunchers.Target] = []

    init(defaults: UserDefaults = .standard, keychain: Keychain.Operations = .init()) {
        self.defaults = defaults
        self.keychain = keychain
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 10),
            styleMask: [.titled, .closable, .miniaturizable],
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
        hostField.placeholderString = "PC name or address, such as my-pc"
        usernameField.placeholderString = "Windows user name or Microsoft account email"
        domainField.placeholderString = "Optional"
        programField.placeholderString = #"Such as notepad.exe or C:\Program Files\App\app.exe"#
        for field in [hostField, usernameField, passwordField, domainField, programField] {
            field.delegate = self
        }

        func label(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.alignment = .right
            return label
        }
        clipboardMenu.addItems(withTitles: ClipboardMode.allCases.map(\.title))
        clipboardMenu.toolTip = "Choose what can be copied between this Mac and Windows in either direction."
        let grid = NSGridView(views: [
            [label("PC:"), hostField],
            [label("User name:"), usernameField],
            [label("Password:"), passwordField],
            [label("Domain:"), domainField],
            [label("Program:"), programField],
            [NSGridCell.emptyContentView, savePasswordBox],
            [label("Clipboard:"), clipboardMenu],
            [NSGridCell.emptyContentView, commandBox],
            [NSGridCell.emptyContentView, audioBox],
            [NSGridCell.emptyContentView, videoBox],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 10

        commandBox.toolTip = "⌘C, ⌘V, ⌘S and other shortcuts work in Windows apps as they do on a Mac."
        for field in [hostField, usernameField, passwordField, domainField, programField] {
            field.widthAnchor.constraint(equalToConstant: 320).isActive = true
        }

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.textColor = .secondaryLabelColor
        // Room for the spinner beside the text.
        statusLabel.preferredMaxLayoutWidth = grid.fittingSize.width - 24
        let status = NSStackView(views: [spinner, statusLabel])
        status.orientation = .horizontal
        status.alignment = .firstBaseline
        status.isHidden = true
        statusRow = status

        connectButton.keyEquivalent = "\r"
        connectButton.target = self
        connectButton.action = #selector(connectClicked)
        let buttons = NSStackView(views: [NSView(), connectButton])
        buttons.orientation = .horizontal

        let stack = NSStackView(views: [grid, status, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window?.contentView else { return }
        content.addSubview(stack)
        // The window takes the size of its contents.
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            status.widthAnchor.constraint(equalTo: grid.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: grid.widthAnchor),
        ])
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
        programField.stringValue = defaults.string(forKey: "program") ?? "notepad.exe"
        loadClipboardMode()
        audioBox.state = defaults.object(forKey: "audio") as? Bool ?? true ? .on : .off
        videoBox.state = defaults.object(forKey: "video") as? Bool ?? true ? .on : .off
        commandBox.state = defaults.object(forKey: "commandAsControl") as? Bool ?? true ? .on : .off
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
        if pendingLauncher == nil, !connecting {
            fillLauncher(target)
            additionalLaunchers = Array(targets.dropFirst())
        } else {
            additionalLaunchers.append(contentsOf: targets)
        }
        pendingLauncher = pendingLauncher ?? target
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
        programField.stringValue = target.program
        loadClipboardMode()
        loadSavedPassword()
    }

    /// A sign-out ends the Windows session. Replay its requests ahead of any
    /// launchers still waiting for a connection, without changing the form.
    func restoreLaunchers(_ targets: [ProgramLaunchers.Target]) {
        guard let first = targets.first else { return }
        pendingLauncher = first
        additionalLaunchers.insert(contentsOf: targets, at: 0)
    }

    /// Keep the selection across failed connections and consume it only once.
    func takeAdditionalLaunchers(for session: ConnectionSettings) -> [ProgramLaunchers.Target] {
        defer {
            pendingLauncher = nil
            additionalLaunchers = []
        }
        return additionalLaunchers.filter { $0.matches(session) }
    }

    func controlTextDidChange(_ notification: Notification) {
        let field = notification.object as? NSTextField
        if field === hostField { loadClipboardMode() }
        if field === hostField || field === usernameField || field === domainField {
            retryPasswordLookup = nil
            passwordField.stringValue = ""
        }
        if field === passwordField { retryPasswordLookup = nil }
        if field !== passwordField, connectButton.isEnabled, pendingLauncher != nil {
            pendingLauncher = nil
            additionalLaunchers = []
            show(status: "")
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        let field = notification.object as? NSTextField
        if field === hostField || field === usernameField || field === domainField {
            loadSavedPassword()
        }
    }

    /// The program to start; the "Run Program" command reuses it as its suggestion.
    var program: String {
        programField.stringValue
    }

    func fill(host: String, username: String, password: String) {
        retryPasswordLookup = nil
        hostField.stringValue = host
        loadClipboardMode()
        usernameField.stringValue = username
        passwordField.stringValue = password
    }

    @objc func connectClicked() {
        let trimmed = { (field: NSTextField) in field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        var settings = ConnectionSettings(
            host: trimmed(hostField),
            username: trimmed(usernameField),
            password: passwordField.stringValue,
            domain: trimmed(domainField),
            program: trimmed(programField),
            commandAsControl: commandBox.state == .on,
            insecure: false,
            clipboard: ClipboardMode(rawValue: UInt32(clamping: clipboardMenu.indexOfSelectedItem)) ?? .text,
            audio: audioBox.state == .on,
            video: videoBox.state == .on
        )
        guard !settings.host.isEmpty, !settings.username.isEmpty, !settings.program.isEmpty else {
            show(status: "Enter the PC, the user name and a program to start.")
            return
        }
        let account = Keychain.account(host: settings.host, username: settings.username, domain: settings.domain)
        let saving = savePasswordBox.state == .on
        Keychain.reconcileSavedAccounts(
            defaults: defaults, forgetting: saving ? nil : account, rename: keychain.rename, remove: keychain.remove
        )
        defaults.set(settings.host, forKey: "host")
        defaults.set(settings.username, forKey: "username")
        defaults.set(settings.domain, forKey: "domain")
        defaults.set(settings.program, forKey: "program")
        settings.clipboard.save(for: settings.host, defaults: defaults)
        defaults.set(settings.audio, forKey: "audio")
        defaults.set(settings.video, forKey: "video")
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
        var message = status
        if !busy, !additionalLaunchers.isEmpty {
            if !message.isEmpty { message += "\n" }
            message += "Also open " + additionalLaunchers.map(\.program).joined(separator: ", ")
        }
        statusLabel.stringValue = message
        statusRow?.isHidden = message.isEmpty && !busy
        connectButton.isEnabled = !busy
        // Editing these fields would cancel launchers attached to the submitted account.
        for field in [hostField, usernameField, domainField, programField] {
            field.isEnabled = !busy
        }
        if busy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }
}
