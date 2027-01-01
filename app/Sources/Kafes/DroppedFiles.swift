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
        _ paths: [String], folder: URL, with helper: PCHelper, completion: @escaping (Result<Void, Error>) -> Void
    ) -> Bool {
        let file = PCHelper.file("dropped-files-", ".txt", in: folder)
        // No path can hold a line break.
        let request = Data(paths.map { $0 + "\r\n" }.joined().utf8)
        return helper.send("clipboard", file: file, request: request, timeout: timeout, completion: completion)
    }
}
