import SwiftUI

/// Keep edits local until Save, even if the Windows session ends during editing.
struct StartMenuEditor: View {
    @State var shortcuts: StartMenuShortcuts
    /// What the user can add without knowing its path. The list can arrive during editing.
    let open: [StartMenuShortcuts.Choice]
    @ObservedObject var installed: InstalledApps
    let save: (StartMenuShortcuts) -> Void
    @State private var selection: String?
    @State private var adding = false

    private static let rowHeight: CGFloat = 40

    static func edit(
        _ shortcuts: StartMenuShortcuts, account: String,
        open: [StartMenuShortcuts.Choice], installed: InstalledApps
    ) -> StartMenuShortcuts? {
        var result: StartMenuShortcuts?
        StartMenuPanel(title: "Customize Start Menu", context: account, width: 432) {
            Self(shortcuts: shortcuts, open: open, installed: installed) {
                result = $0
                NSApp.stopModal()
            }
        }.present()
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            list
            HStack {
                Button("Add App…") { adding = true }
                    .controlSize(.large)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .popover(isPresented: $adding, arrowEdge: .bottom) {
                        StartMenuPicker(shortcuts: $shortcuts, selection: $selection, open: open,
                                        installed: installed.apps.map(\.choice), icons: installed.icons)
                    }
                Spacer()
                let visible = shortcuts.visible
                if let entry = visible.first(where: { $0.program == selection }) {
                    Button { move(entry, by: -1) } label: { Label("Move Up", systemImage: "arrow.up") }
                        .disabled(entry == visible.first).help("Move up (⌥⌘↑)")
                        .keyboardShortcut(.upArrow, modifiers: [.option, .command])
                    Button { move(entry, by: 1) } label: { Label("Move Down", systemImage: "arrow.down") }
                        .disabled(entry == visible.last).help("Move down (⌥⌘↓)")
                        .keyboardShortcut(.downArrow, modifiers: [.option, .command])
                } else if visible.count > 1 {
                    Text("Drag to reorder or select an app to move it.").font(.callout).foregroundStyle(.secondary)
                }
            }.labelStyle(.iconOnly)
        }
        HStack {
            Button("Restore Defaults") {
                shortcuts.entries = shortcuts.standard
                selection = nil
            }.buttonStyle(.borderless)
                .disabled(shortcuts.entries == shortcuts.standard)
                .help("Restore built-in apps and saved launchers. Manually added shortcuts are removed when you save.")
            Spacer()
            Button("Cancel") { NSApp.stopModal() }.keyboardShortcut(.cancelAction)
            Button { save(shortcuts) } label: {
                Text("Save").frame(minWidth: 58)
            }.keyboardShortcut(.defaultAction)
        }.controlSize(.large)
    }

    private var list: some View {
        let visible = shortcuts.visible
        return ScrollViewReader { scroll in
            List(selection: $selection) {
                ForEach(visible, id: \.program) { entry in
                    row(entry, first: entry == visible.first, last: entry == visible.last)
                }
                .onMove { shortcuts.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, Self.rowHeight)
            .onDeleteCommand { selection.map(remove) }
            .onChange(of: selection) { program in
                if let program { scroll.scrollTo(program) }
            }
            .onChange(of: visible.map(\.program)) { _ in
                if let selection { scroll.scrollTo(selection) }
            }
        }
        .frame(height: CGFloat(min(6, max(2, visible.count))) * Self.rowHeight + 8)
        .overlay {
            if visible.isEmpty { Text("Choose Add App or Restore Defaults to add shortcuts.").foregroundStyle(.secondary) }
        }
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        }
    }

    private func row(_ entry: StartMenuShortcuts.Entry, first: Bool, last: Bool) -> some View {
        HStack(spacing: 12) {
            // A hint only: the whole row can be dragged.
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).accessibilityHidden(true)
            Image(nsImage: shortcuts.image(for: entry, icons: installed.icons)).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                if let path = entry.path { Text(path).font(.caption).foregroundStyle(.secondary) }
            }.lineLimit(1).truncationMode(.middle).help(entry.path ?? entry.name)
            Spacer(minLength: 0)
            Button { remove(entry.program) } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .medium)).frame(width: 24, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Remove from the Start menu only. Dock and Spotlight launchers stay available.")
            .accessibilityLabel("Remove \(entry.name)")
        }
        .frame(height: Self.rowHeight - 8)
        .contextMenu {
            Button("Move Up") { move(entry, by: -1) }.disabled(first)
            Button("Move Down") { move(entry, by: 1) }.disabled(last)
            Divider()
            if let path = entry.path {
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                }
            }
            Button("Remove") { remove(entry.program) }
        }
        // VoiceOver cannot drag.
        .accessibilityAction(named: "Move Up") { move(entry, by: -1) }
        .accessibilityAction(named: "Move Down") { move(entry, by: 1) }
    }

    private func move(_ entry: StartMenuShortcuts.Entry, by step: Int) {
        let visible = shortcuts.visible
        guard let index = visible.firstIndex(of: entry), visible.indices.contains(index + step) else { return }
        shortcuts.move(fromOffsets: [index], toOffset: step < 0 ? index - 1 : index + 2)
    }

    private func remove(_ program: String) {
        let index = shortcuts.visible.firstIndex { $0.program == program }
        shortcuts.remove(program)
        if selection == program, let index {
            let remaining = shortcuts.visible
            selection = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)].program
        }
    }
}

