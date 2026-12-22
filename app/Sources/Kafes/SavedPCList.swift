import SwiftUI

/// The saved PCs next to the connection form.
struct SavedPCList: View {
    final class Model: ObservableObject {
        @Published var pcs: [SavedPC] = []
        /// The PC in the form, if it is a saved one.
        @Published var selection: SavedPC?
        @Published var busy = false
        var select: (SavedPC?) -> Void = { _ in }
        var connect: (SavedPC) -> Void = { _ in }
        var remove: (SavedPC) -> Void = { _ in }
    }

    static let width: CGFloat = 212
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 0) {
            // Clicking an empty part keeps the form as it is.
            List(selection: Binding(get: { model.selection }, set: { if let pc = $0 { model.select(pc) } })) {
                Section("Saved PCs") {
                    ForEach(model.pcs, id: \.self, content: row)
                }
            }
            .listStyle(.sidebar)
            .contextMenu(forSelectionType: SavedPC.self) { selected in
                if let pc = selected.first {
                    Button("Connect") { model.connect(pc) }
                    Divider()
                    Button("Remove…") { model.remove(pc) }
                }
            } primaryAction: { selected in
                if let pc = selected.first { model.connect(pc) }
            }
            HStack {
                Button { model.select(nil) } label: { Label("New PC", systemImage: "plus") }
                    .buttonStyle(.borderless)
                Spacer()
            }
            .padding(12)
        }
        .disabled(model.busy)
    }

    private func row(_ pc: SavedPC) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(pc.host)
                Text(pc.username).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Button { model.connect(pc) } label: {
                Image(systemName: "arrow.right.circle.fill").font(.system(size: 17)).contentShape(Circle())
            }
            .buttonStyle(.borderless)
            .help("Connect to \(pc.host)")
            .accessibilityLabel("Connect to \(pc.host)")
        }
        .padding(.vertical, 3)
        .help(pc.account)
    }
}
