import Foundation

/// Puts Mac files dropped on a window on the Windows clipboard, for its program to paste.
/// Windows takes no paths over the clipboard channel, and few programs paste anything else.
enum DroppedFiles {
    static let timeout: TimeInterval = 30
    private static let accepted = "OK"

    /// Which of `urls` a window can take. All or nothing, as OpenedFiles takes no folders.
    static func accepted(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.allSatisfy { $0.isFileURL && !$0.hasDirectoryPath }
    }

    /// `paths` are as Windows sees them. Returns whether Kafes could ask for it.
    static func copy(
        _ paths: [String], folder: URL, with powerShell: PowerShell, completion: @escaping (Result<Void, Error>) -> Void
    ) -> Bool {
        let file = PowerShell.file("dropped-files-", ".txt", in: folder)
        // No path can hold a line break.
        let request = Data(paths.map { $0 + "\r\n" }.joined().utf8)
        return powerShell.run(script(file: file.lastPathComponent), file: file, request: request,
                              limit: 1 << 12, timeout: timeout) { result in
            completion(result.flatMap { answer in
                let text = String(decoding: answer, as: UTF8.self)
                return text == accepted ? .success(()) : .failure(SessionError(message: text))
            })
        }
    }

    /// The names stay out of the command, so none can end up as a part of it. Drive redirection
    /// takes long to open a file, so this reads the request and answers in one go.
    static func script(file: String) -> String {
        #"""
        $ErrorActionPreference = 'Stop';
        $file = [IO.File]::Open('\\tsclient\Kafes\\#(file)', 'Open', 'ReadWrite');
        try {
          Add-Type -AssemblyName System.Windows.Forms;
          $reader = New-Object IO.StreamReader $file;
          $paths = New-Object Collections.Specialized.StringCollection;
          while ($path = $reader.ReadLine()) { [void]$paths.Add($path) };
          [Windows.Forms.Clipboard]::SetFileDropList($paths);
          $answer = '\#(accepted)'
        } catch { $answer = $_.Exception.Message };
        $answer = [Text.Encoding]::UTF8.GetBytes($answer);
        $file.SetLength(0); $file.Write($answer, 0, $answer.Length); $file.Close()
        """#.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    }
}
