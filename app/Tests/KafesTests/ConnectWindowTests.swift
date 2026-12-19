import AppKit
import AVFoundation
import Security
import XCTest

@testable import Kafes

final class ConnectWindowTests: XCTestCase {
    private func visibleControls(in view: NSView) -> [NSControl] {
        guard !view.isHidden else { return [] }
        if let control = view as? NSControl { return [control] }
        return view.subviews.flatMap(visibleControls)
    }

    func testMigrationRetriesOnlyTheOriginalDomainAccount() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("pc:3390", forKey: "host")
        defaults.set("me", forKey: "username")
        defaults.set("Work", forKey: "domain")
        var attempts = 0
        func rename(_ old: String, _ new: String) -> OSStatus {
            XCTAssertEqual(old, "me@pc:3390")
            XCTAssertEqual(new, #"Work\me@pc:3390"#)
            attempts += 1
            return attempts == 1 ? errSecInteractionNotAllowed : errSecSuccess
        }
        Keychain.reconcileSavedAccounts(defaults: defaults, rename: rename)
        XCTAssertTrue(Keychain.isPendingAccount("me@pc:3390", defaults: defaults))
        defaults.set("Other", forKey: "domain")
        defaults.set("another-pc", forKey: "host")
        Keychain.reconcileSavedAccounts(defaults: defaults, rename: rename)
        XCTAssertFalse(Keychain.isPendingAccount("me@pc:3390", defaults: defaults))
        Keychain.reconcileSavedAccounts(defaults: defaults, rename: rename)
        XCTAssertEqual(attempts, 2)
    }

    func testMigrationPreservesSeparateLocalAndDomainPasswords() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("pc", forKey: "host")
        defaults.set("me", forKey: "username")
        defaults.set("Work", forKey: "domain")
        var attempts = 0
        for _ in 0..<2 {
            Keychain.reconcileSavedAccounts(defaults: defaults, rename: { _, _ in
                attempts += 1
                return errSecDuplicateItem
            }, remove: { _ in
                XCTFail("Both passwords must be preserved")
                return errSecSuccess
            })
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(Keychain.isPendingAccount("me@pc", defaults: defaults))
    }

    func testDomainAwarePreferencesNeverClaimTheLocalPassword() throws {
        for saving in [false, true] {
            let suite = "KafesTest-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("pc", forKey: "host")
            defaults.set("me", forKey: "username")
            defaults.set("Work", forKey: "domain")
            defaults.set(false, forKey: "audio")
            defaults.set(saving, forKey: "savePassword")
            Keychain.reconcileSavedAccounts(defaults: defaults, rename: { _, _ in
                XCTFail("This version already used domain-specific accounts")
                return errSecSuccess
            }, remove: { _ in
                XCTFail("A domain opt-out must preserve local passwords")
                return errSecSuccess
            })
        }
    }

    func testOptOutResolvesPendingAccountBeforeDeletingOnlyTheDomainPassword() throws {
        for result in [errSecSuccess, errSecDuplicateItem, errSecItemNotFound] {
            let suite = "KafesTest-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("pc", forKey: "host")
            defaults.set("me", forKey: "username")
            defaults.set("Work", forKey: "domain")
            let scoped = #"Work\me@pc"#
            var renamed = 0
            var removed: [String] = []
            func retry(forgetting account: String? = nil) {
                Keychain.reconcileSavedAccounts(defaults: defaults, forgetting: account, rename: { old, new in
                    XCTAssertEqual(old, "me@pc")
                    XCTAssertEqual(new, scoped)
                    renamed += 1
                    return renamed < 3 ? errSecInteractionNotAllowed : result
                }, remove: { account in
                    removed.append(account)
                    return removed.count == 1 ? errSecInteractionNotAllowed : errSecSuccess
                })
            }
            retry()
            retry(forgetting: scoped)
            XCTAssertTrue(removed.isEmpty)
            XCTAssertTrue(Keychain.isPendingAccount("me@pc", defaults: defaults))
            XCTAssertTrue(Keychain.isPendingAccount(scoped, defaults: defaults))
            retry()
            XCTAssertFalse(Keychain.isPendingAccount("me@pc", defaults: defaults))
            XCTAssertTrue(Keychain.isPendingAccount(scoped, defaults: defaults))
            retry()
            XCTAssertEqual(renamed, 3)
            XCTAssertEqual(removed, [scoped, scoped])
            XCTAssertFalse(Keychain.isPendingAccount(scoped, defaults: defaults))
        }
    }

