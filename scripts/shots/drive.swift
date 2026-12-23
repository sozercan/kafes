// Operates Kafes on a runner through Accessibility and takes the pictures.
import AppKit
import ApplicationServices

func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func fail(_ s: String) -> Never { shot("failure"); log("FAILED: " + s); exit(1) }
func pause(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }

func capture(_ name: String, _ options: [String]) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x"] + options + ["shots/\(name).png"]
    try! p.run(); p.waitUntilExit()
    guard p.terminationStatus == 0 else { log("FAILED: could not capture \(name)"); exit(1) }
}
func shot(_ name: String) { capture(name, []) }
func windowShot(_ name: String, _ id: CGWindowID) { capture(name, ["-l\(id)"]) }

func get(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}
func kids(_ e: AXUIElement) -> [AXUIElement] { get(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func text(_ e: AXUIElement, _ a: String) -> String { get(e, a) as? String ?? "" }
func frame(_ e: AXUIElement) -> CGRect {
    var p = CGPoint.zero, s = CGSize.zero
    if let v = get(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = get(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    return CGRect(origin: p, size: s)
}
func all(_ e: AXUIElement, depth: Int = 0) -> [AXUIElement] { depth > 14 ? [] : [e] + kids(e).flatMap { all($0, depth: depth + 1) } }
func label(_ e: AXUIElement) -> String {
    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].map { text(e, $0) }.first { !$0.isEmpty } ?? ""
}
func dump(_ e: AXUIElement) { for x in all(e) { log("  \(text(x, kAXRoleAttribute)) '\(label(x))' \(frame(x))") } }

/// Kafes names a Dock app after its program or its window, whichever Windows reports first.
let names = ["Calculator": ["Calc"], "Paint": ["Mspaint"], "File Explorer": ["Explorer"]]
func apps(_ name: String) -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { a in
        guard (a.bundleIdentifier ?? "").hasPrefix("dev.kafes.") else { return false }
        if ([name] + (names[name] ?? [])).contains(a.localizedName ?? "") { return true }
        guard a.bundleIdentifier != "dev.kafes.Kafes" else { return false }
        return (get(ax(a), kAXWindowsAttribute) as? [AXUIElement] ?? []).contains { text($0, kAXTitleAttribute).hasSuffix(name) }
    }
}
func ax(_ a: NSRunningApplication) -> AXUIElement {
    let e = AXUIElementCreateApplication(a.processIdentifier); AXUIElementSetMessagingTimeout(e, 5); return e
}
func wait<T>(_ what: String, _ seconds: Double = 60, _ f: () -> T?) -> T {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if let v = f() { return v }; pause(0.5) }
    for a in NSWorkspace.shared.runningApplications where (a.bundleIdentifier ?? "").hasPrefix("dev.kafes.") {
        log("\(a.localizedName ?? "?") \(a.bundleIdentifier ?? "")"); dump(ax(a))
    }
    fail("no \(what)")
}
var kafes: AXUIElement { ax(wait("Kafes") { apps("Kafes").first }) }
func element(_ root: AXUIElement, role: String, _ name: String) -> AXUIElement? {
    all(root).first { text($0, kAXRoleAttribute) == role && label($0).hasPrefix(name) }
}
func click(_ p: CGPoint) {
    for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)!.post(tap: .cghidEventTap); pause(0.12)
    }
}
func park() { CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 1279, y: 500), mouseButton: .left)!.post(tap: .cghidEventTap); pause(0.4) }
func click(_ e: AXUIElement) { let f = frame(e); click(CGPoint(x: f.midX, y: f.midY)) }
/// Kafes follows the modifier keys themselves, so press and release those as well.
func key(_ code: CGKeyCode, command: Bool = false) {
    func post(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags) {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        e.flags = flags; e.post(tap: .cghidEventTap); pause(0.06)
    }
    // The left Command key, with the flag that tells it from the right one.
    let held: CGEventFlags = command ? [.maskCommand, CGEventFlags(rawValue: 0x8)] : []
    if command { post(55, true, held) }
    post(code, true, held); post(code, false, held)
    if command { post(55, false, []) }
}
func paste(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string); pause(0.3); key(9, command: true); pause(0.6) }
func window(_ name: String, seconds: Double = 120) -> (NSRunningApplication, AXUIElement) {
    wait("\(name) window", seconds) {
        for a in apps(name) { if let w = (get(ax(a), kAXWindowsAttribute) as? [AXUIElement])?.first(where: { frame($0).width > 200 }) { return (a, w) } }
        return nil
    }
}
func place(_ name: String, _ r: CGRect) {
    let (_, w) = window(name)
    for _ in 0..<2 {
        var p = r.origin, s = r.size
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!); pause(1)
        AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!); pause(1.5)
    }
    log("\(name) \(frame(w))")
}
func windowID(_ a: NSRunningApplication) -> CGWindowID? {
    let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return l.first { $0[kCGWindowOwnerPID as String] as? pid_t == a.processIdentifier && $0[kCGWindowLayer as String] as? Int == 0 }?[kCGWindowNumber as String] as? CGWindowID
}
func statusItem() -> AXUIElement {
    wait("status item") { get(kafes, "AXExtrasMenuBar").flatMap { kids($0 as! AXUIElement).first } }
}
func startMenuItems() -> [AXUIElement] { kids(statusItem()).flatMap(kids) }
func openStart() -> Bool {
    if startMenuItems().contains(where: { frame($0).width > 0 && text($0, kAXTitleAttribute) == "Notepad" }), menuVisible() { return true }
    click(statusItem()); pause(1.5); return menuVisible()
}
func menuFrame() -> CGRect? {
    let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let pid = apps("Kafes").first?.processIdentifier
    return l.first { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 101 }
        .flatMap { CGRect(dictionaryRepresentation: $0[kCGWindowBounds as String] as! CFDictionary) }
}
func menuVisible() -> Bool { menuFrame() != nil }
/// Starts an app from the menu like a person would, connecting again if Windows signed out.
func start(_ title: String) {
    for attempt in 1...5 {
        if !apps(title).isEmpty { return }
        _ = wait("Start menu") { openStart() ? true : nil }
        if let again = startMenuItems().first(where: { text($0, kAXTitleAttribute) == "Connect to Studio-PC" }) {
            log("disconnected, connecting again"); click(again)
            let end = Date().addingTimeInterval(60)
            while Date() < end, !(menuVisible() && startMenuItems().contains { text($0, kAXTitleAttribute) == title }) { pause(1) }
            pause(2)
        }
        guard menuVisible(), let i = startMenuItems().first(where: { text($0, kAXTitleAttribute) == title }) else {
            shot("no-item-\(title)-\(attempt)"); key(53); pause(2); continue
        }
        log("\(title) attempt \(attempt) at \(frame(i)) menu \(String(describing: menuFrame()))")
        click(i); park(); pause(3); shot("try-\(title)-\(attempt)")
        let end = Date().addingTimeInterval(50)
        while Date() < end { if let a = apps(title).first, windowID(a) != nil { return }; pause(1) }
        shot("late-\(title)-\(attempt)")
    }
}
func open(_ file: String, with app: NSRunningApplication) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-a", app.bundleURL!.path, file]
    try! p.run(); p.waitUntilExit(); log("open \(file) with \(app.bundleURL!.path): \(p.terminationStatus)")
}
func front(_ name: String) { apps(name).first?.activate(); pause(1.5) }

