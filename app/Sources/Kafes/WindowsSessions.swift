import Foundation

/// What Windows says about the user's sessions on the PC. It keeps one for the apps and one for
/// the desktop, and disconnecting signs out of neither. What still runs in the other one can keep
/// a program, such as Microsoft Edge, from opening here.
struct WindowsSessions: Equatable {
    /// The numbers of the others.
    var others: Set<UInt32>
    /// Only the session that the user signed in to first gets notifications. The next one gets
    /// none even after the first is gone.
    var getsNotifications: Bool

    static let timeout: TimeInterval = 60
    private static let accepted = "OK", quiet = "quiet"
    typealias Completion = (Result<WindowsSessions, Error>) -> Void

    init(answer: Data) throws {
        let text = String(decoding: answer, as: UTF8.self)
        var words = text.split(separator: " ").map(String.init)[...]
        guard words.popFirst() == Self.accepted else { throw SessionError(message: text) }
        getsNotifications = words.first != Self.quiet
        if !getsNotifications { words.removeFirst() }
        others = Set(words.compactMap { UInt32($0) })
        guard others.count == words.count else { throw SessionError(message: text) }
    }

    /// Call this only while a Windows app is open: Windows signs a session out soon after its last
    /// program ends, and PowerShell must not be that one. Returns whether Kafes could ask for it.
    static func look(folder: URL, with powerShell: PowerShell, completion: @escaping Completion) -> Bool {
        run("", folder: folder, with: powerShell, completion: completion)
    }

    /// Signs out of those of `sessions` that are still there, and gives what is left.
    static func signOut(
        of sessions: Set<UInt32>, folder: URL, with powerShell: PowerShell, completion: @escaping Completion
    ) -> Bool {
        let ids = sessions.sorted().map(String.init).joined(separator: ",")
        return run("""
        $others = @(foreach ($id in $others) { if ($id -in \(ids)) { \(logoff("$id")) } else { $id } });
        """, folder: folder, with: powerShell, completion: completion)
    }

    /// Signs out of the connected session, which ends the connection. Only a failure gets an answer.
    static func signOutHere(folder: URL, with powerShell: PowerShell, completion: @escaping Completion) -> Bool {
        run(logoff("$session"), folder: folder, with: powerShell, completion: completion)
    }

    private static func logoff(_ session: String) -> String {
        "logoff \(session) 2>&1 | Out-Null; "
            + "if ($LASTEXITCODE) { throw ('Windows answered with error ' + $LASTEXITCODE + '.') };"
    }

    private static func run(
        _ action: String, folder: URL, with powerShell: PowerShell, completion: @escaping Completion
    ) -> Bool {
        let file = PowerShell.file("sessions-", ".txt", in: folder)
        return powerShell.run(script(action, writingTo: file.lastPathComponent), file: file,
                              limit: 1 << 12, timeout: timeout) { result in
            completion(Result { try WindowsSessions(answer: result.get()) })
        }
    }

    /// Every session with a user has a `sihost.exe`, which runs as that user. Windows does not
    /// tell whose the ones of other people are, except to administrators. The error is
    /// WPN_E_PLATFORM_UNAVAILABLE, and a new session may need a moment to get over it.
    private static func script(_ action: String, writingTo file: String) -> String {
        #"""
        $ErrorActionPreference = 'Stop';
        try {
          $session = (Get-Process -Id $PID).SessionId;
          $user = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value;
          $others = @(Get-CimInstance Win32_Process -Filter 'Name=''sihost.exe''' |
            Where-Object { $_.SessionId -ne $session -and (Invoke-CimMethod $_ -MethodName GetOwnerSid).Sid -eq $user } |
            ForEach-Object { $_.SessionId } | Sort-Object -Unique);
          \#(action)
          $answer = @('\#(accepted)');
          $sender = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe';
          for ($try = 1; $try -le 5; $try++) {
            try {
              $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime];
              $null = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($sender);
              break
            } catch {
              if ($_.Exception.GetBaseException().HResult -ne 0x803E0105) { break };
              if ($try -eq 5) { $answer += '\#(quiet)' } else { Start-Sleep 1 }
            } };
          $answer = ($answer + $others) -join ' '
        } catch { $answer = $_.Exception.Message };
        [IO.File]::WriteAllBytes('\\tsclient\Kafes\\#(file)', [Text.Encoding]::UTF8.GetBytes($answer))
        """#.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    }
}