    func testConnectRecoversPasswordAfterUnlockWithoutSavingABlank() throws {
        for recovered: String? in ["saved", nil] {
            let suite = "KafesTest-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("pc", forKey: "host")
            defaults.set("me", forKey: "username")
            defaults.set("Work", forKey: "domain")
            var locked = true
            var reads: [String] = []
            let keychain = Keychain.Operations(
                rename: { _, _ in locked ? errSecInteractionNotAllowed : errSecSuccess },
                remove: { _ in XCTFail("Unexpected deletion"); return errSecSuccess },
                read: { account in reads.append(account); return recovered },
                save: { _, _ in XCTFail("A blank form must never overwrite a saved password"); return false }
            )
            let controller = ConnectWindowController(defaults: defaults, keychain: keychain)
            defer { controller.close() }
            var attempt: ConnectionSettings?
            controller.onConnect = { attempt = $0 }
            XCTAssertTrue(reads.isEmpty)
            locked = false
            controller.connectClicked()
            XCTAssertEqual(reads, [#"Work\me@pc"#])
            XCTAssertEqual(attempt?.password, recovered ?? "")
        }
    }

    func testLockedOptOutIsRetriedForAnAlreadyScopedAccount() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "video")
        let scoped = #"Work\me@pc"#
        var removed: [String] = []
        func remove(_ account: String) -> OSStatus {
            removed.append(account)
            return removed.count == 1 ? errSecInteractionNotAllowed : errSecSuccess
        }
        Keychain.reconcileSavedAccounts(defaults: defaults, forgetting: scoped, remove: remove)
        XCTAssertTrue(Keychain.isPendingAccount(scoped, defaults: defaults))
        Keychain.reconcileSavedAccounts(defaults: defaults, remove: remove)
        Keychain.reconcileSavedAccounts(defaults: defaults, remove: remove)
        XCTAssertEqual(removed, [scoped, scoped])
        XCTAssertFalse(Keychain.isPendingAccount(scoped, defaults: defaults))
    }

