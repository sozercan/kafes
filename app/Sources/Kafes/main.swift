import AppKit

MainActor.assumeIsolated {
    let application = NSApplication.shared
    // Generated Dock bundles enter through the same code path as Kafes.
    let delegate: NSApplicationDelegate =
        Bundle.main.object(forInfoDictionaryKey: DockAppBundle.markerKey) as? Bool == true
            ? DockAppDelegate()
            : AppDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { application.run() }
}