let env = ProcessInfo.processInfo.environment
switch CommandLine.arguments[1] {
case "desk":
    let url = URL(fileURLWithPath: "scripts/shots/wallpaper.png")
    for s in NSScreen.screens { try! NSWorkspace.shared.setDesktopImageURL(url, for: s, options: [:]) }
    pause(3); shot("00-desk")
case "key":
    let w = wait("connect window") { (get(kafes, kAXWindowsAttribute) as? [AXUIElement])?.first }
    dump(w)
    // The first launch asks nothing; the Mac key comes from the form itself.
    click(wait("Tailcat") { element(w, role: "AXRadioButton", "Tailcat") }); pause(1)
    click(wait("Copy Mac key") { element(w, role: "AXButton", "Copy Mac key") }); pause(3)
    shot("01-key")
    guard let k = NSPasteboard.general.string(forType: .string), k.hasPrefix("nodekey:") else { fail("no Mac key") }
    print(k)
    click(wait("Direct") { element(w, role: "AXRadioButton", "Direct") }); pause(1)
case "connect":
    let app = wait("Kafes") { apps("Kafes").first }; app.activate(); pause(1)
    let w = wait("connect window") { (get(kafes, kAXWindowsAttribute) as? [AXUIElement])?.first }
    let password = wait("password field") { all(w).first { text($0, kAXSubroleAttribute) == "AXSecureTextField" } }
    click(password); key(0, command: true); paste(env["HOST_PASSWORD"]!)
    let row = wait("saved PC") { element(w, role: "AXStaticText", "Studio-PC") }
    // The list takes the focus from the password.
    key(53); click(row); pause(1); park()
    windowShot("connect", windowID(app)!); shot("02-connect")
    click(wait("Tailcat") { element(w, role: "AXRadioButton", "Tailcat") }); pause(1)
    let address = wait("address field") { all(w).first { text($0, kAXRoleAttribute) == "AXTextField" && label($0).hasPrefix("Tailcat") } }
    click(address); paste(env["HOST_ADDRESS"]!)
    NSPasteboard.general.clearContents()
    click(wait("Connect") { element(w, role: "AXButton", "Connect") })
    // Kafes opens the Start menu by itself once Windows is ready.
    _ = wait("the connection", 120) { () -> Bool? in
        if menuVisible() { return true }
        return (get(kafes, kAXWindowsAttribute) as? [AXUIElement])?.isEmpty == true ? true : nil
    }
    pause(2); shot("03-connected")
case "apps":
    // Calculator first: it keeps the Windows session open while the others restart.
    start("Calculator"); _ = window("Calculator", seconds: 60); pause(6); shot("04-calculator")
    for (name, file) in [("Paint", "Island.png"), ("Notepad", "Island trip.txt")] {
        start(name); let (app, _) = window(name, seconds: 60); pause(10); shot("05-\(name)")
        app.terminate(); _ = wait("\(name) to close", 40) { apps(name).isEmpty ? true : nil }; pause(3)
        // Drop the file on the launcher that Kafes made, so the app opens with it.
        let root = URL(fileURLWithPath: NSHomeDirectory() + "/Applications/Kafes")
        let launcher = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
            .first { u in ([name] + (names[name] ?? [])).contains { u.lastPathComponent == $0 + ".app" } }
        log("launcher \(String(describing: launcher?.path))")
        guard let launcher else { fail("no launcher for \(name)") }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", launcher.path, "\(NSHomeDirectory())/Trip/\(file)"]; try! p.run(); p.waitUntilExit()
        _ = window(name, seconds: 60); pause(10); shot("06-\(name)")
    }
    start("File Explorer"); let (explorer, e) = window("File Explorer", seconds: 60); pause(8); shot("07-explorer")
    explorer.activate(); pause(1); click(CGPoint(x: frame(e).midX, y: frame(e).maxY - 60)); key(37, command: true); pause(1)
    paste("C:\\Users\\Public\\Island trip"); key(36); pause(6); shot("08-explorer")
case "stage":
    let (calc, w) = window("Calculator"); calc.activate(); pause(1)
    click(CGPoint(x: frame(w).midX, y: frame(w).minY + 12)); pause(0.5)
    for k: CGKeyCode in [20, 67, 28, 21, 24] { key(k); pause(0.4) } // 3 × 84 =
    // Off to the side until its turn.
    apps("File Explorer").first?.hide(); pause(1)
    let layouts: [(String, [String: CGRect])] = [
        ("a", ["Paint": CGRect(x: 56, y: 62, width: 790, height: 590), "Notepad": CGRect(x: 470, y: 350, width: 480, height: 340),
               "Calculator": CGRect(x: 900, y: 96, width: 320, height: 520)]),
        ("b", ["Paint": CGRect(x: 250, y: 56, width: 790, height: 590), "Notepad": CGRect(x: 56, y: 320, width: 460, height: 350),
               "File Explorer": CGRect(x: 560, y: 318, width: 640, height: 372)]),
    ]
    for (name, layout) in layouts {
        for (n, r) in layout { apps(n).first?.unhide(); place(n, r) }
        let third = layout.keys.contains("Calculator") ? "Calculator" : "File Explorer"
        // The other one would show behind.
        if third == "File Explorer" { apps("Calculator").first?.terminate(); pause(4) }
        for n in ["Paint", third, "Notepad"] { front(n) }
        park(); pause(2); shot("hero-\(name)")
        front("Paint"); park(); pause(1); shot("hero-\(name)-paint")
        for n in layout.keys { if let a = apps(n).first, let id = windowID(a) { windowShot("window-\(name)-\(n)", id) } }
        front("Notepad"); click(statusItem()); pause(2); park(); log("menu \(String(describing: menuFrame()))"); shot("menu-\(name)")
        if let all = startMenuItems().first(where: { text($0, kAXTitleAttribute) == "All Apps" }) {
            let f = frame(all)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: f.midX, y: f.midY), mouseButton: .left)!.post(tap: .cghidEventTap)
            pause(2); shot("menu-\(name)-all")
        }
        key(53); pause(0.5); key(53); pause(1)
    }
default: fail("unknown step")
}
