import SwiftUI

/// Keep edits local until Save, even if the Windows session ends during editing.
struct StartMenuEditor: View {
    let account: String
    @State var shortcuts: StartMenuShortcuts
    let save: (StartMenuShortcuts) -> Void
    @State private var input = ""
    @State private var reveal: String?

    static func edit(_ shortcuts: StartMenuShortcuts, account: String) -> StartMenuShortcuts? {
        var result: StartMenuShortcuts?
        let panel = NSPanel(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        panel.title = "Customize Start Menu"
        panel.contentViewController = NSHostingController(rootView: Self(account: account, shortcuts: shortcuts) {
            result = $0
            NSApp.stopModal()
        })
        panel.center()
        NSApp.runModal(for: panel)
        panel.orderOut(nil)
        return result
    }

    private var empty: Bool { input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose apps to show for \(account).").lineLimit(1).truncationMode(.middle).help(account)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($shortcuts.entries, id: \.program) { $entry in
                            HStack {
                                Toggle("Show \(entry.name)", isOn: $entry.shown).labelsHidden().toggleStyle(.checkbox)
                                Image(nsImage: shortcuts.image(for: entry)).frame(width: 20)
                                VStack(alignment: .leading) {
                                    Text(entry.name)
                                    Text(entry.program).font(.caption).foregroundStyle(.secondary)
                                }.lineLimit(1).truncationMode(.middle).help(entry.program)
                                Spacer()
                                ForEach([-1, 1], id: \.self) { step in
                                    let up = step < 0
                                    let label = "Move \(entry.name) \(up ? "up" : "down")"
                                    Button {
                                        guard let i = shortcuts.entries.firstIndex(of: entry) else { return }
                                        reveal = entry.program
                                        shortcuts.entries.swapAt(i, i + step)
                                    } label: {
                                        Image(systemName: up ? "chevron.up" : "chevron.down").frame(width: 22, height: 24)
                                    }
                                    .buttonStyle(.borderless).help(label).accessibilityLabel(label)
                                    .disabled(entry == (up ? shortcuts.entries.first : shortcuts.entries.last))
                                }
                            }.padding(.horizontal, 8).frame(height: 39).id(entry.program)
                        }
                    }
                }.frame(height: 278).background(.background)
                .onChange(of: reveal) { program in
                    guard let program else { return }
                    scroll.scrollTo(program)
                    reveal = nil
                }
                HStack {
                    TextField("Windows program name or full path", text: $input).onSubmit { add() }
                    Button("Add") { add() }.disabled(empty)
                }
                HStack {
                    Button("Restore Defaults") {
                        shortcuts.entries = shortcuts.standard
                        input = ""
                        reveal = shortcuts.standard.first?.program
                    }
                    Spacer()
                    Button("Cancel") { NSApp.stopModal() }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        if empty || shortcuts.add(input) != nil { save(shortcuts) } else { NSSound.beep() }
                    }.keyboardShortcut(.defaultAction)
                }
            }
        }.frame(width: 420).padding(20)
    }

    private func add() {
        guard let index = shortcuts.add(input) else { return NSSound.beep() }
        input = ""
        reveal = shortcuts.entries[index].program
    }
}
