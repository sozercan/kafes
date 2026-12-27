import CryptoKit
import Foundation

/// Mac files opened in Windows apps. Windows works on a copy in a folder it can reach as
/// `\\tsclient\Kafes`, so it never sees the rest of the original's folder, and each change
/// it saves goes back to the original.
///
/// Every account has its own folder. The index lies outside them: Windows can write to its
/// folder, but must never choose which Mac file Kafes writes to.
final class OpenedFiles {
    enum Problem {
        /// The original changed on the Mac as well, so the Windows version is in `copy`.
        case conflict(name: String, copy: URL)
        /// The changes are only in `copy` for now.
        case notSaved(name: String, copy: URL, reason: String)
        /// The connection ended while Windows was writing `copy`.
        case unfinished(name: String, copy: URL)
    }

    /// What tells one version of a file from the next, without reading it.
    struct Version: Codable, Equatable {
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int

        /// `nil` unless `url` is a regular file.
        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    private struct Entry: Codable {
        let folder: String
        let id: String
        /// The original's name, as far as Windows can hold it.
        let name: String
        var original: URL
        /// Follows an original that was moved or renamed.
        var bookmark: Data?
        /// The versions that hold the same contents.
        var originalVersion: Version
        var copyVersion: Version
        var used: Date
        /// A version that Windows never finished and the user knows about.
        var unfinished: Version?

        var location: URL {
            var stale = false
            return bookmark.flatMap {
                try? URL(resolvingBookmarkData: $0, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
            } ?? original
        }
    }

    /// How long an unused copy stays. A disconnected Windows app can still have it open.
    static let lifetime: TimeInterval = 7 * 24 * 60 * 60

    /// How often to try again what could not be saved.
    static let retryDelay: TimeInterval = 30

    var onProblem: ((Problem) -> Void)?
    private let root: URL
    private let queue = DispatchQueue(label: "dev.kafes.opened-files", qos: .userInitiated)
    private let lock = NSLock()
    /// Problems the user has yet to hear about.
    private var unreported: [Problem] = []
    // Only on the queue.
    private var entries: [Entry] = []
    private var seen: [String: Version] = [:]
    /// Versions that could not be saved, and when that was last tried.
    private var failed: [String: (version: Version, tried: Date)] = [:]
    private var timer: DispatchSourceTimer?
    private var remainingChecks = 0

    init(root: URL? = nil, now: Date = Date()) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kafes/Files", isDirectory: true)
        queue.async {
            self.load()
            self.prune(now: now)
        }
    }

    // MARK: Sharing

