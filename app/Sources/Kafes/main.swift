import AppKit

let application = NSApplication.shared
// The same executable runs Kafes itself and, from a generated bundle, each Dock app.
let delegate: NSApplicationDelegate =
    Bundle.main.object(forInfoDictionaryKey: DockAppBundle.markerKey) as? Bool == true
        ? DockAppDelegate()
        : AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
