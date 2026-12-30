#if os(macOS)
import AppKit
#else
import Combine
import Foundation
#endif

/// RemoteApp accepts a path with arguments or a packaged app ID. For other IDs
/// (Word, for example) it stalls the launch queue. Explorer can open those.
enum WindowsLaunch: Equatable {
    case executable(String, arguments: String = "")
    case appID(String)

    /// Explorer's Copy as path includes quotes. Accept one program, never multiple lines.
    static func typedProgram(_ input: String) -> String? {
        var program = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if program.count >= 2, program.first == "\"", program.last == "\"" {
            program = program.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !program.isEmpty, !program.contains("\0"), !program.contains(where: \.isNewline) else { return nil }
        return program
    }

    init(_ program: String, arguments: String = "") {
        guard let id = InstalledApp.id(ofProgram: program) else {
            self = .executable(program, arguments: arguments)
            return
        }
        // Quote spaces and commas without letting the ID end the argument early.
        self = InstalledApp.isPackaged(id) ? .appID(id)
            : .executable("explorer.exe", arguments: "\"" + program.replacingOccurrences(of: "\"", with: "") + "\"")
    }

    /// Windows echoes only this field when it answers a launch.
    var program: String {
        switch self { case let .executable(name, _), let .appID(name): return name }
    }
}

/// An app in the Start menu of a Windows account.
struct InstalledApp: Codable, Equatable {
    let name: String
    let id: String
    /// A PNG, where Windows has one.
    var icon: Data?

    private enum CodingKeys: String, CodingKey { case name = "Name", id = "AppID", icon = "Icon" }

    /// Windows' own notation for an app it starts by ID instead of by path. The path of a Store
    /// app changes with every update.
    private static let folder = #"shell:AppsFolder\"#

    var program: String { Self.program(forAppID: id) }
    #if os(macOS)
    var choice: StartMenuShortcuts.Choice { .init(program: program, name: name) }
    #endif

    /// Programs that Kafes offers by itself, by the ID that Windows has for them.
    static let builtInPrograms = [
        "microsoft.windows.explorer": "explorer.exe",
        "microsoft.windowscalculator_8wekyb3d8bbwe!app": "calc.exe",
        "microsoft.windowsnotepad_8wekyb3d8bbwe!app": "notepad.exe",
        "microsoft.paint_8wekyb3d8bbwe!app": "mspaint.exe",
    ]

    /// Programs without an ID of their own go by their path, which starts them as well.
    static func program(forAppID id: String) -> String {
        if let builtIn = builtInPrograms[id.lowercased()] { return builtIn }
        let isPath = id.hasPrefix(#"\\"#) || id.dropFirst().hasPrefix(#":\"#)
        return isPath ? id : folder + id
    }

    /// Whether RemoteApp can start the app by its ID, such as "MSTeams_8wekyb3d8bbwe!MSTeams".
    static func isPackaged(_ id: String) -> Bool { id.contains("!") }

    static func id(ofProgram program: String) -> String? {
        if program.count > folder.count, program.lowercased().hasPrefix(folder.lowercased()) {
            return String(program.dropFirst(folder.count))
        }
        #if os(iOS)
        // The iOS launcher also accepts a bare package ID typed by the user.
        if program.contains("_"), isPackaged(program), !program.contains(where: { "\\/ ".contains($0) }) { return program }
        #endif
        return nil
    }

    #if os(macOS)
    /// The icons by program, in lowercase, at the size of a menu.
    static func icons(of apps: [InstalledApp]) -> [String: NSImage] {
        Dictionary(apps.compactMap { app in
            guard let image = app.icon.flatMap(NSImage.init(data:)) else { return nil }
            image.size = NSSize(width: 16, height: 16)
            return (app.program.lowercased(), image)
        }, uniquingKeysWith: { first, _ in first })
    }
    #endif

    /// Whether this is a PNG of a sensible size. A small file can hold a huge picture.
    private static func isIcon(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(24))
        guard data.count <= 1 << 15, bytes.count == 24,
              bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else { return false }
        return [16, 20].allSatisfy { start in
            (1...256).contains(bytes[start..<start + 4].reduce(0) { $0 << 8 | Int($1) })
        }
    }

