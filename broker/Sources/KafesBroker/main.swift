import AppKit
import MSAL

/// Separate from the connection window so a successful MSAL check can never
/// be mistaken for a verified Windows connection or update a saved PC.
@MainActor
final class CheckViewController: NSViewController {
    private let tenant = NSTextField()
    private let pc = NSTextField()
    private let account = NSTextField()
    private let status = NSTextField(wrappingLabelWithString: "")
    private lazy var signIn = NSButton(title: "Sign In", target: self, action: #selector(check(_:)))
    private lazy var renew = NSButton(title: "Check Silent Renewal", target: self, action: #selector(check(_:)))
    private var task: Task<Void, Never>?

    override func loadView() {
        let title = NSTextField(labelWithString: "Microsoft Entra sign-in check")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let summary = NSTextField(
            wrappingLabelWithString:
                "Request a proof for a Windows PC through Company Portal. This check uses the MSAL account cache and does not connect to Windows."
        )
        tenant.placeholderString = "Directory (tenant) ID"
        pc.placeholderString = "Windows computer name"
        account.placeholderString = "Work email"
        signIn.keyEquivalent = "\r"
        let buttons = NSStackView(views: [renew, signIn])
        let stack = NSStackView(views: [title, summary, tenant, pc, account, buttons, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 22, right: 24)
        for field in [summary, tenant, pc, account, status] {
            field.widthAnchor.constraint(equalToConstant: 420).isActive = true
        }
        status.heightAnchor.constraint(greaterThanOrEqualToConstant: 58).isActive = true
        for input in [tenant, pc, account] {
            input.setAccessibilityLabel(input.placeholderString)
        }
        do {
            _ = try BrokerConfiguration.current()
        } catch {
            status.stringValue = CheckError.describe(error)
            [tenant, pc, account, signIn, renew].forEach { ($0 as NSControl).isEnabled = false }
        }
        view = stack
    }

    @objc private func check(_ sender: NSButton) {
        guard task == nil else { return }
        let silent = sender === renew
        let controls: [NSControl] = [tenant, pc, account, signIn, renew]
        controls.forEach { $0.isEnabled = false }
        status.stringValue = silent ? "Requesting a fresh proof without prompting…" : "Waiting for Microsoft sign-in…"
        task = Task {
            defer {
                controls.forEach { $0.isEnabled = true }
                task = nil
            }
            do {
                let configuration = try BrokerConfiguration.current()
                let target = try BrokerTarget(
                    tenant: tenant.stringValue, username: account.stringValue, pc: pc.stringValue)
                let broker = try Broker(configuration: configuration, target: target)
                let deviceSSO = try await broker.check(silent: silent, presenter: self)
                let accountStatus = deviceSSO ? "Device SSO account." : "Device SSO unconfirmed."
                let action = silent ? "Silent renewal" : "Microsoft sign-in"
                status.stringValue =
                    "\(action) succeeded. Verified the HTTP proof for this PC. \(accountStatus) No RDP connection attempted."
            } catch {
                status.stringValue = CheckError.describe(error)
            }
        }
    }

    func cancel() {
        guard let task else { return }
        task.cancel()
        MSALPublicClientApplication.cancelCurrentWebAuthSession()
    }
}

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    private let controller = CheckViewController()
    private lazy var window = NSWindow(contentViewController: controller)

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "Kafes • Company Portal"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(controller.view.fittingSize)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { controller.cancel() }
}

if CommandLine.arguments.contains("--check") {
    do {
        _ = try BrokerConfiguration.current()
        print("Local registration and Keychain settings are present. No sign-in was attempted.")
    } catch {
        print(CheckError.describe(error))
        exit(1)
    }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = Delegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
