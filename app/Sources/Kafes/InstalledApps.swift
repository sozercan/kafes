import AppKit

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
    var choice: StartMenuShortcuts.Choice { .init(program: program, name: name) }

    /// Programs without an ID of their own go by their path, which starts them as well.
    static func program(forAppID id: String) -> String {
        if let builtIn = ProgramLaunchers.programsByAppID[id.lowercased()] { return builtIn }
        let isPath = id.hasPrefix(#"\\"#) || id.dropFirst().hasPrefix(#":\"#)
        return isPath ? id : folder + id
    }

    /// Whether RemoteApp can start the app by its ID, such as "MSTeams_8wekyb3d8bbwe!MSTeams".
    static func isPackaged(_ id: String) -> Bool { id.contains("!") }

    static func id(ofProgram program: String) -> String? {
        guard program.count > folder.count, program.lowercased().hasPrefix(folder.lowercased()) else { return nil }
        return String(program.dropFirst(folder.count))
    }

    /// The icons by program, in lowercase, at the size of a menu.
    static func icons(of apps: [InstalledApp]) -> [String: NSImage] {
        Dictionary(apps.compactMap { app in
            guard let image = app.icon.flatMap(NSImage.init(data:)) else { return nil }
            image.size = NSSize(width: 16, height: 16)
            return (app.program.lowercased(), image)
        }, uniquingKeysWith: { first, _ in first })
    }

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

/// The apps with open windows, whether or not they have a Dock icon.
struct RunningApps {
    private var windows: [UInt32: (info: RemoteWindowInfo, appID: String)] = [:]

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
        // Windows lists what is still open once the connection is back.
        case .interrupted(true): windows.removeAll()
        default: break
        }
    }
}

/// The apps installed on the connected PC. Windows writes the list to the folder that Kafes
/// shares for opened files. The last list stays available until then, and where that fails.
final class InstalledApps: ObservableObject {
    // Windows echoes this in the launch result.
    static let program = "powershell.exe"
    static let timeout: TimeInterval = 60
    private static let filePrefix = "installed-apps-"
    private static let sizeLimit = 1 << 22

    @Published private(set) var apps: [InstalledApp] { didSet { icons = InstalledApp.icons(of: apps) } }
    private(set) var icons: [String: NSImage]
    var onChange: (() -> Void)?
    private let settings: ConnectionSettings
    private let defaults: UserDefaults
    private var requested = false
    /// Launches of `program` without a result yet, and whether they are for the list. Windows
    /// answers in the order of the launches.
    private var launches: [Bool] = []
    private var timer: Timer?

    init(for settings: ConnectionSettings, defaults: UserDefaults = .standard) {
        self.settings = settings
        self.defaults = defaults
        let saved = settings.insecure ? nil : defaults.data(forKey: Self.key(for: settings))
        let apps = saved.flatMap { try? PropertyListDecoder().decode([InstalledApp].self, from: $0) } ?? []
        self.apps = apps
        icons = InstalledApp.icons(of: apps)
    }

    deinit { timer?.invalidate() }

    private static func key(for settings: ConnectionSettings) -> String {
        StartMenuShortcuts.key("installedApps", for: settings)
    }

