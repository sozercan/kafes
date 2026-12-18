import SwiftUI

/// Keep edits local until Save, even if the Windows session ends during editing.
struct StartMenuEditor: View {
    let account: String
    @State var shortcuts: StartMenuShortcuts
    let save: (StartMenuShortcuts) -> Void
    @State private var input = ""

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
                List($shortcuts.entries, id: \.program) { $entry in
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
                                let program = entry.program
                                guard let i = shortcuts.entries.firstIndex(of: entry) else { return }
                                shortcuts.entries.swapAt(i, i + step)
                                scroll.scrollTo(program)
                            } label: {
                                Image(systemName: up ? "chevron.up" : "chevron.down").frame(width: 22, height: 24)
                            }
                            .buttonStyle(.borderless).help(label).accessibilityLabel(label)
                            .disabled(entry == (up ? shortcuts.entries.first : shortcuts.entries.last))
                        }
                    }
                }.listStyle(.plain).frame(height: 278)
                HStack {
                    TextField("Windows program name or full path", text: $input).onSubmit { add(scroll) }
                    Button("Add") { add(scroll) }.disabled(empty)
                }
            }
            HStack {
                Button("Restore Defaults") {
                    shortcuts.entries = shortcuts.standard
                    input = ""
                }
                Spacer()
                Button("Cancel") { NSApp.stopModal() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if empty || shortcuts.add(input) != nil { save(shortcuts) } else { NSSound.beep() }
                }.keyboardShortcut(.defaultAction)
            }
        }.frame(width: 420).padding(20)
    }

    private func add(_ scroll: ScrollViewProxy) {
        guard let index = shortcuts.add(input) else { return NSSound.beep() }
        input = ""
        scroll.scrollTo(shortcuts.entries[index].program)
    }
}