    /// The folder Windows sees for this account.
    func folder(for account: String) throws -> URL {
        let url = root.appendingPathComponent(Self.folderName(account), isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        queue.async { self.prune(now: Date()) }
        return url
    }

    private static func folderName(_ account: String) -> String {
        SHA256.hash(data: Data(account.lowercased().utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Copies `files` for `account` and gives the path of each on Windows, on the main thread.
    func open(_ files: [URL], account: String, completion: @escaping ([Result<String, Error>]) -> Void) {
        queue.async {
            let paths = files.map { file in Result { try self.copy(file, account: account) } }
            DispatchQueue.main.async { completion(paths) }
        }
    }

    private func copy(_ file: URL, account: String) throws -> String {
        let grant = FileAccess(file)
        defer { grant.end() }
        let original = file.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: original.path, isDirectory: &directory), directory.boolValue {
            throw SessionError(message: "Kafes can open files in Windows apps, but not folders.")
        }
        let account = Self.folderName(account)
        // Windows may have the copy open already. It stays in use unless the original has
        // changed since: a new copy then keeps the two versions apart. So it does for a copy
        // Windows is still writing, or never finished.
        if let index = entries.firstIndex(where: {
            $0.folder == account && $0.location.resolvingSymlinksInPath().path == original.path && Version(original) == $0.originalVersion
                && Version(url(of: $0)) != nil && !Self.isBeingWritten(url(of: $0))
        }) {
            entries[index].used = Date()
            try save()
            let copy = url(of: entries[index])
            Self.matchAccess(of: copy, to: original)
            // Earlier versions took the accents in its name apart.
            rename(copy.path, copy.deletingLastPathComponent().path + "/" + entries[index].name)
            return Self.path(of: entries[index])
        }
        var entry: Entry?
        try Self.coordinate(reading: original) { source in
            let id = UUID().uuidString.prefix(8).lowercased()
            let name = Self.windowsName(original.lastPathComponent)
            let parent = self.root.appendingPathComponent(account)
            let folder = parent.appendingPathComponent(id)
            let access: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: access)
            // Fails if another copy has the same ID.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: access)
            do {
                let copy = folder.appendingPathComponent(name)
                guard let before = Version(source) else { throw CocoaError(.fileReadUnknown) }
                let unnamed = folder.appendingPathComponent("copy")
                if clonefile(source.path, unnamed.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                    try Self.copyData(from: source, to: unnamed)
                }
                // A copy of a locked original must not be locked itself, so it can go later.
                chflags(unnamed.path, 0)
                try Self.clearMark(of: unnamed)
                // A URL takes accents apart. Explorer then does not find the file it was given.
                guard rename(unnamed.path, folder.path + "/" + name) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                Self.matchAccess(of: copy, to: source)
                guard let version = Version(copy) else { throw CocoaError(.fileReadUnknown) }
                // A Mac app may have moved it by now, which only `source` tells.
                entry = Entry(folder: account, id: id, name: name, original: source,
                              bookmark: try? source.bookmarkData(), originalVersion: before,
                              copyVersion: version, used: Date())
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
        guard let entry else { throw CocoaError(.fileReadUnknown) }
        entries.append(entry)
        try save()
        return Self.path(of: entry)
    }

    /// What cannot be saved on the Mac is read-only in Windows as well.
    private static func matchAccess(of copy: URL, to original: URL) {
        chmod(copy.path, access(original.path, W_OK) == 0 ? 0o600 : 0o400)
    }

    /// The original can itself be a copy Windows never finished, which the user chose to go on with.
    /// The new copy starts whole: with the mark, no later save of a part of it would count.
    private static func clearMark(of copy: URL) throws {
        guard isBeingWritten(copy) else { return }
        // Only a writable file gives it up. `matchAccess` comes later.
        chmod(copy.path, 0o600)
        guard removexattr(copy.path, writingMark, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func path(of entry: Entry) -> String { #"\\tsclient\Kafes\\#(entry.id)\\#(entry.name)"# }

    private func url(of entry: Entry) -> URL {
        root.appendingPathComponent(entry.folder).appendingPathComponent(entry.id).appendingPathComponent(entry.name)
    }

    /// Replaces what a Windows file name cannot hold. The result never contains a quote, so it
    /// is safe within a quoted argument.
    static func windowsName(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
        var safe = String(String.UnicodeScalarView(name.precomposedStringWithCanonicalMapping.unicodeScalars.map {
            forbidden.contains($0) ? "_" : $0
        }))
        // Older programs refuse paths beyond 260 characters.
        let limit = 200
        let hasLongSuffix = (safe as NSString).pathExtension.utf16.count >= limit / 2
        if hasLongSuffix { while safe.utf16.count > limit { safe.removeLast() } }
        let ends = CharacterSet(charactersIn: ". ")
        while let last = safe.unicodeScalars.last, ends.contains(last) { safe.unicodeScalars.removeLast() }
        var stem = hasLongSuffix ? safe : (safe as NSString).deletingPathExtension
        let suffix = safe.dropFirst(stem.count)
        let device = stem.split(separator: ".").first.map { $0.uppercased() } ?? ""
        if ["CON", "PRN", "AUX", "NUL"].contains(device)
            || device.count == 4 && (device.hasPrefix("COM") || device.hasPrefix("LPT")) && device.last!.isNumber {
            stem = "_" + stem
        }
        while stem.utf16.count + suffix.utf16.count > limit, !stem.isEmpty { stem.removeLast() }
        return stem.isEmpty && suffix.isEmpty ? "File" : stem + suffix
    }

    // MARK: Saving back

    /// Looks for changes every second while Windows is connected, and shortly afterwards.
    func watch(_ connected: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.remainingChecks = connected ? .max : 3
            guard self.timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    /// Nothing completes what Windows was writing when it lost the connection.
    func connectionLost() {
        queue.async { self.leaveAllUnfinished() }
    }

    private func tick() {
        check(final: false)
        guard remainingChecks != .max else { return }
        remainingChecks -= 1
        if remainingChecks <= 0 {
            timer?.cancel()
            timer = nil
        }
    }

    /// Saves everything before Kafes quits, on the main thread. The main queue no longer runs then,
    /// so this reports every problem itself.
    func finish() {
        queue.sync { check(final: true) }
        reportAll()
    }

    /// Runs one check now. For tests.
    func checkNow(final: Bool = false) {
        queue.sync { check(final: final) }
    }

    private func check(final: Bool) {
        for index in entries.indices {
            let entry = entries[index]
            let copy = url(of: entry)
            guard let version = Version(copy), version != entry.copyVersion else { continue }
            let failure = failed[entry.id].flatMap { $0.version == version ? $0 : nil }
            if !final, let failure, -failure.tried.timeIntervalSinceNow < Self.retryDelay { continue }
            // The core leaves a mark until Windows closes the file. Without a connection it never will.
            if Self.isBeingWritten(copy) {
                if remainingChecks != .max, !final { leaveUnfinished(index, version: version) }
                continue
            }
            // A program can write a file in several steps.
            guard final || seen.updateValue(version, forKey: entry.id) == version else { continue }
            do {
                if let conflict = try saveBack(index, version: version) {
                    report(.conflict(name: entry.original.lastPathComponent, copy: conflict))
                }
            } catch {
                failed[entry.id] = (version, Date())
                // Once is enough. The next tries may still work.
                guard failure == nil else { continue }
                report(.notSaved(name: entry.original.lastPathComponent, copy: copy, reason: error.localizedDescription))
            }
        }
    }

    static func isBeingWritten(_ copy: URL) -> Bool {
        getxattr(copy.path, writingMark, nil, 0, 0, 0) >= 0
    }

    private func leaveUnfinished(_ index: Int, version: Version) {
        let entry = entries[index]
        guard entry.unfinished != version else { return }
        var copy = url(of: entry)
        #if os(iOS)
        // The user cannot get into the folder that this is in.
        let reachable = Self.freeName(beside: entry.original)
        do {
            try Self.copyData(from: copy, to: reachable)
        } catch {
            // Such as without room, which can also leave a part of it. The next tries may still work.
            if (error as? POSIXError)?.code != .EEXIST { try? FileManager.default.removeItem(at: reachable) }
            let isKnown = failed[entry.id]?.version == version
            failed[entry.id] = (version, Date())
            if !isKnown { report(.notSaved(name: entry.original.lastPathComponent, copy: copy, reason: error.localizedDescription)) }
            return
        }
        copy = reachable
        #endif
        entries[index].unfinished = version
        try? save()
        report(.unfinished(name: entry.original.lastPathComponent, copy: copy))
    }

    private func report(_ problem: Problem) {
        lock.withLock { unreported.append(problem) }
        DispatchQueue.main.async { self.reportAll() }
    }

    private func reportAll() {
        // One at a time, as each can wait for the user while more come up.
        while let problem = lock.withLock({ unreported.isEmpty ? nil : unreported.removeFirst() }) { onProblem?(problem) }
    }

    /// Set by the core, in drives.rs.
    static let writingMark = "dev.kafes.writing"

    /// Returns where the Windows version went if it could not replace the original.
    private func saveBack(_ index: Int, version: Version) throws -> URL? {
        let live = url(of: entries[index])
        // Windows can begin another save while a Mac app keeps this waiting. It leaves its mark
        // before it writes, so without one the snapshot holds what the program last saved.
        let copy = root.appendingPathComponent("\(UUID().uuidString).saved")
        defer { try? FileManager.default.removeItem(at: copy) }
        if clonefile(live.path, copy.path, UInt32(CLONE_NOFOLLOW)) != 0 { try Self.copyData(from: live, to: copy) }
        guard Version(live) == version, !Self.isBeingWritten(live) else { return nil }
        let expected = entries[index].originalVersion
        var original = entries[index].location
        let grant = FileAccess(original)
        defer { grant.end() }
        var conflict: URL?
        var saved: Version?
        try Self.coordinate(writing: original) { target in
            // Only now is every Mac app done with the original, and it may have moved.
            original = target
            if Self.exists(target), Version(target) != expected { return }
            try replace(target, with: copy)
            saved = Version(target)
        }
        if saved == nil {
            original = Self.freeName(beside: original)
            try Self.coordinate(writing: original) { target in
                try Self.copyData(from: copy, to: target)
                saved = Version(target)
                original = target
            }
            conflict = original
        }
        guard let saved else { throw CocoaError(.fileWriteUnknown) }
        entries[index].original = original
        entries[index].bookmark = try? original.bookmarkData()
        entries[index].originalVersion = saved
        entries[index].copyVersion = version
        entries[index].used = Date()
        seen[entries[index].id] = nil
        failed[entries[index].id] = nil
        try save()
        return conflict
    }

    /// Writes in place, so the original keeps its tags, permissions and Finder info, and Kafes
    /// needs no access to its folder. A failure must not cost the contents it had.
    private func replace(_ target: URL, with copy: URL) throws {
        guard Self.exists(target) else { return try Self.copyData(from: copy, to: target) }
        // copyfile would make a read-only file writable.
        guard access(target.path, W_OK) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        #if os(macOS)
        // For File > Revert To.
        _ = try? NSFileVersion.addOfItem(at: target, withContentsOf: target)
        #endif
        let backup = root.appendingPathComponent("\(UUID().uuidString).previous")
        try Self.copyData(from: target, to: backup)
        do {
            try Self.rewrite(target, from: copy)
        } catch {
            // If this fails as well, the backup stays.
            try Self.rewrite(target, from: backup)
            try? FileManager.default.removeItem(at: backup)
            throw error
        }
        try? FileManager.default.removeItem(at: backup)
    }

    private static func freeName(beside url: URL) -> URL {
        #if os(iOS)
        // iOS gives access to the file alone. This is On My iPhone > Kafes in the Files app.
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #else
        let folder = url.deletingLastPathComponent()
        #endif
        for number in 1... {
            let tag = number == 1 ? " (Windows)" : " (Windows \(number))"
            var stem = url.deletingPathExtension().lastPathComponent
            var suffix = url.pathExtension.isEmpty ? "" : "." + url.pathExtension
            // The original's name can be as long as macOS allows. It counts accents separately.
            while (stem + tag + suffix).decomposedStringWithCanonicalMapping.utf8.count > Int(NAME_MAX) {
                if stem.unicodeScalars.count > 1 { stem.unicodeScalars.removeLast() } else { suffix.unicodeScalars.removeLast() }
            }
            let candidate = folder.appendingPathComponent(stem + tag + suffix)
            if !exists(candidate) { return candidate }
        }
        return url
    }

    /// Whether there is anything at `url`, even a link that leads nowhere.
    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// Unlike `copyfile`, never removes `target` when it fails, and follows no link there.
    private static func rewrite(_ target: URL, from source: URL) throws {
        func check(_ result: Int32) throws -> Int32 {
            guard result >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return result
        }
        let input = try check(Darwin.open(source.path, O_RDONLY | O_NOFOLLOW))
        defer { Darwin.close(input) }
        let output = try check(Darwin.open(target.path, O_WRONLY | O_NOFOLLOW))
        defer { Darwin.close(output) }
        _ = try check(fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)))
        var info = stat()
        _ = try check(fstat(input, &info))
        _ = try check(ftruncate(output, info.st_size))
    }

    /// Fails if there is anything at `target`: another program may have saved it just now.
    private static func copyData(from source: URL, to target: URL) throws {
        let flags = COPYFILE_DATA | COPYFILE_NOFOLLOW_SRC | COPYFILE_EXCL
        guard copyfile(source.path, target.path, nil, copyfile_flags_t(flags)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Lets iCloud Drive download the file first, and Mac apps that have it open take part.
    private static func coordinate(reading url: URL, _ body: (URL) throws -> Void) throws {
        var refused: NSError?
        var result = Result<Void, Error> { throw CocoaError(.fileReadUnknown) }
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &refused) { url in
            result = Result { try body(url) }
        }
        if let refused { throw refused }
        try result.get()
    }

    private static func coordinate(writing url: URL, _ body: (URL) throws -> Void) throws {
        var refused: NSError?
        var result = Result<Void, Error> { throw CocoaError(.fileWriteUnknown) }
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &refused) { url in
            result = Result { try body(url) }
        }
        if let refused { throw refused }
        try result.get()
    }

    // MARK: Index

    private var index: URL { root.appendingPathComponent("index.json") }

    private func save() throws {
        try JSONEncoder().encode(entries).write(to: index, options: .atomic)
    }

    private func load() {
        guard let data = try? Data(contentsOf: index) else { return }
        do { entries = try JSONDecoder().decode([Entry].self, from: data) }
        catch { return NSLog("Kafes: could not read the opened files: %@", error.localizedDescription) }
        // Kafes quit while Windows was writing some.
        leaveAllUnfinished()
    }

    private func leaveAllUnfinished() {
        for index in entries.indices {
            let copy = url(of: entries[index])
            if let version = Version(copy), version != entries[index].copyVersion, Self.isBeingWritten(copy) {
                leaveUnfinished(index, version: version)
            }
        }
    }

    /// Forgets copies nobody used for a while. Changes that never reached the Mac stay, and so
    /// does anything a Windows app saved beside the copy.
    private func prune(now: Date) {
        let count = entries.count
        entries.removeAll { entry in
            let version = Version(url(of: entry))
            guard version == nil || version == entry.copyVersion, now.timeIntervalSince(entry.used) > Self.lifetime else {
                return false
            }
            let copy = url(of: entry)
            unlink(copy.path)
            // Only succeeds once the folder is empty.
            rmdir(copy.deletingLastPathComponent().path)
            return true
        }
        if entries.count != count { try? save() }
    }
}

/// On iOS an app has to ask for each file outside its own folder while it uses it. The Mac app
/// is not sandboxed and needs nothing.
private struct FileAccess {
    #if os(iOS)
    private let url: URL?

    init(_ url: URL) { self.url = url.startAccessingSecurityScopedResource() ? url : nil }

    func end() { url?.stopAccessingSecurityScopedResource() }
    #else
    init(_: URL) {}

    func end() {}
    #endif
}