    /// Reads what PowerShell wrote. The PC chooses the contents, so take only what a menu can show.
    static func list(from data: Data) throws -> [InstalledApp] {
        let byteOrderMark = Data([0xEF, 0xBB, 0xBF])
        let json = data.starts(with: byteOrderMark) ? data.dropFirst(byteOrderMark.count) : data
        var seen = Set<String>()
        return try JSONDecoder().decode([InstalledApp].self, from: Data(json)).prefix(2000).filter { app in
            let isText = [app.name, app.id].allSatisfy { text in
                !text.trimmingCharacters(in: .whitespaces).isEmpty && text.utf16.count <= 260
                    && text.rangeOfCharacter(from: .controlCharacters) == nil
            }
            // Start also lists links to websites.
            return isText && !app.id.contains("://") && seen.insert(app.id.lowercased()).inserted
        }.map { app in
            var app = app
            if let icon = app.icon, !isIcon(icon) { app.icon = nil }
            return app
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

#if os(macOS)
/// The apps with open windows, whether or not they have a Dock icon.
struct RunningApps {
    private var windows: [UInt32: (info: RemoteWindowInfo, appID: String)] = [:]
    private var stacking: [UInt32] = []

    /// The window of an app to show when the user asks for the app: the one in front.
    func window(ofAppID appID: String) -> RemoteWindowInfo? {
        // Windows does not know every app that sends a notification, nor does Kafes every window's.
        guard !appID.isEmpty else { return nil }
        let open = windows.values.filter { $0.info.keepsDockAppOpen && $0.appID.lowercased() == appID.lowercased() }.map(\.info)
        let visible = open.filter { !$0.isMinimized }
        let shown = stacking.lazy.compactMap { id in visible.first { $0.id == id } }.first
        // Window updates can arrive before their stacking order.
        return shown ?? (visible.isEmpty ? open : visible).max { $0.id < $1.id }
    }

    /// One whose app Windows named before, so that it answers the same question again.
    var answeredWindow: UInt32? { windows.first { !$0.value.appID.isEmpty }?.key }

    var apps: [(appID: String, name: String)] {
        var seen = Set<String>()
        return windows.sorted { $0.key < $1.key }.map(\.value)
            .filter { $0.info.keepsDockAppOpen && !$0.appID.isEmpty && seen.insert($0.appID.lowercased()).inserted }
            .map { ($0.appID, DockAppBundle.displayName(title: $0.info.title, appID: $0.appID)) }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    mutating func handle(_ event: WindowEvent, requestApplicationID: (UInt32) -> Void) {
        switch event {
        case let .windowUpserted(info):
            if windows[info.id] != nil {
                windows[info.id]?.info = info
            } else if !info.isTransient, info.keepsDockAppOpen {
                // Even one with an owner: some programs hide their main window.
                windows[info.id] = (info, "")
                requestApplicationID(info.id)
            }
        case let .applicationID(id, appID):
            windows[id]?.appID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        case let .windowDeleted(id): windows[id] = nil
        case let .zOrder(ids): stacking = ids
        // Windows lists what is still open once the connection is back.
        case .interrupted(true): windows.removeAll()
        default: break
        }
    }
}

#endif

/// The apps installed on the connected PC. Windows writes the list to the folder that Kafes
/// shares for opened files. The last list stays available until then, and where that fails.
final class InstalledApps: ObservableObject {
    static let timeout: TimeInterval = 60
    private static let sizeLimit = 1 << 22

    #if os(macOS)
    /// Start keeps the last list it displayed. Share its icons with the editor, and
    /// avoid decoding them altogether for connections that never open either one.
    final class Snapshot: Equatable {
        let apps: [InstalledApp]
        @MainActor private(set) lazy var icons = InstalledApp.icons(of: apps)
        @MainActor private lazy var namesByProgram = Dictionary(
            apps.lazy.map { ($0.program.lowercased(), $0.name) }, uniquingKeysWith: { first, _ in first }
        )

        init(_ apps: [InstalledApp]) { self.apps = apps }
        static func == (lhs: Snapshot, rhs: Snapshot) -> Bool { lhs.apps == rhs.apps }

        @MainActor func choice(appID: String, name: String) -> StartMenuShortcuts.Choice? {
            let program = InstalledApp.program(forAppID: appID)
            let installedName = namesByProgram[program.lowercased()]
            // An app can make up an ID for its windows that Windows does not know how to start.
            // A packaged app cannot, and may be newer than the list.
            if installedName == nil, let id = InstalledApp.id(ofProgram: program), !InstalledApp.isPackaged(id),
               !apps.isEmpty { return nil }
            return .init(program: program, name: installedName ?? name)
        }
    }

    @Published private(set) var apps: [InstalledApp] { didSet { snapshot = Snapshot(apps) } }
    private(set) var snapshot: Snapshot
    @MainActor var icons: [String: NSImage] { snapshot.icons }
    #else
    @Published private(set) var apps: [InstalledApp]
    #endif
    var onChange: (() -> Void)?
    private let defaults: UserDefaults
    private let pc: SavedPC?
    private let folder: URL?
    private enum Request { case idle, pending, answered }
    private var request = Request.idle
    var answered: Bool { request == .answered }

    init(for settings: ConnectionSettings, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        pc = settings.persistentPC
        folder = settings.openedFiles
        let apps = pc.map { Self.saved(for: $0, defaults: defaults) } ?? []
        self.apps = apps
        #if os(macOS)
        snapshot = Snapshot(apps)
        #endif
    }

    static func saved(for pc: SavedPC, defaults: UserDefaults = .standard) -> [InstalledApp] {
        guard let data = defaults.data(forKey: pc.preferenceKey("installedApps")) else { return [] }
        return (try? PropertyListDecoder().decode([InstalledApp].self, from: data)) ?? []
    }

    /// Reads the list once per connection. Call this only while a Windows app is open: Windows
    /// signs a session out soon after its last program ends, and PowerShell must not be that one.
    @MainActor
    func refresh(with powerShell: PowerShell) {
        guard request == .idle, let pc, let folder else { return }
        // A list can arrive after Kafes stopped waiting for it, which this removes.
        let file = PowerShell.file("installed-apps-", ".json", in: folder)
        let started = powerShell.run(Self.script(writingTo: file.lastPathComponent), file: file,
                                     limit: Self.sizeLimit, timeout: Self.timeout) { [weak self] result in
            do { try self?.take(result.get(), for: pc) }
            catch { NSLog("Kafes: could not list the installed apps: %@", error.localizedDescription) }
        }
        if started { request = .pending }
    }

    /// Windows may never have got the request. A late answer to it still counts.
    func connectionLost() {
        if !answered { request = .idle }
    }

    private func take(_ data: Data, for pc: SavedPC) throws {
        let list = try InstalledApp.list(from: data)
        request = .answered
        guard !list.isEmpty, list != apps else { return }
        apps = list
        defaults.set(try PropertyListEncoder().encode(list), forKey: pc.preferenceKey("installedApps"))
        onChange?()
    }

    #if os(macOS)
    private static let isLarge = false
    #else
    /// iOS shows them as large as those of its own apps.
    private static let isLarge = true
    #endif

    /// Store apps come with their icon in several sizes: 32 pixels fill a menu on a Retina display.
    /// Others have it in the program. Drive redirection takes long to open a file and for every
    /// write, so this opens it while it reads the icons, and then writes once. If the PC does not
    /// allow any of that, it sends the names alone.
    static func script(writingTo file: String, isLarge: Bool = isLarge) -> String {
        // Windows has most icons with 256 pixels, but .NET gets only 32 of them from a program.
        // Without its own type, as where the PC allows no such code, the small ones have to do.
        let prepare = isLarge ? #"""
          $side = 96; $icons = $null; $handles = New-Object IntPtr[] 1; $ids = New-Object int[] 1;
          try { $icons = Add-Type -PassThru -Namespace Kafes -Name Icons -MemberDefinition ('[DllImport(Quser32.dllQ, CharSet = CharSet.Unicode)]
            public static extern int PrivateExtractIcons(string file, int index, int width, int height, IntPtr[] icons, int[] ids, int count, int flags);').Replace('Q', [string][char]34) } catch {};
        """# : ""
        let sizes = isLarge ? "'targetsize-256_altform-unplated.', 'altform-unplated_targetsize-256.', 'targetsize-96_altform-unplated.', 'scale-400.', " : ""
        let shrink = isLarge ? #"""
                  if ($path) { $image = [Drawing.Image]::FromFile($path);
                    if ($image.Width -gt $side) { $png = New-Object IO.MemoryStream;
                      (New-Object Drawing.Bitmap($image, $side, $side)).Save($png, [Drawing.Imaging.ImageFormat]::Png);
                      $icon = [Convert]::ToBase64String($png.ToArray()) }; $image.Dispose() }
        """# : ""
        let large = isLarge ? #"""
                $bitmap = $null; $handles[0] = [IntPtr]::Zero;
                if ($icons -and $icons::PrivateExtractIcons($program, 0, $side, $side, $handles, $ids, 1, 0) -gt 0 -and $handles[0] -ne [IntPtr]::Zero) {
                  $bitmap = [Drawing.Icon]::FromHandle($handles[0]).ToBitmap() } else { $bitmap = [Drawing.Icon]::ExtractAssociatedIcon($program).ToBitmap() };
        """# : #"""
                $bitmap = [Drawing.Icon]::ExtractAssociatedIcon($program).ToBitmap();
        """#
        return PowerShell.command(#"""
        $ErrorActionPreference = 'Stop'; $file = '\\tsclient\Kafes\\#(file)';
        try {
          Add-Type -AssemblyName System.Drawing;
          $items = (New-Object -ComObject Shell.Application).NameSpace('shell:AppsFolder').Items();
          if (-not $items.Count) { throw 'No apps' };
          $open = [PowerShell]::Create().AddScript({ [IO.File]::Create($args[0], 1) }).AddArgument($file);
          $opening = $open.BeginInvoke();
          \#(prepare)
          $apps = @(foreach ($app in $items) {
            $icon = $null;
            try {
              $program = switch ($app.Path) {
                'Microsoft.Windows.Explorer' { $env:windir + '\explorer.exe' }
                'Microsoft.Windows.ControlPanel' { $env:windir + '\system32\control.exe' }
                default { $app.ExtendedProperty('System.Link.TargetParsingPath') } };
              if (-not $program) {
                $logo = Join-Path $app.ExtendedProperty('System.AppUserModel.PackageInstallPath') $app.ExtendedProperty('System.Tile.SmallLogoPath');
                $path = $null; foreach ($kind in \#(sizes)'targetsize-32_altform-unplated.', 'altform-unplated_targetsize-32.',
                    'targetsize-48_altform-unplated.', 'altform-unplated_targetsize-48.',
                    'targetsize-24_altform-unplated.', 'scale-200.', 'scale-100.', '') {
                  $path = [IO.Path]::ChangeExtension($logo, $kind + 'png');
                  if ([IO.File]::Exists($path)) { $icon = [Convert]::ToBase64String([IO.File]::ReadAllBytes($path)); break }; $path = $null }
                \#(shrink)
              } elseif (([IO.DriveInfo]$program).DriveType -eq 'Fixed') {
                $png = New-Object IO.MemoryStream;
                \#(large)
                $bitmap.Save($png, [Drawing.Imaging.ImageFormat]::Png);
                $icon = [Convert]::ToBase64String($png.ToArray()) }
            } catch {};
            @{ Name = $app.Name; AppID = $app.Path; Icon = $icon } });
          $json = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress $apps));
          if ($json.Length -gt \#(sizeLimit)) { throw 'Too large' };
          $stream = $open.EndInvoke($opening)[0]; $stream.Write($json, 0, $json.Length); $stream.Close()
        } catch {
          try { if (-not $stream) { $stream = $open.EndInvoke($opening)[0] }; $stream.Close() } catch {};
          ConvertTo-Json -Compress @(Get-StartApps | Select-Object Name, AppID) | Set-Content -Encoding UTF8 -LiteralPath $file }
        """#)
    }
}
