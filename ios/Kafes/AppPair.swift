import SwiftUI

/// A shortcut references a saved pair by ID. It never supplies two new commands.
struct AppPair: Codable, Identifiable, Equatable {
    let id: UUID
    let title: String
    let first, second: String

    var program: Program {
        Program(id: "kafes-pair:" + id.uuidString.lowercased(), title: title, symbol: "rectangle.split.2x1.fill")
    }

    static func isPair(_ command: String) -> Bool { command.hasPrefix("kafes-pair:") }
    static func key(_ pc: SavedPC) -> String { pc.preferenceKey("appPairs") }

    static func all(on pc: SavedPC, defaults: UserDefaults = .standard) -> [Self] {
        decode(defaults.data(forKey: key(pc)))
    }

    static func decode(_ data: Data?) -> [Self] {
        guard let data, let saved = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        return saved.filter { !$0.first.isEmpty && !$0.second.isEmpty && !isPair($0.first) && !isPair($0.second) && Program.key(of: $0.first) != Program.key(of: $0.second) }
    }

    static func find(_ command: String, on pc: SavedPC, defaults: UserDefaults) -> Self? {
        all(on: pc, defaults: defaults).first { $0.program.id == command }
    }

    static func forget(_ pc: SavedPC, defaults: UserDefaults) {
        defaults.removeObject(forKey: key(pc))
    }
}

struct PairShelf: View {
    let pc: SavedPC
    let open: (String) -> Void
    let home: (Program) -> Void
    @AppStorage private var data: Data

    init(pc: SavedPC, open: @escaping (String) -> Void, home: @escaping (Program) -> Void) {
        self.pc = pc
        self.open = open
        self.home = home
        _data = AppStorage(wrappedValue: Data(), AppPair.key(pc))
    }

    var body: some View {
        let pairs = AppPair.decode(data)
        if !pairs.isEmpty {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 175), spacing: 10)], alignment: .leading) {
                ForEach(pairs) { pair in
                    Button { open(pair.program.id) } label: {
                        Label(pair.title, systemImage: pair.program.symbol).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                            .background(Color.tile, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(PressedTile())
                    .contextMenu {
                        Button("Add to Home Screen…", systemImage: "plus.square.on.square") { home(pair.program) }
                        Button("Delete Pair", systemImage: "trash", role: .destructive) {
                            data = (try? JSONEncoder().encode(pairs.filter { $0.id != pair.id })) ?? data
                            KafesShortcuts.updateAppShortcutParameters()
                        }
                    }
                }
            }
        }
    }
}

struct PairEditor: View {
    let pc: SavedPC
    let first: Program
    let programs: [Program]
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var search = ""
    @State private var second: Program?

    var body: some View {
        NavigationStack {
            List {
                Section("Name") {
                    TextField(first.title + " + " + (second?.title ?? "…"), text: $name)
                }
                Section("Open beside \(first.title)") {
                    ForEach(programs.filter { $0.key != first.key && (search.isEmpty || $0.title.localizedStandardContains(search)) }) { app in
                        Button { second = app } label: {
                            HStack {
                                Label(app.title, systemImage: app.symbol)
                                Spacer()
                                if second?.id == app.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            }
            .navigationTitle("New App Pair").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Find the second app")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let second else { return }
                        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let pair = AppPair(id: UUID(), title: title.isEmpty ? first.title + " + " + second.title : title,
                                           first: first.id, second: second.id)
                        UserDefaults.standard.set(try? JSONEncoder().encode([pair] + AppPair.all(on: pc)), forKey: AppPair.key(pc))
                        KafesShortcuts.updateAppShortcutParameters()
                        dismiss()
                    }.disabled(second == nil)
                }
            }
        }
    }
}