    /// Reads the list once per connection. Call this only while a Windows app is open: Windows
    /// signs a session out soon after its last program ends, and PowerShell must not be that one.
    func refresh(launch: (_ program: String, _ arguments: String) -> Bool) {
        guard !requested, !settings.insecure, let folder = settings.openedFiles else { return }
        // A list can arrive after Kafes stopped waiting for it.
        let old = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        old.filter { Self.isList($0.lastPathComponent) }.forEach { unlink($0.path) }

        let file = folder.appendingPathComponent("\(Self.filePrefix)\(UUID().uuidString).json")
        guard launch(Self.program, Self.arguments(writingTo: file.lastPathComponent)) else { return }
        requested = true
        launches.append(true)
        let deadline = Date() + Self.timeout
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            guard self.read(file) || Date() > deadline else { return }
            timer.invalidate()
            unlink(file.path)
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Windows apps can save files of their own in the folder.
    private static func isList(_ name: String) -> Bool {
        name.hasPrefix(filePrefix) && name.hasSuffix(".json")
            && UUID(uuidString: String(name.dropFirst(filePrefix.count).dropLast(5))) != nil
    }

    /// PowerShell opens a console window for a moment before it hides it.
    func isConsole(appID: String) -> Bool {
        let id = appID.lowercased()
        return timer?.isValid == true
            && (id == "microsoft.windowsterminal_8wekyb3d8bbwe!app" || id.hasSuffix("\\" + Self.program))
    }

    /// Store apps come with their icon in several sizes: 32 pixels fill a menu on a Retina display.
    /// Others have it in the program. Drive redirection takes long to open a file and for every
    /// write, so this opens it while it reads the icons, and then writes once. If the PC does not
    /// allow any of that, it sends the names alone.
    static func arguments(writingTo file: String) -> String {
        let script = #"""
        $ErrorActionPreference = 'Stop'; $file = '\\tsclient\Kafes\\#(file)';
        try {
          Add-Type -AssemblyName System.Drawing;
          $items = (New-Object -ComObject Shell.Application).NameSpace('shell:AppsFolder').Items();
          if (-not $items.Count) { throw 'No apps' };
          $open = [PowerShell]::Create().AddScript({ [IO.File]::Create($args[0], 1) }).AddArgument($file);
          $opening = $open.BeginInvoke();
          $apps = @(foreach ($app in $items) {
            $icon = $null;
            try {
              $program = switch ($app.Path) {
                'Microsoft.Windows.Explorer' { $env:windir + '\explorer.exe' }
                'Microsoft.Windows.ControlPanel' { $env:windir + '\system32\control.exe' }
                default { $app.ExtendedProperty('System.Link.TargetParsingPath') } };
              if (-not $program) {
                $logo = Join-Path $app.ExtendedProperty('System.AppUserModel.PackageInstallPath') $app.ExtendedProperty('System.Tile.SmallLogoPath');
                foreach ($kind in 'targetsize-32_altform-unplated.', 'altform-unplated_targetsize-32.',
                    'targetsize-48_altform-unplated.', 'altform-unplated_targetsize-48.',
                    'targetsize-24_altform-unplated.', 'scale-200.', 'scale-100.', '') {
                  $path = [IO.Path]::ChangeExtension($logo, $kind + 'png');
                  if ([IO.File]::Exists($path)) { $icon = [Convert]::ToBase64String([IO.File]::ReadAllBytes($path)); break } }
              } elseif (([IO.DriveInfo]$program).DriveType -eq 'Fixed') {
                $png = New-Object IO.MemoryStream;
                [Drawing.Icon]::ExtractAssociatedIcon($program).ToBitmap().Save($png, [Drawing.Imaging.ImageFormat]::Png);
                $icon = [Convert]::ToBase64String($png.ToArray()) }
            } catch {};
            @{ Name = $app.Name; AppID = $app.Path; Icon = $icon } });
          $json = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Compress $apps));
          if ($json.Length -gt \#(sizeLimit)) { throw 'Too large' };
          $stream = $open.EndInvoke($opening)[0]; $stream.Write($json, 0, $json.Length); $stream.Close()
        } catch {
          try { if (-not $stream) { $stream = $open.EndInvoke($opening)[0] }; $stream.Close() } catch {};
          ConvertTo-Json -Compress @(Get-StartApps | Select-Object Name, AppID) | Set-Content -Encoding UTF8 -LiteralPath $file }
        """#.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        return "-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -Command \"\(script)\""
    }

    /// The user can start PowerShell as well.
    func userLaunched(_ program: String) {
        if program == Self.program { launches.append(false) }
    }

    /// Windows does not answer launches from before.
    func connectionLost() { launches.removeAll() }

    /// Whether this was the answer to the request above, which the user did not make.
    func completed(_ program: String, failure: String?) -> Bool {
        guard program == Self.program, !launches.isEmpty, launches.removeFirst() else { return false }
        if let failure {
            NSLog("Kafes: could not list the installed apps: %@", failure)
            timer?.invalidate()
        }
        return true
    }

    /// Whether Windows is done with the file.
    private func read(_ file: URL) -> Bool {
        guard !OpenedFiles.isBeingWritten(file) else { return false }
        // The PC can replace or grow the file at any time, so check and limit what is really read.
        let descriptor = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return errno != ENOENT }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return true }
        do {
            // PowerShell creates the file before it writes.
            guard let data = try handle.read(upToCount: Self.sizeLimit + 1), !data.isEmpty else { return false }
            guard data.count <= Self.sizeLimit else { return true }
            let list = try InstalledApp.list(from: data)
            guard !list.isEmpty, list != apps else { return true }
            apps = list
            defaults.set(try PropertyListEncoder().encode(list), forKey: Self.key(for: settings))
            onChange?()
        } catch {
            NSLog("Kafes: could not read the installed apps: %@", error.localizedDescription)
        }
        return true
    }
}
