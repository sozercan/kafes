import Photos
import SwiftUI

/// The apps opened last, which touching and holding the icon of Kafes offers.
struct RecentApp: Codable, Equatable {
    /// `ShortcutPC.id` of a PC that is saved.
    let pc: String
    let program: String
    let title: String

    private static let key = "recentApps"

    static func all(in defaults: UserDefaults = .standard) -> [RecentApp] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([RecentApp].self, from: $0) } ?? []
    }

    static func add(_ program: Program, on pc: SavedPC, defaults: UserDefaults = .standard) {
        let app = RecentApp(pc: pc.accountKey, program: program.id, title: program.title)
        let others = all(in: defaults).filter { $0.pc != app.pc || Program.key(of: $0.program) != program.key }
        // iOS shows no more than four.
        defaults.set(try? JSONEncoder().encode(Array(([app] + others).prefix(4))), forKey: key)
        updateMenu(defaults: defaults)
    }

    /// Call this once a PC is gone, too.
    static func updateMenu(defaults: UserDefaults = .standard) {
        let pcs = SavedPC.all(in: defaults)
        UIApplication.shared.shortcutItems = all(in: defaults).compactMap { app in
            guard let pc = pcs.first(where: { $0.accountKey == app.pc }) else { return nil }
            let sharedHost = pcs.contains { $0 != pc && $0.host.lowercased() == pc.host.lowercased() }
            return UIApplicationShortcutItem(
                type: "open", localizedTitle: app.title, localizedSubtitle: sharedHost ? pc.account : (pcs.count > 1 ? pc.host : nil),
                icon: UIApplicationShortcutIcon(systemImageName: Program.named(app.program).symbol),
                userInfo: ["pc": app.pc as NSString, "program": app.program as NSString]
            )
        }
    }

    @MainActor static func open(_ item: UIApplicationShortcutItem) {
        guard let program = item.userInfo?["program"] as? String,
              let pc = SavedPC.all(in: .standard).first(where: { $0.accountKey == item.userInfo?["pc"] as? String }) else { return }
        Task {
            do { try await Connection.shared.run(on: pc, program: program) } catch {
                // The connection can have told the user already.
                if Connection.shared.problem == nil {
                    Connection.shared.problem = .init(title: "Could not open \(item.localizedTitle)", message: error.localizedDescription)
                }
            }
        }
    }
}

/// Hears of that menu, which SwiftUI does not tell of.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        RecentApp.updateMenu()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        // One that starts Kafes comes only here.
        if let item = options.shortcutItem { RecentApp.open(item) }
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

private final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor item: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        RecentApp.open(item)
        completionHandler(true)
    }
}

/// A Windows app that gets an icon of its own on the Home Screen.
struct HomeScreenApp: Identifiable {
    let id = UUID()
    let pc: SavedPC
    let program: Program

    /// iOS rounds the corners.
    var picture: UIImage {
        let side: CGFloat = 512
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            context.cgContext.interpolationQuality = .high
            let symbol = UIImage(systemName: program.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 220))?
                .withTintColor(.black, renderingMode: .alwaysOriginal)
            guard let image = program.image ?? symbol, image.size.width > 0, image.size.height > 0 else { return }
            let scale = side * 0.62 / max(image.size.width, image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }
    }
}

/// An app cannot add icons to the Home Screen. Shortcuts can, with a little help from the user.
struct HomeScreenGuide: View {
    let app: HomeScreenApp
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var isSaved = false
    @State private var saving = false
    @State private var problem: String?
    @State private var shortcutsUnavailable = false

    var body: some View {
        let picture = app.picture
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 10) {
                        Image(uiImage: picture).resizable().frame(width: 76, height: 76)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .accessibilityHidden(true)
                        Text(app.program.title).font(.headline).textSelection(.enabled)
                        Text(app.pc.account).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section {
                    step(1, "Save the picture for the icon.") {
                        Button(isSaved ? "Saved in Photos" : saving ? "Saving…" : "Save Picture",
                               systemImage: isSaved ? "checkmark" : "square.and.arrow.down") { save(picture) }
                            .disabled(saving || isSaved)
                        if let problem { Text(problem).font(.footnote).foregroundStyle(.secondary) }
                    }
                    step(2, "Open Shortcuts. If there is no search field, tap Edit. Search for Kafes and add Open Windows App. Tap the pale word App in it, and choose \(app.program.title) on \(app.pc.host).") {
                        Button("Open Shortcuts", systemImage: "arrow.up.forward.app") {
                            if let url = URL(string: "shortcuts://create-shortcut") {
                                openURL(url) { shortcutsUnavailable = !$0 }
                            }
                        }
                        if shortcutsUnavailable {
                            Text("Open Shortcuts and tap + to create a shortcut. If Shortcuts is missing, reinstall it from the App Store.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    step(3, "Tap the name at the top and choose Add to Home Screen. Change the name to \(app.program.title). Tap Image, then Choose Photo, and pick the picture. Tap the checkmark.") {}
                } footer: {
                    Text("iOS lets only you add icons to the Home Screen. The icon connects by itself if you saved the password or stay signed in.")
                }
            }
            .navigationTitle("Add to Home Screen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
            }
        }
        .presentationDetents([.large])
    }

    private func step<Content: View>(_ number: Int, _ text: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("\(number)").font(.headline).foregroundStyle(.secondary).fixedSize().accessibilityLabel("Step \(number)")
            VStack(alignment: .leading, spacing: 10) {
                Text(text)
                content().buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    private func save(_ picture: UIImage) {
        guard !saving, !isSaved else { return }
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
                problem = "Allow Kafes to add photos in Settings → Apps → Kafes."
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges { _ = PHAssetChangeRequest.creationRequestForAsset(from: picture) }
                (isSaved, problem) = (true, nil)
            } catch { problem = error.localizedDescription }
        }
    }
}
