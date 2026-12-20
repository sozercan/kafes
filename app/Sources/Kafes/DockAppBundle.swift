import AppKit
import CryptoKit

/// A small generated app that stands for one Windows app in the Dock and the app
/// switcher. It runs the Kafes executable in Dock app mode and shows only that app's
/// windows, which it gets from the Kafes process holding the session.
///
/// Launchers live under ~/Applications/Kafes. Other Dock apps live under Application Support.
/// Both reuse their bundle across sessions so a pinned Dock icon keeps working.
struct DockAppBundle {
    /// Info.plist key that marks a Dock app bundle.
    static let markerKey = "KafesDockApp"
    static let launchableKey = "KafesLaunchable"
    static let mainBundleID = "dev.kafes.Kafes"
    static let originPathKey = "KafesOriginPath"
    static let originBundleKey = "KafesOriginBundleID"
    static let proxyArgument = "--kafes-dock"
    static let launcherPrefix = "dev.kafes.launch."

    /// Where Kafes listens for its Dock apps. A Dock app says which one it is with its
    /// bundle ID.
    static func socketPath() throws -> String {
        let folder = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        .appendingPathComponent("Kafes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("dock.sock").path
    }

    let url: URL
    let bundleID: String
    let name: String

    var document: URL { url.appendingPathComponent("Contents/Info.plist") }

    // Broker builds carry a self-contained executable for the generated
    // bundles. Hard-linking their main executable would strand its MSAL dependency.
    static var proxyExecutable: String? {
        #if KAFES_ENTRA_BROKER
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/KafesDock").path
        #else
        return Bundle.main.executablePath
        #endif
    }

    /// Where the bundles live.
    static func defaultRoot() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        .appendingPathComponent("Kafes/Apps", isDirectory: true)
    }

    /// Finds or makes the bundle for `appID` on `host`, and points it at `executable`, the
    /// self-contained Dock executable unless a test says otherwise.
    static func prepare(
        host: String,
        appID: String,
        name: String,
        launcher: Bool = false,
        root: URL? = nil,
        executable: String? = DockAppBundle.proxyExecutable,
        origin: URL? = Bundle.main.bundleURL
    ) throws -> DockAppBundle {
        let (folder, id) = try location(host: host, appID: appID, root: root)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)

