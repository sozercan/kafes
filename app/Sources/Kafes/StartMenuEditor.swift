import SwiftUI

/// Keep edits local until Save, even if the Windows session ends during editing.
struct StartMenuEditor: View {
    @State var shortcuts: StartMenuShortcuts
    let save: (StartMenuShortcuts) -> Void
    @State private var input = ""
    @State private var reveal: String?

    static func edit(_ shortcuts: StartMenuShortcuts, account: String) -> StartMenuShortcuts? {
        var result: StartMenuShortcuts?
        StartMenuPanel(title: "Customize Start Menu", context: account, width: 432) {
            Self(shortcuts: shortcuts) {
                result = $0
                NSApp.stopModal()
            }
        }.present()
        return result
    }

    private var empty: Bool { input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 12) {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($shortcuts.entries, id: \.program) { $entry in
                            row($entry).id(entry.program)
                        }
                    }
                }
                .frame(height: CGFloat(min(6, shortcuts.entries.count)) * 46)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                }
                .onChange(of: reveal) { program in
                    guard let program else { return }
                    scroll.scrollTo(program)
                    reveal = nil
                }
            }
            HStack(spacing: 12) {
                ProgramField(input: $input, submit: add)
                Button("Add", action: add).controlSize(.large).disabled(empty)
            }
        }
        HStack {
            Button("Restore Defaults") {
                shortcuts.entries = shortcuts.standard
                input = ""
                reveal = shortcuts.standard.first?.program
            }.buttonStyle(.borderless)
            Spacer()
            Button("Cancel") { NSApp.stopModal() }.keyboardShortcut(.cancelAction)
            Button {
                if empty || shortcuts.add(input) != nil { save(shortcuts) } else { NSSound.beep() }
            } label: {
                Text("Save").frame(minWidth: 58)
            }.keyboardShortcut(.defaultAction)
        }.controlSize(.large)
    }

    private func row(_ binding: Binding<StartMenuShortcuts.Entry>) -> some View {
        let entry = binding.wrappedValue
        return HStack(spacing: 12) {
            Image(nsImage: shortcuts.image(for: entry)).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name).foregroundStyle(entry.shown ? .primary : .secondary)
                if entry.program.contains("\\") || entry.program.contains("/") {
                    Text(entry.program).font(.caption).foregroundStyle(.secondary)
                }
            }.lineLimit(1).truncationMode(.middle).help(entry.program)
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                ForEach([-1, 1], id: \.self) { step in
                    let up = step < 0
                    let label = "Move \(entry.name) \(up ? "up" : "down")"
                    Button {
                        guard let i = shortcuts.entries.firstIndex(of: entry),
                              shortcuts.entries.indices.contains(i + step) else { return }
                        reveal = entry.program
                        shortcuts.entries.swapAt(i, i + step)
                    } label: {
                        Image(systemName: up ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .medium)).frame(width: 24, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless).help(label).accessibilityLabel(label)
                    .disabled(entry == (up ? shortcuts.entries.first : shortcuts.entries.last))
                }
            }
            Toggle("Show \(entry.name)", isOn: binding.shown)
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .frame(height: 46)
        .overlay(alignment: .bottom) {
            if entry != shortcuts.entries.last { Divider() }
        }
        .padding(.horizontal, 14)
    }

    private func add() {
        guard let index = shortcuts.add(input) else { return NSSound.beep() }
        input = ""
        reveal = shortcuts.entries[index].program
    }
}
