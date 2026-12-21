import SwiftUI

/// Both Start commands edit local state. The caller checks the session again on return.
struct StartMenuPanel<Content: View>: View {
    let title: String
    let context: String
    let width: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image(nsImage: StartMenu.icon(size: 38)).accessibilityHidden(true)
                Text(title).font(.system(size: 20, weight: .semibold)).fixedSize()
                Spacer(minLength: 0)
                Text(context)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(context)
            }
            content()
        }
        .frame(width: width)
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
    }

    func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        panel.collectionBehavior.insert(.fullScreenAuxiliary)
        panel.title = title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        let controller = NSHostingController(rootView: self)
        panel.contentViewController = controller
        panel.setContentSize(controller.view.fittingSize)
        panel.center()
        return panel
    }

    func present() {
        let panel = makePanel()
        NSApp.runModal(for: panel)
        panel.orderOut(nil)
    }
}

struct ProgramField: View {
    @Binding var input: String
    let submit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal").foregroundStyle(.secondary)
            TextField("Program name or full path", text: $input)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit(submit)
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(focused ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: focused ? 2 : 0.5)
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onAppear { focused = true }
    }
}

struct RunProgramDialog: View {
    let run: (String) -> Void
    @State private var input = ""

    static func prompt(host: String) -> String? {
        var result: String?
        StartMenuPanel(title: "Run Program", context: host, width: 364) {
            Self { program in
                result = program
                NSApp.stopModal()
            }
        }.present()
        return result
    }

    private var program: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ProgramField(input: $input, submit: submit)
        HStack {
            Spacer()
            Button("Cancel") { NSApp.stopModal() }.keyboardShortcut(.cancelAction)
            Button(action: submit) { Text("Run").frame(minWidth: 58) }
                .keyboardShortcut(.defaultAction).disabled(program.isEmpty)
        }.controlSize(.large)
    }

    private func submit() {
        if !program.isEmpty { run(program) }
    }
}