        // Keep the name an existing bundle was given, so the Dock entry stays the same.
        let existing = try fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "app" }
        let url = existing ?? folder.appendingPathComponent("\(fileName(name)).app", isDirectory: true)
        let bundle = DockAppBundle(
            url: url,
            bundleID: (launcher ? launcherPrefix : "dev.kafes.app.") + id,
            name: url.deletingPathExtension().lastPathComponent
        )
        let launchable = ProgramLaunchers.programsByAppID[appID.lowercased()] != nil
        try bundle.write(executable: executable, origin: origin, launchable: launchable)
        return bundle
    }

    private static func location(host: String, appID: String, root: URL?) throws -> (URL, String) {
        let digest = SHA256.hash(data: Data("\(host.lowercased())\n\(appID.lowercased())".utf8))
        let id = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        let folder = try (root ?? defaultRoot())
            .appendingPathComponent(fileName(host), isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        return (folder, id)
    }

    /// A pin made before we recognized the Windows app ID points at this bundle.
    /// Keep its original path, name and bundle ID, including localized names.
    static func existingProxy(host: String, appID: String, root: URL? = nil) -> DockAppBundle? {
        guard let (folder, id) = try? location(host: host, appID: appID, root: root),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
              let url = files.first(where: { $0.pathExtension == "app" }),
              let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              info[markerKey] as? Bool == true, info["CFBundleExecutable"] as? String == "Kafes",
              let bundleID = info["CFBundleIdentifier"] as? String, bundleID == "dev.kafes.app." + id
        else { return nil }
        return DockAppBundle(url: url, bundleID: bundleID, name: url.deletingPathExtension().lastPathComponent)
    }

    /// Older launchers have no origin. Only fall back to Kafes's own ID, never
    /// another application that happens to share a recorded identifier.
    static func mainApplication(
        info: [String: Any],
        running: [(id: String, url: URL)] = NSWorkspace.shared.runningApplications
            .compactMap { app in
                guard let id = app.bundleIdentifier, let url = app.bundleURL else { return nil }
                return (id, url)
            },
        lookup: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    ) -> (url: URL, running: Bool)? {
        let origin = (info[originPathKey] as? String).flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        }
        let id = (info[originBundleKey] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? mainBundleID
        if let origin, isMainApplication(origin, id: id) {
            let active = running.contains { $0.id == id && $0.url.resolvingSymlinksInPath() == origin.resolvingSymlinksInPath() }
            return (origin, active)
        }
        if let candidate = running.first(where: { $0.id == id && isMainApplication($0.url, id: id) }) {
            return (candidate.url, true)
        }
        if let candidate = lookup(id), isMainApplication(candidate, id: id) { return (candidate, false) }
        return nil
    }

    private static func isMainApplication(_ url: URL, id: String) -> Bool {
        guard let bundle = Bundle(url: url) else { return false }
        return bundle.bundleIdentifier == id && bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == "Kafes"
    }

    /// A display name for a Windows app, from its window title and application ID.
    /// "Untitled - Notepad" gives "Notepad"; "C:\...\mspaint.exe" gives "Mspaint".
    static func displayName(title: String, appID: String) -> String {
        let invisible = CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{200E}\u{200F}\u{FEFF}")
        let clean = { (text: String) in
            String(text.unicodeScalars.filter { !invisible.contains($0) })
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let title = clean(title)
        if let last = title.components(separatedBy: " - ").last.map(clean), title.contains(" - "), !last.isEmpty {
            return last
        }
        let lastPart = clean(appID).split(whereSeparator: { "\\/|!".contains($0) }).last.map(String.init) ?? ""
        if lastPart.lowercased().hasSuffix(".exe") {
            let stem = String(lastPart.dropLast(4))
            if !stem.isEmpty {
                return stem.prefix(1).uppercased() + stem.dropFirst()
            }
        }
        if !title.isEmpty, title.count <= 40 {
            return title
        }
        return lastPart.isEmpty ? "Windows App" : lastPart
    }

    private static func fileName(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "/:\\").inverted
        let cleaned = String(text.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        return cleaned.isEmpty ? "Windows App" : String(cleaned.prefix(64))
    }

    func refreshPin(executable: String?) throws {
        try write(executable: executable, origin: Bundle.main.bundleURL, launchable: true)
    }

    private func write(executable source: String?, origin: URL?, launchable: Bool) throws {
        let fileManager = FileManager.default
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try fileManager.createDirectory(at: macOS, withIntermediateDirectories: true)

        var info: [String: Any] = [
            "CFBundleExecutable": "Kafes",
            "CFBundleIdentifier": bundleID,
            "CFBundleName": name,
            "CFBundleDisplayName": name,
            "CFBundlePackageType": "APPL",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "13.0",
            "NSHighResolutionCapable": true,
            "NSPrincipalClass": "NSApplication",
            Self.markerKey: true,
        ]
        if launchable { info[Self.launchableKey] = true }
        if let origin, let bundle = Bundle(url: origin), let id = bundle.bundleIdentifier,
           bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == "Kafes" {
            info[Self.originPathKey] = origin.path
            info[Self.originBundleKey] = id
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        let plistURL = document
        if (try? Data(contentsOf: plistURL)) != plist {
            try plist.write(to: plistURL, options: .atomic)
        }

        // A hard link to the Dock executable: no copy, and it is the same signed code.
        // Relinked when Kafes is rebuilt or moved, so the two sides always match.
        guard let source, let sourceID = Self.fileID(source) else { return }
        let target = macOS.appendingPathComponent("Kafes").path
        if Self.fileID(target) != sourceID {
            try? fileManager.removeItem(atPath: target)
            do {
                try fileManager.linkItem(atPath: source, toPath: target)
            } catch {
                // Different volumes cannot share a file.
                try fileManager.copyItem(atPath: source, toPath: target)
            }
        }
    }

    /// The device and inode of a file, which hard links share.
    private static func fileID(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return "\(info.st_dev):\(info.st_ino)"
    }

    /// Windows artwork can fill the bitmap edge to edge. Leave the same transparent
    /// margin as a Mac app icon, both while running and on a saved Dock tile.
    static func icon(width: Int, height: Int, rgba: Data) -> NSImage? {
        guard let image = WindowManager.image(width: width, height: height, rgba: rgba, scale: 1) else { return nil }
        return NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
            let scale = 0.8 * min(rect.width / image.size.width, rect.height / image.size.height)
            let width = image.size.width * scale
            let height = image.size.height * scale
            image.draw(in: CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
            return true
        }
    }

    /// Shows `image` as the bundle's icon in Finder and in the Dock while it is not running.
    func setIcon(_ image: NSImage) {
        NSWorkspace.shared.setIcon(image, forFile: url.path, options: [])
    }
}