/// Finds an app by name. A path or program name still works for those Windows does not list.
struct StartMenuPicker: View {
    @Binding var shortcuts: StartMenuShortcuts
    @Binding var selection: String?
    let open: [StartMenuShortcuts.Choice]
    let installed: [StartMenuShortcuts.Choice]
    let icons: [String: NSImage]
    @State private var search = ""
    @FocusState private var searching: Bool

    private var typed: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let groups = shortcuts.choices(open: open, installed: installed, search: search)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Search, or enter a program or path", text: $search)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .focused($searching).onAppear { searching = true }
                    .onSubmit {
                        guard let program = WindowsLaunch.typedProgram(typed) else { return }
                        let matches = groups.flatMap(\.choices)
                        if let exact = matches.first(where: { $0.program.lowercased() == program.lowercased() }) {
                            add(exact.program, title: exact.name)
                        } else if matches.count == 1, let match = matches.first, match.name.lowercased() == program.lowercased() {
                            add(match.program, title: match.name)
                        } else {
                            // A path or executable can also be part of another program's path.
                            if !matches.contains(where: { $0.name.localizedStandardContains(program) }) { addTyped() }
                            return
                        }
                        search = ""
                    }
                if !search.isEmpty {
                    Button { search = ""; searching = true } label: { Label("Clear search", systemImage: "xmark.circle.fill") }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Clear search")
                }
            }
            if !typed.isEmpty {
                if let program = WindowsLaunch.typedProgram(typed) {
                    HStack {
                        Text("“\(program)” as a program or path").lineLimit(1).truncationMode(.middle).help(program)
                        Spacer(minLength: 8)
                        if shortcuts.shows(program) {
                            Text("Added").foregroundStyle(.secondary)
                        } else {
                            Button("Add", action: addTyped).accessibilityLabel("Add program or path \(program)")
                        }
                    }.frame(minHeight: 28)
                } else {
                    Text("Enter one program or path on a single line.").foregroundStyle(.red)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(groups, id: \.title) { group in
                        Text(group.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 6)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.choices, id: \.program, content: row)
                    }
                    if WindowsLaunch.typedProgram(typed) != nil && groups.isEmpty {
                        Text("No matching apps. You can still add a program by name or full path.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if typed.isEmpty && installed.isEmpty {
                        Text("Kafes lists the apps on this PC shortly after you open the first one. Until then, choose All Apps… in the Start menu.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 8)
                    }
                }.padding(.trailing, 10)
            }
        }
        .padding(14)
        .frame(width: 320, height: 340)
    }

    private func row(_ choice: StartMenuShortcuts.Choice) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: shortcuts.image(for: .init(program: choice.program), icons: icons)).frame(width: 20)
                .accessibilityHidden(true)
            Text(choice.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if shortcuts.shows(choice.program) {
                Text("Added").foregroundStyle(.secondary)
            } else {
                Button("Add") { add(choice.program, title: choice.name) }.accessibilityLabel("Add \(choice.name)")
            }
        }.frame(minHeight: 28).help(StartMenuShortcuts.Entry(program: choice.program).path ?? choice.name)
    }

    private func addTyped() {
        if add(typed, title: nil) { search = ""; searching = true }
    }

    @discardableResult
    private func add(_ program: String, title: String?) -> Bool {
        guard let index = shortcuts.add(program, title: title) else { return false }
        selection = shortcuts.entries[index].program
        return true
    }
}
