import Foundation

/// Puts Mac files dropped on a window on the Windows clipboard, for its program to paste.
/// Windows takes no paths over the clipboard channel, and few programs paste anything else.
enum DroppedFiles {
    static let timeout: TimeInterval = 30

    /// Which of `urls` a window can take. All or nothing, as OpenedFiles takes no folders.
    static func accepted(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.allSatisfy { $0.isFileURL && !$0.hasDirectoryPath }
    }

    /// `paths` are as Windows sees them. Returns whether Kafes could ask for it.
    @MainActor
    static func copy(
        _ paths: [String], folder: URL, with powerShell: PowerShell, completion: @escaping (Result<Void, Error>) -> Void
    ) -> Bool {
        let file = PowerShell.file("dropped-files-", ".txt", in: folder)
        // No path can hold a line break.
        let request = Data(paths.map { $0 + "\r\n" }.joined().utf8)
        let script = PowerShell.exchange(file: file.lastPathComponent, #"""
          Add-Type -AssemblyName System.Windows.Forms;
          $reader = New-Object IO.StreamReader $file;
          $paths = New-Object Collections.Specialized.StringCollection;
          while ($path = $reader.ReadLine()) { [void]$paths.Add($path) };
          [Windows.Forms.Clipboard]::SetFileDropList($paths);
        """#)
        return powerShell.send(request, file: file, script: script, timeout: timeout, completion: completion)
    }
}
