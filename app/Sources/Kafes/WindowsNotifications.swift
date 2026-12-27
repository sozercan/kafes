import Foundation
import UserNotifications

/// A notification of a Windows app, as Windows keeps it in its notification center.
struct WindowsNotification: Equatable {
    let id: UInt32
    /// Can be empty, as Windows does not know every app that sends one.
    var appName = ""
    var appID = ""
    var title = ""
    var body = ""

    var content: UNMutableNotificationContent {
        let titles = [title, appName].filter { !$0.isEmpty }
        let content = UNMutableNotificationContent()
        content.title = titles.first ?? "Windows"
        if titles.count == 2, titles[0] != titles[1] { content.subtitle = titles[1] }
        content.body = body
        content.sound = .default
        content.threadIdentifier = appID
        return content
    }
}

enum WindowsNotificationEvent: Equatable {
    case posted(WindowsNotification)
    /// Dismissed on the PC, or taken back by its app.
    case removed(UInt32)
    /// Windows does not let the helper see notifications.
    case denied
}

/// Shows the notifications of all Windows apps on the Mac, with a helper that Kafes runs on the
/// PC. Only for those who turned this on.
final class WindowsNotifications {
    static let timeout: TimeInterval = 60
    /// The launch takes 8000 characters with the script. Windows keeps 20 for each app.
    static let mostShown = 400

    private let folder: URL?
    private let helper: () -> Data?
    private let powerShell: PowerShell
    private let notifications: Notifications?
    private let onFailure: (String) -> Void
    /// A late result belongs only to the launch that used its file.
    private enum Helper: Equatable { case idle, started(URL), failed }
    private var status = Helper.idle
    /// Those on the Mac that are still on the PC, as far as Kafes knows.
    private var shown: Set<UInt32> = []
    private var hasReported = false

    init(
        folder: URL?, powerShell: PowerShell, notifications: Notifications?,
        helper: @escaping () -> Data? = WindowsNotifications.bundledHelper,
        onOpen: @escaping (_ appID: String) -> Void, onFailure: @escaping (String) -> Void
    ) {
        self.folder = folder
        self.powerShell = powerShell
        self.notifications = notifications
        self.helper = helper
        self.onFailure = onFailure
        notifications?.onOpen = onOpen
    }

    static func bundledHelper() -> Data? {
        Bundle.main.url(forResource: "KafesHelper", withExtension: "exe").flatMap { try? Data(contentsOf: $0) }
    }

    /// Starts the helper once per connection. Call this only while a Windows app is open: Windows
    /// signs a session out soon after its last program ends, and PowerShell must not be that one.
    func start() {
        guard status == .idle, let folder else { return }
        guard let helper = helper() else { return failed("This copy of Kafes does not include the helper.") }
        // The helper cannot say whether the oldest of too many are gone, so they do not stay.
        for id in shown.sorted().dropLast(Self.mostShown) { handle(.removed(id)) }
        let file = PowerShell.file("helper-", ".exe", in: folder)
        let script = Self.script(file: file.lastPathComponent, shown: shown)
        let asked = powerShell.send(helper, file: file, script: script, timeout: Self.timeout) { [weak self] result in
            guard let self, self.status == .started(file) else { return }
            if case let .failure(error) = result { self.failed(error.localizedDescription) }
        }
        // Do not stage another copy for every window. A reconnect can try again.
        status = .started(file)
        if !asked { report("Could not send the helper to the PC.") }
    }

    /// Once is enough: what stops the helper, such as a policy of the PC, stops the next one too.
    private func failed(_ reason: String) {
        status = .failed
        report(reason)
    }

    private func report(_ reason: String) {
        guard !hasReported else { return }
        hasReported = true
        onFailure(reason)
    }

    func handle(_ event: WindowsNotificationEvent) {
        switch event {
        case let .posted(notification):
            shown.insert(notification.id)
            notifications?.show(notification)
        case let .removed(id):
            shown.remove(id)
            notifications?.remove(windowsID: id)
        case .denied:
            // The helper keeps looking, as the user can allow it at any time.
            report("Windows does not let the helper see them. On the PC, open Settings → Privacy & security → "
                + "Notifications, and let apps and desktop apps access your notifications.")
        }
    }

    /// The helper ends with the connection. What it showed stays, as most of it is still unread.
    /// The next helper says which of those are gone.
    func connectionLost() {
        if case .started = status { status = .idle }
    }

    func close() {
        connectionLost()
        notifications?.onOpen = nil
    }

    /// Runs a copy, as the shared folder goes away with the connection. A helper that ends right
    /// away says why with its exit code.
    static func script(file: String, shown: Set<UInt32> = []) -> String {
        let ids = shown.sorted().map(String.init).joined(separator: " ")
        let arguments = ids.isEmpty ? "" : " -ArgumentList '\(ids)'"
        return PowerShell.exchange(file: file, #"""
          $bytes = New-Object byte[] $file.Length;
          $read = 0;
          while ($read -lt $bytes.Length) {
            $count = $file.Read($bytes, $read, $bytes.Length - $read);
            if ($count -eq 0) { throw 'The helper did not arrive in full.' };
            $read += $count
          };
          $session = (Get-Process -Id $PID).SessionId;
          Get-Process KafesHelper -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session |
            ForEach-Object { $_.Kill(); [void]$_.WaitForExit(5000) };
          $folder = Join-Path $env:LOCALAPPDATA 'Kafes';
          [void][IO.Directory]::CreateDirectory($folder);
          $program = Join-Path $folder 'KafesHelper.exe';
          [IO.File]::WriteAllBytes($program, $bytes);
          $helper = Start-Process $program\#(arguments) -PassThru;
          if ($helper.WaitForExit(2000)) { throw ('The helper ended with code ' + $helper.ExitCode + '.') };
        """#)
    }
}