    func testRetryScopedLookupOnlyForAnUntouchedPasswordField() throws {
        for edited in [false, true] {
            let suite = "KafesTest-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("pc", forKey: "host")
            defaults.set("me", forKey: "username")
            defaults.set("Work", forKey: "domain")
            defaults.set(true, forKey: "audio")
            var reads = 0
            let keychain = Keychain.Operations(
                rename: { _, _ in XCTFail("Already scoped"); return errSecItemNotFound },
                remove: { _ in XCTFail("Unexpected deletion"); return errSecSuccess },
                read: { account in
                    XCTAssertEqual(account, #"Work\me@pc"#)
                    reads += 1
                    return reads == 1 ? nil : "saved"
                },
                save: { _, _ in XCTFail("Unexpected save"); return false }
            )
            let controller = ConnectWindowController(defaults: defaults, keychain: keychain)
            defer { controller.close() }
            if edited {
                func passwordField(in view: NSView) -> NSSecureTextField? {
                    if let field = view as? NSSecureTextField { return field }
                    return view.subviews.compactMap { passwordField(in: $0) }.first
                }
                let field = try XCTUnwrap(passwordField(in: XCTUnwrap(controller.window?.contentView)))
                controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            }
            var attempt: ConnectionSettings?
            controller.onConnect = { attempt = $0 }
            controller.connectClicked()
            XCTAssertEqual(attempt?.password, edited ? "" : "saved")
            XCTAssertEqual(reads, edited ? 1 : 2)
        }
    }

    func testLocalOptOutDoesNotRetireAPendingDomainPassword() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("pc", forKey: "host")
        defaults.set("me", forKey: "username")
        defaults.set("Work", forKey: "domain")
        Keychain.reconcileSavedAccounts(defaults: defaults, rename: { _, _ in errSecInteractionNotAllowed })
        Keychain.reconcileSavedAccounts(defaults: defaults, forgetting: "me@pc", rename: { _, _ in
            errSecInteractionNotAllowed
        }, remove: { _ in
            XCTFail("The local account does not own the pending password")
            return errSecSuccess
        })
        XCTAssertTrue(Keychain.isPendingAccount("me@pc", defaults: defaults))
        Keychain.reconcileSavedAccounts(defaults: defaults, rename: { old, new in
            XCTAssertEqual(old, "me@pc")
            XCTAssertEqual(new, #"Work\me@pc"#)
            return errSecSuccess
        }, remove: { _ in
            XCTFail("The pending password must still migrate after unlocking")
            return errSecSuccess
        })
        XCTAssertFalse(Keychain.isPendingAccount("me@pc", defaults: defaults))
    }

    func testLauncherBatchSurvivesFailedSignInAndRunsOnce() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "savePassword")
        let controller = ConnectWindowController(
            defaults: defaults, keychain: .init(remove: { _ in errSecItemNotFound })
        )
        defer { controller.close() }
        let first = ProgramLaunchers.Target(host: "pc", username: "me", domain: "Work", program: "one.exe")
        let second = ProgramLaunchers.Target(host: "pc", username: "me", domain: "Work", program: "two.exe")
        controller.prepareLaunchers([first, second])
        var attempts: [ConnectionSettings] = []
        controller.onConnect = { attempts.append($0) }
        controller.connectClicked()
        let content = try XCTUnwrap(controller.window?.contentView)
        let labels = visibleControls(in: content).compactMap { $0 as? NSTextField }
        XCTAssertTrue(labels.contains { $0.toolTip == "one.exe\ntwo.exe" })
        let fields = labels.filter(\.isEditable)
        XCTAssertEqual(Set(fields.map(\.stringValue)), [first.host, first.username, first.domain, ""])
        controller.show(status: "Connecting", busy: true)
        XCTAssertTrue(fields.allSatisfy { !$0.isEnabled })
        controller.show(status: "Sign-in failed")
        XCTAssertTrue(fields.allSatisfy(\.isEnabled))
        controller.fill(host: "pc", username: "me", password: "corrected")
        controller.connectClicked()
        XCTAssertEqual(attempts.count, 2)
        let connected = try XCTUnwrap(attempts.last)
        XCTAssertEqual(controller.takeLaunchers(for: connected), [first, second])
        XCTAssertTrue(controller.takeLaunchers(for: connected).isEmpty)
    }

    func testSignOutBeforeFirstWindowRestoresLaunchersAheadOfNewRequests() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "savePassword")
        let controller = ConnectWindowController(
            defaults: defaults, keychain: .init(remove: { _ in errSecItemNotFound })
        )
        defer { controller.close() }
        func target(_ program: String) -> ProgramLaunchers.Target {
            .init(host: "pc", username: "me", domain: "Work", program: program)
        }
        controller.prepareLaunchers([target("one.exe"), target("two.exe"), target("three.exe")])
        var attempt: ConnectionSettings?
        controller.onConnect = { attempt = $0 }
        controller.connectClicked()
        let settings = try XCTUnwrap(attempt)
        let batch = controller.takeLaunchers(for: settings)
        XCTAssertEqual(batch, [target("one.exe"), target("two.exe"), target("three.exe")])
        // A transport reconnect continues the same Windows session.
        XCTAssertTrue(controller.takeLaunchers(for: settings).isEmpty)
        // The user chooses All Apps from Start before Windows displays a window.
        var allApps = target("explorer.exe")
        allApps.arguments = "shell:AppsFolder"
        controller.prepareLaunchers([target("four.exe")], connecting: true)
        // Windows signs out before a window appears. The retry replays the full batch.
        controller.restoreLaunchers(batch + [allApps])
        XCTAssertEqual(controller.pendingLauncher, target("one.exe"))
        XCTAssertEqual(controller.takeLaunchers(for: settings), [
            target("one.exe"), target("two.exe"), target("three.exe"), allApps, target("four.exe"),
        ])
        XCTAssertTrue(controller.takeLaunchers(for: settings).isEmpty)

        // A changed account must never inherit the restored requests.
        controller.restoreLaunchers(batch)
        var other = settings
        other.username = "someone-else"
        XCTAssertTrue(controller.takeLaunchers(for: other).isEmpty)
        XCTAssertNil(controller.pendingLauncher)
    }

    func testSeparateLauncherEventsKeepTheFirstProgramAndTypedPassword() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "savePassword")
        let controller = ConnectWindowController(
            defaults: defaults, keychain: .init(remove: { _ in errSecItemNotFound })
        )
        defer { controller.close() }
        let first = ProgramLaunchers.Target(host: "pc", username: "me", domain: "Work", program: "one.exe")
        let second = ProgramLaunchers.Target(host: "PC", username: "ME", domain: "work", program: "two.exe")
        let third = ProgramLaunchers.Target(host: "pc", username: "me", domain: "Work", program: "three.exe")
        controller.prepareLaunchers([first])
        controller.fill(host: "pc", username: "me", password: "typed")
        controller.prepareLaunchers([second, third])
        XCTAssertEqual(controller.pendingLauncher, first)
        var attempt: ConnectionSettings?
        controller.onConnect = { attempt = $0 }
        controller.connectClicked()
        let settings = try XCTUnwrap(attempt)
        XCTAssertEqual(settings.password, "typed")
        controller.show(status: "Connecting", busy: true)
        let fourth = ProgramLaunchers.Target(host: "pc", username: "me", domain: "Work", program: "four.exe")
        controller.prepareLaunchers([fourth], connecting: true)
        XCTAssertEqual(controller.takeLaunchers(for: settings), [first, second, third, fourth])
        XCTAssertNil(controller.pendingLauncher)
        XCTAssertTrue(controller.takeLaunchers(for: settings).isEmpty)
    }

    func testNonDomainAccountIsNeverMigratedAfterChangingDomain() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("pc", forKey: "host")
        defaults.set("me", forKey: "username")
        for domain in ["", "Work"] {
            defaults.set(domain, forKey: "domain")
            Keychain.reconcileSavedAccounts(defaults: defaults, rename: { _, _ in
                XCTFail("A local password cannot be assigned to a later domain")
                return errSecItemNotFound
            })
        }
    }

    func testClipboardOptInIsLimitedToTheChosenHost() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ClipboardMode.saved(for: "Office", defaults: defaults), .text)
        ClipboardMode.full.save(for: "Office", defaults: defaults)
        XCTAssertEqual(ClipboardMode.saved(for: "office", defaults: defaults), .full)
        XCTAssertEqual(ClipboardMode.saved(for: "Office:3390", defaults: defaults), .text)
        ClipboardMode.off.save(for: "Office", defaults: defaults)
        XCTAssertEqual(ClipboardMode.saved(for: "office", defaults: defaults), .off)
    }

    private func sharingForm(
        prompts: ConnectWindowController.SharingPrompts
    ) throws -> (ConnectWindowController, NSView) {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: "savePassword")
        let controller = ConnectWindowController(
            defaults: defaults, keychain: .init(remove: { _ in errSecItemNotFound }), prompts: prompts
        )
        addTeardownBlock {
            controller.close()
            defaults.removePersistentDomain(forName: suite)
        }
        controller.fill(host: "pc", username: "me", password: "typed")
        let content = try XCTUnwrap(controller.window?.contentView)
        let button = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Sharing"
        })
        button.performClick(nil)
        return (controller, content)
    }

    private func sharingSwitch(_ title: String, in content: NSView) throws -> NSSwitch {
        try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSSwitch }.first {
            $0.accessibilityLabel() == title
        })
    }

    func testSharingScopeAndLifetime() throws {
        let folder = URL(fileURLWithPath: "/Users/me/" + String(repeating: "work", count: 30), isDirectory: true)
        let (controller, content) = try sharingForm(prompts: .init(
            status: { _ in .authorized }, chooseFolder: { folder }
        ))
        var attempt: ConnectionSettings?
        controller.onConnect = { attempt = $0 }
        controller.connectClicked()
        XCTAssertEqual(attempt?.sharing, DeviceSharing())

        let mic = try sharingSwitch("Share microphone", in: content)
        let printer = try sharingSwitch("Share default Mac printer", in: content)
        let choose = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Choose…"
        })
        mic.state = .on
        printer.state = .on
        let originalSize = content.bounds.size
        choose.performClick(nil)
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(content.bounds.size, originalSize)
        XCTAssertEqual(choose.title, "Stop Sharing")
        try checkLayout(content, snapshot: "KAFES_SHARING_SNAPSHOT")
        let sharing = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Sharing"
        })
        sharing.performClick(nil)
        XCTAssertTrue(visibleControls(in: content).compactMap { $0 as? NSTextField }.contains {
            $0.stringValue.contains("microphone") && $0.stringValue.contains("folder")
        })
        try checkLayout(content, snapshot: "KAFES_SUMMARY_SNAPSHOT")
        sharing.performClick(nil)
        choose.performClick(nil)
        controller.connectClicked()
        XCTAssertNil(attempt?.sharing.folder)
        choose.performClick(nil)
        controller.connectClicked()
        XCTAssertEqual(attempt?.sharing, DeviceSharing(microphone: true, folder: folder, printer: true))
        controller.showWindow(nil)
        controller.close()
        controller.connectClicked()
        XCTAssertEqual(attempt?.sharing, DeviceSharing(microphone: true))

        printer.state = .on
        choose.performClick(nil)
        controller.prepareLaunchers([.init(host: "pc:3390", username: "me", domain: "", program: "paint.exe")])
        controller.connectClicked()
        XCTAssertEqual(attempt?.sharing, DeviceSharing())
        controller.fill(host: "PC", username: "me", password: "")
        controller.connectClicked()
        XCTAssertEqual(attempt?.sharing, DeviceSharing(microphone: true))
    }

    func testCaptureAccessIsExplicitAndDenialDoesNotGrantOtherDevices() throws {
        var grants: [AVMediaType: AVAuthorizationStatus] = [:]
        var requested: [AVMediaType] = []
        var reply: ((Bool) -> Void)?
        let (controller, content) = try sharingForm(prompts: .init(
            status: { grants[$0] ?? .notDetermined },
            request: { type, callback in requested.append(type); reply = callback }
        ))
        var attempt: ConnectionSettings?
        controller.onConnect = { attempt = $0 }
        controller.connectClicked()
        XCTAssertTrue(requested.isEmpty)
        XCTAssertEqual(attempt?.sharing, DeviceSharing())
        attempt = nil
        let mic = try sharingSwitch("Share microphone", in: content)
        let camera = try sharingSwitch("Share camera", in: content)
        mic.state = .on
        camera.state = .on
        controller.connectClicked()
        XCTAssertFalse(mic.isEnabled)
        XCTAssertEqual(requested, [.audio])
        grants[.audio] = .authorized
        reply?(true)
        XCTAssertEqual(requested, [.audio, .video])
        grants[.video] = .denied
        reply?(false)
        XCTAssertNil(attempt)
        XCTAssertEqual(camera.state, .off)
        XCTAssertTrue(mic.isEnabled)
        controller.connectClicked()
        XCTAssertEqual(attempt?.sharing, DeviceSharing(microphone: true))
        XCTAssertEqual(attempt?.allowedSharing(status: { _ in .denied }), DeviceSharing())
    }

    func testLauncherDoesNotInheritAPendingPermissionRequest() throws {
        var reply: ((Bool) -> Void)?
        let (controller, content) = try sharingForm(prompts: .init(
            status: { _ in .notDetermined },
            request: { type, callback in XCTAssertEqual(type, .video); reply = callback }
        ))
        var attempt: ConnectionSettings?
        controller.onConnect = { attempt = $0 }
        try sharingSwitch("Share camera", in: content).state = .on
        controller.connectClicked()
        XCTAssertNotNil(reply)
        controller.prepareLaunchers([.init(host: "other", username: "me", domain: "", program: "paint.exe")])
        reply?(true)
        XCTAssertNil(attempt)
        controller.connectClicked()
        XCTAssertEqual(attempt?.host, "other")
        XCTAssertEqual(attempt?.sharing, DeviceSharing())
    }

    func testEditingTheHostReloadsOnlyThatPCsCameraChoice() throws {
        var approved = false
        let (controller, content) = try sharingForm(prompts: .init(
            status: { _ in approved ? .authorized : .notDetermined },
            request: { type, reply in
                XCTAssertEqual(type, .video)
                approved = true
                reply(true)
            }
        ))
        let pc = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSTextField }.first {
            $0.isEditable && $0.accessibilityLabel() == "PC"
        })
        let camera = try sharingSwitch("Share camera", in: content)
        camera.state = .on
        var attempt: ConnectionSettings?
        controller.onConnect = { attempt = $0 }
        controller.connectClicked()
        XCTAssertEqual(attempt?.sharing, DeviceSharing(camera: true))
        for host in ["", "pc:3390", " PC "] {
            pc.stringValue = host
            controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pc))
            XCTAssertEqual(camera.isEnabled, !host.isEmpty)
            XCTAssertEqual(camera.state, host == " PC " ? .on : .off)
        }
    }

    func testMockConnectionsNeverShareDevices() {
        let settings = ConnectionSettings(
            host: "pc", username: "me", password: "", domain: "", commandAsControl: true, insecure: true,
            sharing: DeviceSharing(microphone: true, camera: true, folder: URL(fileURLWithPath: "/tmp"), printer: true)
        )
        XCTAssertEqual(settings.allowedSharing { _ in
            XCTFail("A mock session must not access recording devices")
            return .authorized
        }, DeviceSharing())
    }

    func testPlainSignInIgnoresTheOldProgramAndKeepsCollapsedSettings() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("old.exe", forKey: "program")
        defaults.set(false, forKey: "audio")
        defaults.set(false, forKey: "savePassword")
        ClipboardMode.off.save(for: "pc", defaults: defaults)
        let controller = ConnectWindowController(
            defaults: defaults, keychain: .init(remove: { _ in errSecItemNotFound })
        )
        defer { controller.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        let controls = visibleControls(in: content)
        XCTAssertEqual(controls.compactMap { $0 as? NSTextField }.filter(\.isEditable).count, 3)
        XCTAssertFalse(controls.contains { $0 is NSSwitch || $0 is NSPopUpButton })
        var attempt: ConnectionSettings?
        controller.onConnect = { attempt = $0 }
        controller.connectClicked()
        XCTAssertNil(attempt)
        controller.fill(host: "pc", username: "me", password: "typed")
        controller.connectClicked()
        let settings = try XCTUnwrap(attempt)
        XCTAssertTrue(controller.takeLaunchers(for: settings).isEmpty)
        XCTAssertEqual(settings.clipboard, .off)
        XCTAssertFalse(settings.audio)
        XCTAssertTrue(settings.commandAsControl)
        XCTAssertTrue(settings.video)
    }

    func testOptionsCollapseToFitAndKeepAConfiguredDomainVisible() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = ConnectWindowController(defaults: defaults)
        defer { controller.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        let options = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Options"
        })
        let compact = content.bounds.size
        options.performClick(nil)
        XCTAssertGreaterThan(content.bounds.height, compact.height)
        XCTAssertEqual(content.bounds.width, compact.width)
        let expanded = visibleControls(in: content)
        XCTAssertEqual(expanded.filter { $0 is NSSwitch }.count, 3)
        XCTAssertTrue(expanded.contains { $0 is NSPopUpButton })
        let domain = try XCTUnwrap(expanded.compactMap { $0 as? NSTextField }.first {
            $0.isEditable && $0.accessibilityLabel() == "Domain"
        })
        options.performClick(nil)
        XCTAssertEqual(content.bounds.size, compact)
        options.performClick(nil)
        domain.stringValue = "Work"
        options.performClick(nil)
        XCTAssertTrue(visibleControls(in: content).contains(domain))
        XCTAssertGreaterThan(content.bounds.height, compact.height)
    }

    /// Every control stays inside the window, even with a long error message.
    func testControlsFitInsideTheWindow() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = ConnectWindowController(defaults: defaults)
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        controller.show(status: String(repeating: "The disconnection was initiated by the server. ", count: 3))
        try checkLayout(content, snapshot: "KAFES_SNAPSHOT")
    }

    private func checkLayout(_ content: NSView, snapshot: String) throws {
        content.layoutSubtreeIfNeeded()

        let controls = visibleControls(in: content)
        XCTAssertGreaterThan(controls.count, 8)
        for control in controls {
            // Alignment rects, not frames: a push button's frame includes bezel
            // padding whose size depends on the macOS version.
            let superview = try XCTUnwrap(control.superview)
            let frame = superview.convert(control.alignmentRect(forFrame: control.frame), to: content)
            XCTAssertTrue(
                content.bounds.insetBy(dx: 19, dy: 19).contains(frame),
                "\(type(of: control)) at \(frame) is outside \(content.bounds)"
            )
        }

        // KAFES_SNAPSHOT=/path/to.png saves a picture of the window for a look by eye.
        if let path = ProcessInfo.processInfo.environment[snapshot],
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}
