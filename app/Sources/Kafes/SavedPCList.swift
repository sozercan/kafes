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
        var searchFocusChanged: (Bool) -> Void = { _ in }
    }

    static let width: CGFloat = 212
    @ObservedObject var model: Model
    @State private var search = ""
    @FocusState private var searching: Bool

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = model.pcs.filter { query.isEmpty || $0.account.localizedStandardContains(query) }
        VStack(spacing: 0) {
            if model.pcs.count > 4 || !search.isEmpty {
                HStack {
                    TextField("Find PC or user", text: $search)
                        .textFieldStyle(.plain).focused($searching)
                        .onChange(of: searching, perform: model.searchFocusChanged)
                        .onDisappear { model.searchFocusChanged(false) }
                        .onSubmit { if matches.count == 1 { model.select(matches.first) } }
                        .onExitCommand { clearSearch() }
                    if !search.isEmpty {
                        Button(action: clearSearch) { Label("Clear search", systemImage: "xmark.circle.fill") }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                .padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 12).padding(.top, 6)
            }
            // Clicking an empty part keeps the form as it is.
            List(selection: Binding(get: { model.selection }, set: { if let pc = $0 { model.select(pc) } })) {
                Section("Saved PCs") {
                    ForEach(matches, id: \.self, content: row)
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if matches.isEmpty && !query.isEmpty {
                    VStack {
                        Text("No matching PCs").foregroundStyle(.secondary)
                        Button("Show All PCs", action: clearSearch)
                    }
                }
            }
            .contextMenu(forSelectionType: SavedPC.self) { selected in
                if let pc = selected.first, matches.contains(pc) {
                    Button("Connect") { model.connect(pc) }
                    Divider()
                    Button("Copy PC Address") { copy(pc.host) }
                    Button("Copy User Name") { copy(pc.loginName) }
                    Divider()
                    Button("Remove…") { model.remove(pc) }
                }
            } primaryAction: { selected in
                if let pc = selected.first, matches.contains(pc) { model.connect(pc) }
            }
            HStack {
                Button { search = ""; model.select(nil) } label: { Label("New PC", systemImage: "plus") }
                    .buttonStyle(.borderless)
                    .help("Clear the form to connect to another PC. Your saved PCs stay in the list.")
                Spacer()
            }
            .padding(12)
        }
        .disabled(model.busy)
        .onChange(of: model.pcs) { if $0.isEmpty { search = "" } }
    }

    private func clearSearch() {
        search = ""
        searching = true
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func row(_ pc: SavedPC) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "desktopcomputer").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(pc.host)
                Text(pc.loginName).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Button { model.connect(pc) } label: {
                Image(systemName: "arrow.right.circle.fill").font(.system(size: 17)).contentShape(Circle())
            }
            .buttonStyle(.borderless)
            .help("Connect to \(pc.host) as \(pc.loginName)")
            .accessibilityLabel("Connect to \(pc.host) as \(pc.loginName)")
        }
        .padding(.vertical, 3)
        .help(pc.account)
    }
}
