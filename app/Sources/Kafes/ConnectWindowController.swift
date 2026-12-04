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
    private let commandBox = NSButton(checkboxWithTitle: "Send ⌘ as Ctrl", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private var statusRow: NSView?
    private let defaults = UserDefaults.standard

    init() {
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
        hostField.placeholderString = "PC name or address, such as my-pc or 192.168.1.20"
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
        let grid = NSGridView(views: [
            [label("PC:"), hostField],
            [label("User name:"), usernameField],
            [label("Password:"), passwordField],
            [label("Domain:"), domainField],
            [label("Program:"), programField],
            [NSGridCell.emptyContentView, savePasswordBox],
            [NSGridCell.emptyContentView, commandBox],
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

    private func account(host: String, username: String) -> String {
        "\(username)@\(host)"
    }

    private func loadSavedSettings() {
        hostField.stringValue = defaults.string(forKey: "host") ?? ""
        usernameField.stringValue = defaults.string(forKey: "username") ?? ""
        domainField.stringValue = defaults.string(forKey: "domain") ?? ""
        programField.stringValue = defaults.string(forKey: "program") ?? "notepad.exe"
        commandBox.state = defaults.object(forKey: "commandAsControl") as? Bool ?? true ? .on : .off
        savePasswordBox.state = defaults.object(forKey: "savePassword") as? Bool ?? true ? .on : .off
        loadSavedPassword()
    }

    private func loadSavedPassword() {
        guard !hostField.stringValue.isEmpty, !usernameField.stringValue.isEmpty, passwordField.stringValue.isEmpty else {
            return
        }
        let account = account(host: hostField.stringValue, username: usernameField.stringValue)
        passwordField.stringValue = Keychain.password(account: account) ?? ""
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        let field = notification.object as? NSTextField
        if field === hostField || field === usernameField {
            loadSavedPassword()
        }
    }

    /// The program to start; the "Run Program" command reuses it as its suggestion.
    var program: String {
        programField.stringValue
    }

    func fill(host: String, username: String, password: String) {
        hostField.stringValue = host
        usernameField.stringValue = username
        passwordField.stringValue = password
    }

    @objc func connectClicked() {
        let trimmed = { (field: NSTextField) in field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        let settings = ConnectionSettings(
            host: trimmed(hostField),
            username: trimmed(usernameField),
            password: passwordField.stringValue,
            domain: trimmed(domainField),
            program: trimmed(programField),
            commandAsControl: commandBox.state == .on,
            insecure: false
        )
        guard !settings.host.isEmpty, !settings.username.isEmpty, !settings.program.isEmpty else {
            show(status: "Enter the PC, the user name and a program to start.")
            return
        }
        defaults.set(settings.host, forKey: "host")
        defaults.set(settings.username, forKey: "username")
        defaults.set(settings.domain, forKey: "domain")
        defaults.set(settings.program, forKey: "program")
        defaults.set(settings.commandAsControl, forKey: "commandAsControl")
        defaults.set(savePasswordBox.state == .on, forKey: "savePassword")
        let account = account(host: settings.host, username: settings.username)
        if savePasswordBox.state == .on {
            Keychain.save(password: settings.password, account: account)
        } else {
            Keychain.delete(account: account)
        }
        onConnect?(settings)
    }

    func show(status: String, busy: Bool = false) {
        statusLabel.stringValue = status
        statusRow?.isHidden = status.isEmpty && !busy
        connectButton.isEnabled = !busy
        if busy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }
}
