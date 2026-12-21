// Exercise the packaged app and the separate Notepad Dock process on a Mac runner.
import AppKit

struct SmokeFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func waitFor(_ description: String, until ready: () throws -> Bool) throws {
    let deadline = Date().addingTimeInterval(30)
    while try !ready() {
        guard Date() < deadline else { throw SmokeFailure("Timed out waiting for \(description)") }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
}

func hasWindow(_ pid: pid_t) -> Bool {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    return windows.contains {
        $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0
    }
}

func smokeTest() throws {
    // Kafes uses one Dock socket per login. Never replace an active session's socket.
    guard NSRunningApplication.runningApplications(withBundleIdentifier: "dev.kafes.Kafes").isEmpty else {
        throw SmokeFailure("Kafes is already running")
    }
    let port = Int.random(in: 40000...60000)
    let host = Process()
    let candidates = ["release", "debug"].map { URL(fileURLWithPath: "target/\($0)/kafes-mockhost") }
    guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
        throw SmokeFailure("Build the mock host first with cargo build --locked -p kafes-mockhost")
    }
    host.executableURL = binary
    host.arguments = [String(port)]
    try host.run()
    defer { if host.isRunning { host.terminate() } }
    try waitFor("mock host to listen") {
        guard host.isRunning else { throw SmokeFailure("Mock host exited") }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        probe.arguments = ["-nP", "-a", "-p", String(host.processIdentifier), "-iTCP:\(port)", "-sTCP:LISTEN"]
        probe.standardOutput = FileHandle.nullDevice
        try probe.run()
        probe.waitUntilExit()
        return probe.terminationStatus == 0
    }

    // Reserve a fresh mock host directory so cleanup never touches existing Dock apps.
    let files = FileManager.default
    let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let apps = support.appendingPathComponent("Kafes/Apps", isDirectory: true)
    try files.createDirectory(at: apps, withIntermediateDirectories: true)
    let mockApps = apps.appendingPathComponent("127.0.0.1-\(port)", isDirectory: true)
    try files.createDirectory(at: mockApps, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: mockApps) }

    let app = Process()
    app.executableURL = URL(fileURLWithPath: "build/Kafes.app/Contents/MacOS/Kafes")
    var environment = ProcessInfo.processInfo.environment
    environment["KAFES_MOCK_HOST"] = "127.0.0.1:\(port)"
    app.environment = environment
    app.arguments = ["-dockIconPerApp", "YES"]
    try app.run()
    defer { if app.isRunning { app.terminate() } }

    var dock: NSRunningApplication?
    defer { if let dock, !dock.isTerminated { dock.forceTerminate() } }
    try waitFor("a Notepad window owned by the Dock app") {
        guard app.isRunning, host.isRunning else { throw SmokeFailure("Kafes or mock host exited early") }
        dock = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier?.hasPrefix("dev.kafes.app.") == true &&
            $0.bundleURL?.lastPathComponent == "Notepad.app" &&
            $0.bundleURL?.path.hasPrefix(mockApps.path + "/") == true
        }
        return dock.map { hasWindow($0.processIdentifier) } ?? false
    }
    guard let dock else { throw SmokeFailure("Notepad disappeared") }

    // Launch Services owns the Dock process, so Process.terminationStatus only covers Kafes.
    let queue = kqueue()
    guard queue >= 0 else { throw SmokeFailure("Could not create exit monitor") }
    defer { close(queue) }
    var event = kevent(ident: UInt(dock.processIdentifier), filter: Int16(EVFILT_PROC),
                       flags: UInt16(EV_ADD | EV_ONESHOT), fflags: NOTE_EXIT | UInt32(NOTE_EXITSTATUS),
                       data: 0, udata: nil)
    guard kevent(queue, &event, 1, nil, 0, nil) == 0 else {
        throw SmokeFailure("Could not monitor Notepad exit (errno \(errno))")
    }
    guard let main = NSRunningApplication(processIdentifier: app.processIdentifier), main.terminate() else {
        throw SmokeFailure("Could not quit Kafes")
    }
    try waitFor("Kafes and Notepad to quit") { !app.isRunning && dock.isTerminated }
    guard app.terminationReason == .exit, app.terminationStatus == 0 else {
        throw SmokeFailure("Kafes quit abnormally (status \(app.terminationStatus))")
    }
    var timeout = timespec(tv_sec: 2, tv_nsec: 0)
    guard kevent(queue, nil, 0, &event, 1, &timeout) == 1,
          event.fflags & UInt32(NOTE_EXITSTATUS) != 0, event.data == 0 else {
        throw SmokeFailure("Expected a clean Notepad exit (status \(event.data))")
    }
    print("Notepad displayed a window in its own Dock app and quit with Kafes.")
}

do {
    try smokeTest()
} catch {
    fputs("Packaged app smoke test failed: \(error)\n", stderr)
    exit(1)
}
