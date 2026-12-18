import AppKit

/// Edit a copy. Only Save changes the menu or the preferences for this PC.
final class StartMenuEditor: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private(set) var shortcuts: StartMenuShortcuts
    private let panel = NSPanel(
        contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false
    )
    private let table = NSTableView()
    private let program = NSTextField()
    private let addButton = NSButton(title: "Add", target: nil, action: nil)

    init(shortcuts: StartMenuShortcuts, account: String) {
        self.shortcuts = shortcuts
        super.init()
        panel.title = "Customize Start Menu"
        let description = NSTextField(labelWithString: "Choose apps to show for \(account).")
        description.toolTip = account
        description.lineBreakMode = .byTruncatingMiddle

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 44
        table.selectionHighlightStyle = .none
        table.addTableColumn(NSTableColumn(identifier: .init("Shortcut")))
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table

        program.placeholderString = "Windows program name or full path"
        program.setAccessibilityLabel("Windows program")
        program.delegate = self
        program.target = self
        program.action = #selector(addProgram)
        addButton.target = self
        addButton.action = #selector(addProgram)
        addButton.isEnabled = false
        let input = NSStackView(views: [program, addButton])

        let restore = NSButton(title: "Restore Defaults", target: self, action: #selector(restoreDefaults))
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "Save", target: self, action: #selector(save))
        save.keyEquivalent = "\r"
        let actions = NSStackView(views: [restore, NSView(), cancel, save])

        let stack = NSStackView(views: [description, scroll, input, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 20, right: 20)
        stack.setCustomSpacing(20, after: input)
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: 420),
            scroll.heightAnchor.constraint(equalToConstant: 278),
            description.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            input.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            actions.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
        panel.contentView = stack
        panel.setContentSize(stack.fittingSize)
        panel.center()
    }

    func runModal() -> Bool {
        defer { panel.orderOut(nil) }
        return NSApp.runModal(for: panel) == .OK
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shortcuts.entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = shortcuts.entries[row]
        let name = StartMenuShortcuts.name(entry.program)
        let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle(_:)))
        check.state = entry.hidden ? .off : .on
        check.tag = row
        check.setAccessibilityLabel("Show \(name)")
        let icon = NSImageView()
        icon.image = shortcuts.image(for: entry.program)
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let title = NSTextField(labelWithString: name)
        let path = NSTextField(labelWithString: entry.program)
        path.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        path.textColor = .secondaryLabelColor
        for label in [title, path] {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let labels = NSStackView(views: [title, path])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1
        labels.toolTip = entry.program

        func arrow(_ symbol: String, _ label: String, _ action: Selector, enabled: Bool) -> NSButton {
            let button = NSButton(title: "", target: self, action: action)
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.imagePosition = .imageOnly
            button.toolTip = label
            button.tag = row
            button.isBordered = false
            button.isEnabled = enabled
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
            return button
        }
        let up = arrow("chevron.up", "Move \(name) up", #selector(moveUp(_:)), enabled: row > 0)
        let down = arrow(
            "chevron.down", "Move \(name) down", #selector(moveDown(_:)), enabled: row + 1 < shortcuts.entries.count
        )
        let line = NSStackView(views: [check, icon, labels, NSView(), up, down])
        line.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        return line
    }

    @objc private func toggle(_ sender: NSButton) {
        shortcuts.entries[sender.tag].hidden = sender.state == .off
    }

    @objc private func moveUp(_ sender: NSButton) { move(sender.tag, to: sender.tag - 1) }
    @objc private func moveDown(_ sender: NSButton) { move(sender.tag, to: sender.tag + 1) }

    private func move(_ index: Int, to destination: Int) {
        shortcuts.entries.swapAt(index, destination)
        table.reloadData()
        table.scrollRowToVisible(destination)
    }

    func controlTextDidChange(_ notification: Notification) {
        addButton.isEnabled = !program.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc private func addProgram() {
        guard addButton.isEnabled else { return }
        guard let index = shortcuts.add(program.stringValue) else {
            program.selectText(nil)
            NSSound.beep()
            return
        }
        program.stringValue = ""
        addButton.isEnabled = false
        table.reloadData()
        table.scrollRowToVisible(index)
    }

    @objc private func restoreDefaults() {
        shortcuts.entries = shortcuts.standard
        program.stringValue = ""
        addButton.isEnabled = false
        table.reloadData()
        table.scrollRowToVisible(0)
    }

    @objc private func cancel() { NSApp.stopModal(withCode: .cancel) }

    @objc private func save() {
        if addButton.isEnabled {
            addProgram()
            guard !addButton.isEnabled else { return }
        }
        NSApp.stopModal(withCode: .OK)
    }
}
