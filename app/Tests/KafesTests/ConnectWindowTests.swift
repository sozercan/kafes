import AppKit
import AVFoundation
import Security
import XCTest

@testable import Kafes

@MainActor
final class ConnectWindowTests: XCTestCase {
    private func visibleControls(in view: NSView) -> [NSControl] {
        guard !view.isHidden else { return [] }
        if let control = view as? NSControl { return [control] }
        return view.subviews.flatMap(visibleControls)
    }

    func testIncompleteAccountFocusesTheMissingFieldAndOffersCopyableFeedback() throws {
        let controller = ConnectWindowController(defaults: try isolatedDefaults())
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        controller.onConnect = { _ in XCTFail("An incomplete account must stay in the form") }
        for (host, missing) in [(" ", "PC"), ("work", "User name")] {
            controller.fill(host: host, username: "", password: "")
            controller.connectClicked()
            let fields = visibleControls(in: content).compactMap { $0 as? NSTextField }
            let field = try XCTUnwrap(fields.first { $0.isEditable && $0.accessibilityLabel() == missing })
            XCTAssertNotNil(field.currentEditor())
            XCTAssertTrue(fields.contains { !$0.isEditable && $0.isSelectable && $0.stringValue.hasPrefix("Enter") })
        }
    }

    func testMigrationRetriesOnlyTheOriginalDomainAccount() throws {
        let defaults = try isolatedDefaults()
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
        let defaults = try isolatedDefaults()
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
            let defaults = try isolatedDefaults()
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
            let defaults = try isolatedDefaults()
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
            let defaults = try isolatedDefaults()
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
        let defaults = try isolatedDefaults()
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

    func testAccountsAreTheSameInAnyCase() throws {
        let saved = ["me@pc", "Me@PC", "me@pc:3390", #"Work\me@pc"#]
        XCTAssertEqual(Keychain.spellings(of: "Me@PC", in: saved), ["Me@PC", "me@pc"])
        XCTAssertEqual(Keychain.spellings(of: "ME@pc", in: saved), ["me@pc", "Me@PC"])
        XCTAssertTrue(Keychain.spellings(of: "you@pc", in: saved).isEmpty)

        // Otherwise a password saved under the new spelling would go with the old one.
        let defaults = try isolatedDefaults()
        Keychain.reconcileSavedAccounts(defaults: defaults, forgetting: "Me@PC", remove: { _ in errSecInteractionNotAllowed })
        XCTAssertTrue(Keychain.isPendingAccount("me@pc", defaults: defaults))
        XCTAssertFalse(Keychain.isPendingAccount("me@pc:3390", defaults: defaults))
        // One pending under another spelling outlasts a migration that found nothing.
        for legacy in ["me@pc", "Me@PC"] {
            defaults.set(["Me@PC"], forKey: "pendingPasswordDeletions")
            defaults.set(["legacy": legacy, "scoped": #"Work\me@pc"#], forKey: "domainAccountMigration")
            var removed: [String] = []
            Keychain.reconcileSavedAccounts(defaults: defaults, rename: { _, _ in errSecItemNotFound }, remove: {
                removed.append($0)
                return errSecSuccess
            })
            XCTAssertEqual(removed, ["Me@PC"])
        }
    }

    func testRetryScopedLookupOnlyForAnUntouchedPasswordField() throws {
        for edited in [false, true] {
            let defaults = try isolatedDefaults()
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
                let controls = visibleControls(in: try XCTUnwrap(controller.window?.contentView))
                let field = try XCTUnwrap(controls.first { $0.accessibilityLabel() == "Password" && $0 is NSSecureTextField })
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
        let defaults = try isolatedDefaults()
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
        let defaults = try isolatedDefaults()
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
        let defaults = try isolatedDefaults()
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
        let defaults = try isolatedDefaults()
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
        let defaults = try isolatedDefaults()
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
        let defaults = try isolatedDefaults()
        XCTAssertEqual(ClipboardMode.saved(for: "Office", defaults: defaults), .text)
        ClipboardMode.full.save(for: "Office", defaults: defaults)
        XCTAssertEqual(ClipboardMode.saved(for: "office", defaults: defaults), .full)
        XCTAssertEqual(ClipboardMode.saved(for: "Office:3390", defaults: defaults), .text)
        ClipboardMode.off.save(for: "Office", defaults: defaults)
        XCTAssertEqual(ClipboardMode.saved(for: "office", defaults: defaults), .off)
    }

    private func sharingForm(
        tailcat: Tailcat = Tailcat(),
        prompts: ConnectWindowController.SharingPrompts
    ) throws -> (ConnectWindowController, NSView) {
        let defaults = try isolatedDefaults()
        defaults.set(false, forKey: "savePassword")
        let controller = ConnectWindowController(
            defaults: defaults, keychain: .init(remove: { _ in errSecItemNotFound }), tailcat: tailcat, prompts: prompts
        )
        addTeardownBlock { controller.close() }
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

    func testChangingRouteOrTailcatAddressScopesDeviceSharing() throws {
        let (controller, content) = try sharingForm(
            tailcat: Tailcat(helper: URL(fileURLWithPath: "/unused")),
            prompts: .init(status: { _ in .authorized }, chooseFolder: { URL(fileURLWithPath: "/tmp") })
        )
        let controls = visibleControls(in: content)
        let route = try XCTUnwrap(controls.compactMap { $0 as? NSSegmentedControl }.first)
        let camera = try sharingSwitch("Share camera", in: content)
        camera.state = .on
        controller.connectClicked()
        let printer = try sharingSwitch("Share default Mac printer", in: content)
        let choose = try XCTUnwrap(controls.compactMap { $0 as? NSButton }.first { $0.title == "Choose…" })
        func share() {
            printer.state = .on
            choose.performClick(nil)
            XCTAssertEqual(choose.title, "Stop Sharing")
        }
        share()
        route.selectedSegment = 1
        route.sendAction(route.action, to: route.target)
        XCTAssertEqual(camera.state, .off)
        XCTAssertEqual(printer.state, .off)
        XCTAssertEqual(choose.title, "Choose…")
        let address = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSSecureTextField }.first {
            $0.accessibilityLabel() == "Tailcat"
        })
        share()
        camera.state = .on
        address.stringValue = "replacement"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: address))
        XCTAssertEqual(camera.state, .off)
        XCTAssertEqual(printer.state, .off)
        XCTAssertEqual(choose.title, "Choose…")
        route.selectedSegment = 0
        route.sendAction(route.action, to: route.target)
        XCTAssertEqual(camera.state, .on)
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

    /// macOS asks for the window or screen itself, so this needs no permission up front.
    func testSharingTheScreenAsksForNothingAndIsRememberedForThatPC() throws {
        guard #available(macOS 14, *) else { throw XCTSkip("Needs the screen picker of macOS 14") }
        let (controller, content) = try sharingForm(prompts: .init(
            status: { _ in .denied }, request: { type, _ in XCTFail("asked for \(type)") }
        ))
        var attempt: ConnectionSettings?
        controller.onConnect = { attempt = $0 }
        let screen = try sharingSwitch("Share Mac screen as a camera", in: content)
        XCTAssertEqual(screen.state, .off)
        screen.state = .on
        controller.connectClicked()
        XCTAssertEqual(attempt?.sharing, DeviceSharing(screen: true))
        XCTAssertEqual(attempt?.allowedSharing(status: { _ in .denied }), DeviceSharing(screen: true))
        controller.fill(host: "other", username: "me", password: "typed")
        XCTAssertEqual(screen.state, .off)
        controller.fill(host: "pc", username: "me", password: "typed")
        XCTAssertEqual(screen.state, .on)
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
        let defaults = try isolatedDefaults()
        defaults.set("old.exe", forKey: "program")
        defaults.set(false, forKey: "audio") // Chosen in Settings.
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
        let defaults = try isolatedDefaults()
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
        XCTAssertFalse(expanded.contains { $0 is NSSwitch })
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

    func testTailcatPairingAndLauncherKeepTheWindowsHost() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let helper = root.appendingPathComponent("build/Kafes.app/Contents/Helpers/KafesTailcat")
        if !FileManager.default.isExecutableFile(atPath: helper.path), ProcessInfo.processInfo.environment["CI"] == nil {
            throw XCTSkip("Build with KAFES_TAILCAT=1 to exercise TailcatKit.")
        }
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "savePassword")
        var secrets: [String: String] = [:]
        let tailcat = Tailcat(helper: helper, read: { secrets[$0] }, save: { secrets[$0] = $1 })
        let keychain = Keychain.Operations(remove: { _ in errSecItemNotFound })
        var cameraAllowed = false
        var reply: ((Bool) -> Void)?
        let controller = ConnectWindowController(
            defaults: defaults, keychain: keychain, tailcat: tailcat,
            prompts: .init(
                status: { _ in cameraAllowed ? .authorized : .notDetermined },
                request: { type, callback in XCTAssertEqual(type, .video); reply = callback }
            )
        )
        defer { controller.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        let route = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSSegmentedControl }.first)
        let host = "PC.example:3390"
        controller.fill(host: host, username: "me", password: "typed")
        XCTAssertEqual(route.selectedSegment, 0)
        let compact = content.bounds.size
        route.selectedSegment = 1
        route.sendAction(route.action, to: route.target)
        XCTAssertGreaterThan(content.bounds.height, compact.height)
        let controls = visibleControls(in: content)
        let address = try XCTUnwrap(controls.compactMap { $0 as? NSSecureTextField }.first {
            $0.accessibilityLabel() == "Tailcat"
        })
        XCTAssertTrue(controls.contains { ($0 as? NSButton)?.title == "Copy Mac key" })
        let key = try tailcat.publicKey()
        XCTAssertTrue(key.hasPrefix("nodekey:"))
        var attempts: [ConnectionSettings] = []
        controller.onConnect = { attempts.append($0) }
        address.stringValue = "tcgarbage"
        controller.connectClicked()
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertEqual(secrets.count, 1)
        // TailcatKit's public README example. Parsing it does no network I/O.
        let sample = "tcomFwWCCcjS5nKNqAod034nWoJZW0LZqDhhC8U_dKdnDRYQ8uNGFpGQEu"
        let sharing = try XCTUnwrap(controls.compactMap { $0 as? NSButton }.first { $0.title == "Sharing" })
        sharing.performClick(nil)
        try sharingSwitch("Share camera", in: content).state = .on
        address.stringValue = sample
        controller.connectClicked()
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertEqual(address.stringValue, sample)
        XCTAssertEqual(secrets.count, 1)
        cameraAllowed = true
        try XCTUnwrap(reply)(true)
        XCTAssertEqual(address.stringValue, "")
        let first = try XCTUnwrap(attempts.first)
        XCTAssertEqual(first.sharing, DeviceSharing(camera: true))
        XCTAssertEqual(first.host, host)
        XCTAssertEqual(first.password, "typed")
        XCTAssertFalse(first.insecure)
        let input = try XCTUnwrap(first.tunnel?.input)
        XCTAssertTrue(input.hasPrefix(sample + "\n"))
        XCTAssertTrue(input.contains(key))
        XCTAssertEqual(first.tunnel?.macNumber, Tailcat.number(key))
        // Its files are kept apart by the key of the server, not by the secret address.
        XCTAssertTrue(first.tunnel?.serverKey?.hasPrefix("nodekey:") == true)
        XCTAssertFalse(first.filesKey.contains(sample))
        XCTAssertEqual(secrets.count, 2)
        let prefs = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        for value in secrets.values { XCTAssertFalse(prefs.description.contains(value)) }
        XCTAssertFalse(prefs.description.contains("private_key"))
        XCTAssertThrowsError(try tailcat.tunnel(host: "PC.example:3391", address: ""))
        controller.fill(host: "other", username: "me", password: "")
        XCTAssertEqual(route.selectedSegment, 0)
        let target = ProgramLaunchers.Target(host: host.lowercased(), username: "me", domain: "", program: "one.exe")
        controller.prepareLaunchers([target])
        XCTAssertEqual(route.selectedSegment, 1)
        controller.connectClicked()
        XCTAssertEqual(attempts.count, 2)
        let second = try XCTUnwrap(attempts.last)
        XCTAssertTrue(second.tunnel?.input == input)
        // The first attempt can end before anybody allowed this Mac.
        XCTAssertEqual(second.tunnel?.macNumber, Tailcat.number(key))
        XCTAssertEqual(second.sharing, DeviceSharing(camera: true))
        XCTAssertEqual(controller.takeLaunchers(for: second), [target])
        // Nor does it matter that Kafes was quit since.
        let restarted = ConnectWindowController(
            defaults: defaults, keychain: keychain, tailcat: tailcat,
            prompts: .init(status: { _ in .authorized }, request: { _, _ in XCTFail("it may use the camera") })
        )
        defer { restarted.close() }
        var retry: ConnectionSettings?
        restarted.onConnect = { retry = $0 }
        restarted.fill(host: host, username: "me", password: "typed")
        // Nor that the PC accepted a direct connection.
        var direct = second
        direct.tunnel = nil
        restarted.remember(direct)
        restarted.connectClicked()
        XCTAssertEqual(retry?.tunnel?.macNumber, Tailcat.number(key))
        controller.remember(second)
        controller.connectClicked()
        XCTAssertEqual(attempts.count, 3)
        XCTAssertNil(attempts.last?.tunnel?.macNumber)
        XCTAssertEqual(try tailcat.publicKey(), key)
    }

    func testATailcatAddressIsNeverTakenForAPC() throws {
        let defaults = try isolatedDefaults()
        defaults.set(false, forKey: "savePassword")
        let controller = ConnectWindowController(defaults: defaults, keychain: .init(
            remove: { _ in errSecItemNotFound }, read: { _ in nil }, save: { _, _ in XCTFail("Unexpected password"); return false }
        ))
        defer { controller.close() }
        var hosts: [String] = []
        controller.onConnect = { hosts.append($0.host) }
        let address = "tcomFwWCCcjS5nKNqAod034nWoJZW0LZqDhhC8U_dKdnDRYQ8uNGFpGQEu"
        for host in [address, address + "#details", "desk-42#details"] {
            controller.fill(host: host, username: "me", password: "typed")
            controller.connectClicked()
        }
        XCTAssertEqual(hosts, [])
        XCTAssertNil(defaults.string(forKey: "host"))
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.contains { $0.contains(address.lowercased()) })

        // Ordinary names can start with the same letters.
        let long = "tc-" + String(repeating: "a", count: 50) + ".example.com"
        for host in ["tc-desk", long] {
            controller.fill(host: host, username: "me", password: "typed")
            controller.connectClicked()
        }
        XCTAssertEqual(hosts, ["tc-desk", long])
    }

    // The code is what crates/kafes-setup/src/tunnel.rs makes.
    func testPairingCodeFillsTheForm() throws {
        let defaults = try isolatedDefaults()
        let details = Data(#"{"pc":"DESK-42","user":"Zoë","domain":"CORP"}"#.utf8).base64EncodedString()
        for label in ["PC", "Tailcat"] {
            let controller = ConnectWindowController(
                defaults: defaults, keychain: .init(remove: { _ in errSecItemNotFound }),
                tailcat: Tailcat(helper: URL(fileURLWithPath: "/unused"), read: { _ in nil }, save: { _, _ in })
            )
            defer { controller.close() }
            let content = try XCTUnwrap(controller.window?.contentView)
            func field(_ name: String) throws -> NSTextField {
                try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == name })
            }
            let route = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSSegmentedControl }.first)
            controller.fill(host: "", username: "other", password: "typed")
            if label == "Tailcat" {
                route.selectedSegment = 1
                route.sendAction(route.action, to: route.target)
            }
            let matching = ProgramLaunchers.Target(host: "desk-42", username: "Zoë", domain: "CORP", program: "two.exe")
            controller.restoreLaunchers([.init(host: "old-pc", username: "other", domain: "", program: "one.exe"), matching])
            let pasted = try field(label)
            pasted.stringValue = " tcabc#\(details)\n"
            controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pasted))
            XCTAssertEqual(route.selectedSegment, 1)
            XCTAssertEqual(controller.pendingLauncher, matching, "the old PC’s launcher no longer applies")
            XCTAssertEqual(try field("PC").stringValue, "DESK-42")
            XCTAssertEqual(try field("Tailcat").stringValue, "tcabc")
            XCTAssertEqual(try field("User name").stringValue, "Zoë")
            XCTAssertEqual(try field("Domain").stringValue, "CORP")
            XCTAssertEqual(try field("Password").stringValue, "")

            let entra = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }
                .first { $0.title == "Sign in with Microsoft Entra" })
            entra.performClick(nil)
            try field("User name").stringValue = "zoe@corp.example"
            let address = try field("Tailcat")
            address.stringValue = "tcabc#\(details)"
            controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: address))
            XCTAssertEqual(entra.state, .on)
            XCTAssertEqual(try field("User name").stringValue, "zoe@corp.example")
            XCTAssertEqual(address.stringValue, "tcabc")
        }
        XCTAssertNil(Tailcat.PairingCode("tcabc"))
        XCTAssertNil(Tailcat.PairingCode("tcabc#" + (try enrollment())))
        XCTAssertEqual(Tailcat.number("nodekey:884db9bb1b0374951b46"), "884d b9bb 1b03 7495")
    }

    // Self-signed test issuer, with no private key.
    private func enrollment(
        tenant: UUID = UUID(), device: UUID = UUID(), issuer: String? = nil, client: UUID = UUID()
    ) throws -> String {
        let certificate = """
        MIIBezCCASKgAwIBAgIUT3ma8wNiCBh8Mov+I1ic9XKnNxswCgYIKoZIzj0EAwIwIzEhMB8GA1UE
        AwwYVGVzdCBTaWduaW5nIENlcnRpZmljYXRlMCAXDTI2MTIxOTAwNTQwMVoYDzIxMDkwMjA3MDA1
        NDAxWjAjMSEwHwYDVQQDDBhUZXN0IFNpZ25pbmcgQ2VydGlmaWNhdGUwWTATBgcqhkjOPQIBBggq
        hkjOPQMBBwNCAATXcWsnH4jW7jsUlAcdFTMEeHzV+fZ3Aix9t7MwFKb7VbDC91foxFGzIu3u7QqB
        8Gq/IhmneehmmpQ7hgo2EzNvozIwMDAdBgNVHQ4EFgQUrvVByV2nwG5IHaoY3Rl1GZiTq+cwDwYD
        VR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNHADBEAiBlxlbGlicUrfoNn1e17DG4Pr4UcOq3wlU0
        BSlUfYULUgIgSIuknF97+Eu0RAz7YiGjDZFh5/asuJ2+10E8njm/n9s=
        """
        return try JSONEncoder().encode([
            "pc": "DESK-42", "tenant": tenant.uuidString, "device": device.uuidString,
            "issuer": issuer ?? certificate.replacingOccurrences(of: "\n", with: ""), "client": client.uuidString,
        ]).base64EncodedString()
    }

    func testPairingBindsPCAndUsesOnlyTheLocalClientID() throws {
        let tenant = UUID(), device = UUID(), client = UUID()
        let identity = try enrollment(tenant: tenant, device: device)
        func setup(_ value: String?, host: String = "desk-42:3390", saved: String? = nil) throws -> String {
            try EntraEnrollment.setup(host: host, supplied: value, saved: saved, clientID: client.uuidString)
        }
        let normalized = try setup(identity)
        let data = try XCTUnwrap(Data(base64Encoded: normalized))
        let fields = try JSONDecoder().decode([String: String].self, from: data)
        XCTAssertEqual(fields["client"], client.uuidString)
        XCTAssertEqual(try setup(nil, saved: identity), normalized)
        XCTAssertEqual(try setup(identity, saved: normalized), normalized)
        for host in ["", "desk-43", "desk-42:0", "desk-42:65536", "desk-42:1:2", "desk-42.local", "127.0.0.1"] {
            XCTAssertThrowsError(try setup(identity, host: host))
        }
        for id in ["invalid", "00000000-0000-0000-0000-000000000000"] {
            XCTAssertThrowsError(try EntraEnrollment.setup(host: "desk-42", supplied: identity, saved: nil, clientID: id))
        }
        XCTAssertThrowsError(try setup(enrollment(issuer: "AQID")))
        XCTAssertThrowsError(try setup(enrollment(tenant: tenant), saved: identity))
        XCTAssertThrowsError(try setup(enrollment(device: device), saved: identity))
        XCTAssertThrowsError(try setup("invalid", saved: identity))
    }

    func testAnEnrolledPCNeverAcceptsADiscoveredIdentity() throws {
        let tenant = UUID(), device = UUID()
        let enrolled = try enrollment(tenant: tenant, device: device)
        let discovered = try JSONEncoder().encode([
            "pc": "desk-42", "tenant": tenant.uuidString, "device": device.uuidString,
            "serverKey": "nodekey:" + String(repeating: "a", count: 64),
        ]).base64EncodedString()
        // The same IDs do not replace the certificate, and nobody is asked to accept that.
        for (saved, answer) in [(enrolled, discovered), (discovered, enrolled), (enrolled, enrolled)] {
            XCTAssertThrowsError(try EntraEnrollment.verified(saved, host: "desk-42").verifyDiscovery(answer) { _ in
                XCTFail("Asked to replace an enrolled PC")
                return true
            })
        }
        XCTAssertNil(try EntraEnrollment.savedDevice(enrolled, host: "desk-42"))
        XCTAssertNotNil(try EntraEnrollment.savedDevice(discovered, host: "DESK-42:3390"))
    }

    func testDefaultPairingDefersToCoreExceptForVerifiedRegistrationOnSameDevice() throws {
        let tenant = UUID(), device = UUID(), client = UUID()
        let pairing = try enrollment(tenant: tenant, device: device)
        let saved = try EntraEnrollment.setup(host: "desk-42", supplied: pairing, saved: nil, clientID: client.uuidString)
        func registration(_ value: String?, saved: String?) throws -> String? {
            let setup = try EntraEnrollment.setup(
                host: "desk-42", supplied: value, saved: saved, clientID: nil, confirmReplacement: { _ in true }
            )
            return try JSONDecoder().decode([String: String].self, from: XCTUnwrap(Data(base64Encoded: setup)))["client"]
        }
        XCTAssertNil(try registration(pairing, saved: nil))
        for id in ["12345678-1234-1234-1234-123456789012", "00000000-0000-0000-0000-000000000000"] {
            let legacy = try enrollment(client: XCTUnwrap(UUID(uuidString: id)))
            XCTAssertNil(try registration(nil, saved: legacy))
        }
        XCTAssertEqual(try registration(nil, saved: saved), client.uuidString)
        XCTAssertEqual(try registration(pairing, saved: saved), client.uuidString)
        XCTAssertNil(try registration(enrollment(tenant: tenant), saved: saved))
        XCTAssertNil(try registration(enrollment(device: device), saved: saved))
    }

    func testClientChangeRequiresConsentAndKeepsEachProfileBound() throws {
        let defaults = try isolatedDefaults()
        let first = UUID(), second = UUID()
        let oldSetup = try enrollment(client: first)
        let newSetup = try EntraEnrollment.setup(host: "desk-42", supplied: nil, saved: oldSetup, clientID: second.uuidString)
        var settings = ConnectionSettings(
            host: "desk-42", username: "user@example.com", password: "", domain: "", commandAsControl: false,
            insecure: false, tunnel: Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: newSetup)
        )
        defaults.set(oldSetup, forKey: "entraSetup.desk-42")
        let key = "entraProfile." + settings.accountKey
        defaults.set("first-subject", forKey: key)
        defaults.set("other-subject", forKey: "entraProfile.other@example.com@desk-42")
        defaults.set("unrelated", forKey: "entraProfile.user@example.com@desk-43")
        let controller = ConnectWindowController(defaults: defaults)
        defer { controller.close() }
        let launcher = ProgramLaunchers.Target(host: settings.host, username: settings.username, domain: "", program: "app.exe")
        controller.prepareLaunchers([launcher], connecting: true)
        var consent = false
        var confirmations = 0
        controller.confirmRegistration = { host, username, client, previous in
            confirmations += 1
            XCTAssertEqual(host, "desk-42")
            XCTAssertEqual(username, "user@example.com")
            XCTAssertEqual(client, second)
            XCTAssertEqual(previous, first)
            return consent
        }
        XCTAssertNil(controller.savedProfile(for: settings))
        XCTAssertThrowsError(try controller.verifyProfile("second-subject", for: settings, broker: true)) {
            XCTAssertTrue($0.localizedDescription.contains("original client ID and callback"))
        }
        XCTAssertEqual(confirmations, 0)
        XCTAssertNil(defaults.data(forKey: "entraProfiles." + settings.accountKey))
        XCTAssertEqual(controller.pendingLauncher, launcher)
        XCTAssertThrowsError(try controller.verifyProfile("second-subject", for: settings, broker: false))
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(controller.pendingLauncher, launcher)
        XCTAssertEqual(defaults.string(forKey: key), "first-subject")
        XCTAssertEqual(defaults.string(forKey: "entraSetup.desk-42"), oldSetup)

        consent = true
        let check = try controller.verifyProfile("second-subject", for: settings, broker: false)
        let proof = try EntraEnrollment.verified(XCTUnwrap(check.verificationSetup), host: settings.host)
        XCTAssertEqual(proof.registration, first)
        XCTAssertThrowsError(try check.finish())
        XCTAssertThrowsError(try check.finish(previousSubject: "wrong-account"))
        settings.entraProfiles = try check.finish(previousSubject: "first-subject")
        XCTAssertEqual(confirmations, 2)
        // A failed RDP connection must leave the original registration in place.
        XCTAssertNil(controller.savedProfile(for: settings))
        XCTAssertEqual(defaults.string(forKey: key), "first-subject")
        try controller.rememberEnrollment(for: settings)
        XCTAssertEqual(controller.takeLaunchers(for: settings), [launcher])
        XCTAssertEqual(defaults.string(forKey: key), "first-subject") // Previous builds read this string.

        let restored = ConnectWindowController(defaults: defaults)
        defer { restored.close() }
        restored.confirmRegistration = { _, _, _, _ in XCTFail("No consent override for an existing registration"); return true }
        XCTAssertEqual(restored.savedProfile(for: settings), "second-subject")
        XCTAssertThrowsError(try restored.verifyProfile("reassigned", for: settings))
        settings.tunnel?.entraSetup = oldSetup
        XCTAssertEqual(restored.savedProfile(for: settings), "first-subject")
        XCTAssertNoThrow(try restored.verifyProfile("first-subject", for: settings))
        XCTAssertThrowsError(try restored.verifyProfile("reassigned", for: settings))
        settings.tunnel?.entraSetup = try enrollment()
        XCTAssertThrowsError(try restored.verifyProfile("another-tenant", for: settings))

        // Another user last signed in with the first client. The shared setup
        // now names the second client and cannot prove who owns that legacy hash.
        settings.username = "other@example.com"
        settings.tunnel?.entraSetup = oldSetup
        XCTAssertNil(defaults.data(forKey: "entraProfiles." + settings.accountKey))
        restored.confirmRegistration = { _, _, _, _ in true }
        let reassigned = try restored.verifyProfile("different-user", for: settings)
        XCTAssertThrowsError(try reassigned.finish(previousSubject: "second-client-subject"))
        settings.entraProfiles = try restored.verifyProfile("other-subject", for: settings).finish()
        try restored.rememberEnrollment(for: settings)
        XCTAssertEqual(restored.savedProfile(for: settings), "other-subject")
        settings.tunnel?.entraSetup = newSetup
        XCTAssertNil(restored.savedProfile(for: settings))
        var confirmed = false
        restored.confirmRegistration = { _, _, client, previous in
            XCTAssertEqual(client, second)
            XCTAssertNil(previous)
            confirmed = true
            return true
        }
        let linked = try restored.verifyProfile("other-second", for: settings, broker: true)
        XCTAssertTrue(confirmed)
        XCTAssertNil(linked.verificationSetup)
        XCTAssertNoThrow(try linked.finish())
        XCTAssertEqual(defaults.string(forKey: "entraProfile.user@example.com@desk-43"), "unrelated")
    }

    func testImplicitAndExplicitDefaultClientShareTheLegacyBinding() throws {
        let defaults = try isolatedDefaults()
        let implicit = try EntraEnrollment.setup(host: "desk-42", supplied: enrollment(), saved: nil, clientID: nil)
        let explicit = try EntraEnrollment.setup(
            host: "desk-42", supplied: nil, saved: implicit, clientID: EntraEnrollment.defaultClient.uuidString
        )
        let settings = ConnectionSettings(
            host: "desk-42", username: "user@example.com", password: "", domain: "", commandAsControl: false,
            insecure: false, tunnel: Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: explicit)
        )
        defaults.set(implicit, forKey: "entraSetup.desk-42")
        defaults.set("original", forKey: "entraProfile." + settings.accountKey)
        let controller = ConnectWindowController(defaults: defaults)
        defer { controller.close() }
        controller.confirmRegistration = { _, _, _, _ in XCTFail("Same client"); return true }
        XCTAssertEqual(controller.savedProfile(for: settings), "original")
        XCTAssertNoThrow(try controller.verifyProfile("original", for: settings))
        XCTAssertThrowsError(try controller.verifyProfile("another-person", for: settings))
        defaults.removeObject(forKey: "entraSetup.desk-42")
        XCTAssertThrowsError(try controller.verifyProfile("another-person", for: settings))
    }

    func testForgetEntraSignInIsScopedAndPreservesTheEnrolledIdentity() throws {
        let defaults = try isolatedDefaults()
        defaults.set("Desk-42", forKey: "host")
        defaults.set("user@example.com", forKey: "username")
        let account = "user@example.com@desk-42"
        defaults.set(true, forKey: "entraLogin." + account)
        defaults.set("profile-one", forKey: "entraProfile." + account)
        defaults.set("pc-identity", forKey: "entraSetup.desk-42")
        defaults.set(false, forKey: "savePassword")
        func button(_ title: String, in controller: ConnectWindowController) throws -> NSButton {
            let content = try XCTUnwrap(controller.window?.contentView)
            return try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        let controller = ConnectWindowController(defaults: defaults)
        defer { controller.close() }
        let remember = try button("Keep me signed in", in: controller)
        let forget = try button("Forget Sign-In", in: controller)
        XCTAssertEqual(remember.state, .on)
        controller.show(status: "", busy: true)
        XCTAssertFalse(remember.isEnabled)
        XCTAssertFalse(forget.isEnabled)
        controller.show(status: "")
        controller.forgetSignIn = { _, _ in errSecInteractionNotAllowed }
        forget.performClick(nil)
        XCTAssertEqual(remember.state, .on)
        controller.forgetSignIn = { host, username in
            XCTAssertEqual(host, "Desk-42")
            XCTAssertEqual(username, "user@example.com")
            return errSecSuccess
        }
        forget.performClick(nil)
        XCTAssertEqual(remember.state, .off)
        XCTAssertEqual(defaults.string(forKey: "entraProfile." + account), "profile-one")
        XCTAssertEqual(defaults.string(forKey: "entraSetup.desk-42"), "pc-identity")
        let restored = ConnectWindowController(defaults: defaults)
        defer { restored.close() }
        XCTAssertEqual(try button("Keep me signed in", in: restored).state, .off)
        defaults.set(true, forKey: "entraLogin.someone@example.com@desk-42")
        restored.fill(host: "Desk-42", username: "someone@example.com", password: "")
        XCTAssertEqual(try button("Keep me signed in", in: restored).state, .on)
    }

    func testOptingOutStillSignsInWhenKeychainRemovalFailsAndCanRetry() throws {
        let helper = try entraHelper()
        let defaults = try isolatedDefaults()
        let host = "desk-42"
        let username = "user@example.com"
        let account = "\(username)@\(host)"
        defaults.set(host, forKey: "host")
        defaults.set(username, forKey: "username")
        defaults.set(true, forKey: "entraLogin." + account)
        defaults.set("profile", forKey: "entraProfile." + account)
        defaults.set(true, forKey: "tailcat." + host)
        let sample = "tcomFwWCCcjS5nKNqAod034nWoJZW0LZqDhhC8U_dKdnDRYQ8uNGFpGQEu"
        let tailcat = Tailcat(helper: helper, read: { $0 == "Server " + host ? sample : nil }, save: { _, _ in })
        let controller = ConnectWindowController(defaults: defaults, tailcat: tailcat)
        defer { controller.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        func button(_ title: String) throws -> NSButton {
            try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        let remember = try button("Keep me signed in")
        remember.performClick(nil)
        var attempts: [ConnectionSettings] = []
        controller.onConnect = { attempts.append($0) }
        var removals = 0
        controller.forgetSignIn = { host, user in
            XCTAssertEqual(host, "desk-42")
            XCTAssertEqual(user, "user@example.com")
            removals += 1
            return removals > 1 ? errSecSuccess : errSecAuthFailed
        }
        controller.connectClicked()
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(attempts.first?.rememberEntra, false)
        XCTAssertEqual(defaults.object(forKey: "rememberEntra." + account) as? Bool, false)
        XCTAssertTrue(try button("Forget Sign-In").isEnabled)
        controller.show(status: "Signing in…", busy: true)
        let status = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSTextField }.first {
            $0.stringValue.contains("Could not remove the sign-in")
        })
        XCTAssertTrue(status.stringValue.contains("Signing in…"))
        XCTAssertTrue(status.stringValue.contains("Allow Kafes access"))
        controller.show(status: "")
        try button("Forget Sign-In").performClick(nil)
        XCTAssertEqual(removals, 2)
        XCTAssertEqual(try button("Keep me signed in").state, .off)
        XCTAssertFalse(defaults.bool(forKey: "entraForget." + account))
        XCTAssertFalse(visibleControls(in: content).contains { $0 is NSButton && ($0 as? NSButton)?.title == "Forget Sign-In" })
    }

    func testKeychainRemovalReportsSpecificFailuresWithoutLeakingAccountData() {
        XCTAssertNil(EntraRequest.forgetError(errSecSuccess))
        XCTAssertNil(EntraRequest.forgetError(errSecItemNotFound))
        XCTAssertTrue(EntraRequest.forgetError(errSecInteractionNotAllowed)?.localizedDescription.contains("Unlock Keychain") == true)
        XCTAssertTrue(EntraRequest.forgetError(errSecAuthFailed)?.localizedDescription.contains("Allow Kafes") == true)
        XCTAssertTrue(EntraRequest.forgetError(errSecUserCanceled)?.localizedDescription.contains("Allow Kafes") == true)
        XCTAssertTrue(EntraRequest.forgetError(errSecNoSuchKeychain)?.localizedDescription.contains("login Keychain") == true)
        XCTAssertTrue(EntraRequest.forgetError(-12345)?.localizedDescription.contains("-12345") == true)
    }

    func testBrokerRequiresTheExactKafesCallbackAndSilentRDPAuthorization() throws {
        let redirect = "msauth.com.microsoft.rdc.macos://auth"
        let bundle = "com.microsoft.rdc.macos"
        let info: [String: Any] = ["CFBundleIdentifier": bundle, "KafesEntraRedirectURI": redirect]
        let mode = try EntraMode(info)
        XCTAssertEqual(mode, .broker(redirect: redirect))
        XCTAssertEqual(try EntraMode(["CFBundleIdentifier": bundle]), .embedded(redirect: EntraRequest.nativeRedirect))
        let embedded = EntraMode.embedded(redirect: redirect)
        XCTAssertEqual(try EntraMode(["CFBundleIdentifier": "dev.kafes.Kafes", "KafesEntraRedirectURI": redirect]), embedded)
        XCTAssertEqual(try EntraMode(info.merging(["KafesEntraBroker": true]) { _, new in new }), mode)
        XCTAssertEqual(try EntraMode(info.merging(["KafesEntraBroker": false]) { _, new in new }), embedded)
        XCTAssertEqual(try EntraMode(["KafesEntraBroker": true]), .broker(redirect: EntraRequest.nativeRedirect))
        XCTAssertEqual(try EntraMode(["KafesEntraRedirectURI": redirect]), embedded)
        for browser in [EntraRequest.nativeRedirect, redirect + "/extra"] {
            XCTAssertNotEqual(mode, .broker(redirect: browser))
        }
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: try enrollment())
        let request = try EntraRequest(host: "desk-42", username: "user@example.com", tunnel: tunnel,
                                       redirect: redirect, broker: true)
        let url = try XCTUnwrap(request.url)
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertTrue(request.broker)
        XCTAssertEqual(query.filter { $0.name == "prompt" }.compactMap(\.value), ["none"])
        XCTAssertFalse(query.contains { $0.name == "webauthn" })
        XCTAssertEqual(query.filter { $0.name == "login_hint" }.compactMap(\.value), ["user@example.com"])
        XCTAssertEqual(query.filter { $0.name == "redirect_uri" }.compactMap(\.value), [redirect])
        let state = try XCTUnwrap(query.first { $0.name == "state" }?.value)
        let rejected = try XCTUnwrap(URL(string: "\(redirect)?state=\(state)&error=login_required&error_description=secret"))
        XCTAssertThrowsError(try request.complete(rejected)) { error in
            XCTAssertTrue(error.localizedDescription.contains("SSO"))
            XCTAssertFalse(error.localizedDescription.contains("secret"))
        }
        XCTAssertNil(request.profileID)
    }

    func testSafariModeSelectsTheSystemBrowserWithoutEnablingTheNativeBroker() throws {
        let redirect = "msauth.com.microsoft.rdc.macos://auth"
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.microsoft.rdc.macos",
            "KafesEntraRedirectURI": redirect,
            "KafesEntraBrowser": "safari",
        ]
        let mode = try EntraMode(info)
        XCTAssertEqual(mode, .safari)
        XCTAssertTrue(mode.status.contains("Safari"))
        XCTAssertTrue(mode.status.contains("Checking the PC"))
        XCTAssertTrue(mode.browserStatus.contains("Sign in with your work account in Safari"))
        XCTAssertThrowsError(try EntraMode(info.merging(["KafesEntraBroker": true]) { _, new in new }))
        XCTAssertThrowsError(try EntraMode(["KafesEntraBrowser": "invalid"]))
        XCTAssertThrowsError(try EntraMode(["KafesEntraBrowser": false]))
        XCTAssertThrowsError(try EntraMode(["KafesEntraBroker": "false"]))
        XCTAssertEqual(try EntraMode([:]), .embedded(redirect: EntraRequest.nativeRedirect))
    }

    func testSafariNativeModeUsesTheSystemBrowserWithoutTheBroker() throws {
        let info = ["CFBundleIdentifier": "com.microsoft.rdc.macos",
                    "KafesEntraRedirectURI": "msauth.com.microsoft.rdc.macos://auth",
                    "KafesEntraBrowser": "safari-native"]
        let mode = try EntraMode(info)
        XCTAssertEqual(mode, .native)
        XCTAssertTrue(mode.browserStatus.contains("Paste Safari URL"))
        XCTAssertEqual(try EntraMode(["KafesEntraBrowser": "safari"]), .safari)
    }

    func testSafariSystemSessionUsesConfiguredCallbackWithoutTheBroker() throws {
        let redirect = "msauth.com.microsoft.rdc.macos://auth"
        let info = ["CFBundleIdentifier": "com.microsoft.rdc.macos", "KafesEntraRedirectURI": redirect,
                    "KafesEntraBrowser": "safari-session"]
        XCTAssertEqual(try EntraMode(info), .systemSession(redirect: redirect))
        XCTAssertThrowsError(try EntraMode(["KafesEntraBrowser": "safari-session"]))
        XCTAssertThrowsError(try EntraMode([
            "KafesEntraBrowser": "safari-session", "KafesEntraRedirectURI": "https://example.com/callback",
        ]))
    }

    func testConfiguredSafariClientOverridesThePreviousRegistrationAndKeepsTheSystemRedirect() throws {
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: plist)
        let info = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let client = "a85cf173-4192-42f8-81fa-777a763e6e2c"
        let redirect = "msauth.com.microsoft.rdc.macos://auth"
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "dev.kafes.Kafes")
        XCTAssertEqual(info["KafesEntraClientID"] as? String, client)
        XCTAssertEqual(try EntraMode(info), .systemSession(redirect: redirect))
        XCTAssertEqual(try EntraMode([
            "CFBundleIdentifier": "dev.kafes.Kafes", "KafesEntraRedirectURI": "msauth.dev.kafes.Kafes://auth",
        ]), .broker(redirect: "msauth.dev.kafes.Kafes://auth"))
        let saved = try enrollment(client: try XCTUnwrap(UUID(uuidString: "63896e48-3d27-4ce2-9968-610b4af62c5d")))
        let setup = try EntraEnrollment.setup(host: "desk-42", supplied: nil, saved: saved, clientID: info["KafesEntraClientID"] as? String)
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: setup)
        let request = try EntraRequest(host: "desk-42", username: "user@example.com", tunnel: tunnel,
                                       redirect: redirect, broker: false)
        let url = try XCTUnwrap(request.url)
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.filter { $0.name == "client_id" }.compactMap(\.value), [client])
        XCTAssertEqual(query.filter { $0.name == "redirect_uri" }.compactMap(\.value), [redirect])
        XCTAssertEqual(query.filter { $0.name == "webauthn" }.compactMap(\.value), ["1"])
        XCTAssertFalse(query.contains { $0.name == "prompt" })
    }

    func testEmbeddedBrowserDoesNotRequireTheCompanyPortalSSOExtension() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let signIn = EntraSignIn(window: window, confirmReplacement: { _ in false },
                                 mode: .embedded(redirect: EntraRequest.nativeRedirect), ssoAvailable: {
            XCTFail("An embedded browser does not need the Company Portal extension")
            return false
        })
        defer { signIn.cancel() }
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: "invalid")
        let completed = expectation(description: "The embedded flow reaches core validation without SSO")
        signIn.start(host: "desk-42", username: "user@example.com", tunnel: tunnel, remember: false,
                     savedProfile: nil) { result in
            switch result {
            case .success: XCTFail("Unexpected sign-in")
            case .failure(let error):
                XCTAssertTrue(error.localizedDescription.contains("Invalid Microsoft Entra PC identity"))
            }
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
        XCTAssertNil(window.attachedSheet)
    }

    private final class FakeAuthenticationSession: EntraAuthenticationSession {
        let completion: (URL?, Error?) -> Void
        var starts = true
        var cancelled = false
        init(_ completion: @escaping (URL?, Error?) -> Void) { self.completion = completion }
        func start() -> Bool { starts }
        func cancel() { cancelled = true }
    }

    func testSafariSystemSessionReceivesTheCallbackWithoutNativePageOrMSAL() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let redirect = "msauth.com.microsoft.rdc.macos://auth"
        let client = try XCTUnwrap(UUID(uuidString: "a85cf173-4192-42f8-81fa-777a763e6e2c"))
        let opened = expectation(description: "The macOS authentication session starts")
        var session: FakeAuthenticationSession?
        var url: URL?
        let signIn = EntraSignIn(window: window, confirmReplacement: { _ in false },
                                 mode: .systemSession(redirect: redirect), sessionFactory: { value, scheme, completion in
            url = value
            XCTAssertEqual(scheme, "msauth.com.microsoft.rdc.macos")
            let fake = FakeAuthenticationSession(completion)
            session = fake
            return fake
        }, onBrowserReady: { opened.fulfill() })
        defer { signIn.cancel() }
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: try enrollment(client: client))
        let completed = expectation(description: "The matching callback reaches the core")
        signIn.start(host: "desk-42", username: "user@example.com", tunnel: tunnel, remember: false,
                     savedProfile: nil) { result in
            switch result {
            case .success: XCTFail("Unexpected sign-in")
            case .failure(let error):
                XCTAssertTrue(error.localizedDescription.contains("Microsoft did not authorize"))
                XCTAssertFalse(error.localizedDescription.contains("secret"))
                completed.fulfill()
            }
        }
        wait(for: [opened], timeout: 5)
        let authorization = try XCTUnwrap(url)
        let query = try XCTUnwrap(URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.filter { $0.name == "redirect_uri" }.compactMap(\.value), [redirect])
        XCTAssertEqual(query.filter { $0.name == "client_id" }.compactMap(\.value), [client.uuidString.lowercased()])
        XCTAssertEqual(query.filter { $0.name == "webauthn" }.compactMap(\.value), ["1"])
        XCTAssertFalse(query.contains { $0.name == "prompt" })
        let state = try XCTUnwrap(query.first { $0.name == "state" }?.value)
        let callback = try XCTUnwrap(URL(string: redirect + "/?state=\(state)&error=access_denied&error_description=secret"))
        try XCTUnwrap(session).completion(callback, nil)
        wait(for: [completed], timeout: 5)
        XCTAssertFalse(try XCTUnwrap(session).cancelled)
    }

    func testSafariNativeSignInUsesNativeRedirectAndAcceptsMatchingCallback() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let opened = expectation(description: "Safari opens the native authorization URL")
        var url: URL?
        let signIn = EntraSignIn(window: window, confirmReplacement: { _ in false },
                                 mode: .native, openURL: { value, reply in
            url = value
            reply(true)
        }, onBrowserReady: { opened.fulfill() })
        defer { signIn.cancel() }
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: try enrollment())
        let completed = expectation(description: "The pasted OAuth error reaches the core without private details")
        signIn.start(host: "desk-42", username: "user@example.com", tunnel: tunnel, remember: false,
                     savedProfile: nil) { result in
            switch result {
            case .success: XCTFail("Unexpected sign-in")
            case .failure(let error):
                XCTAssertTrue(error.localizedDescription.contains("Microsoft did not authorize"))
                XCTAssertFalse(error.localizedDescription.contains("secret"))
                completed.fulfill()
            }
        }
        wait(for: [opened], timeout: 5)
        let authorization = try XCTUnwrap(url)
        let query = try XCTUnwrap(URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.filter { $0.name == "redirect_uri" }.compactMap(\.value), [EntraRequest.nativeRedirect])
        XCTAssertEqual(query.filter { $0.name == "webauthn" }.compactMap(\.value), ["1"])
        XCTAssertFalse(query.contains { $0.name == "prompt" })
        let state = try XCTUnwrap(query.first { $0.name == "state" }?.value)
        XCTAssertThrowsError(try signIn.pasteSafariURL(nil))
        XCTAssertThrowsError(try signIn.pasteSafariURL(EntraRequest.nativeRedirect + "?code=secret&state=wrong"))
        XCTAssertNoThrow(try signIn.pasteSafariURL(
            EntraRequest.nativeRedirect + "?state=\(state)&error=access_denied&error_description=secret"))
        wait(for: [completed], timeout: 5)
        XCTAssertThrowsError(try signIn.pasteSafariURL(EntraRequest.nativeRedirect + "?code=secret&state=\(state)"))
    }

    func testSafariPasteButtonOnlyReadsTheClipboardOnUserAction() throws {
        var value: String?
        var reads = 0
        var received: String?
        let defaults = try isolatedDefaults()
        let controller = ConnectWindowController(defaults: defaults, safariClipboard: {
            reads += 1
            return value
        })
        defer { controller.close() }
        controller.show(status: "Waiting for Safari", busy: true)
        controller.showSafariPaste { text in
            guard let text else { throw SessionError(message: "Copy the callback URL") }
            received = text
        }
        let content = try XCTUnwrap(controller.window?.contentView)
        func button() -> NSButton? {
            visibleControls(in: content).compactMap { $0 as? NSButton }.first { $0.title == "Paste Safari URL" }
        }
        let paste = try XCTUnwrap(button())
        XCTAssertEqual(reads, 0)
        paste.performClick(nil)
        XCTAssertEqual(reads, 1)
        XCTAssertNotNil(button())
        value = "callback"
        paste.performClick(nil)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(received, "callback")
        XCTAssertNil(button())
    }

    func testSafariSignInReportsOpenOnlyAfterThePCIsReady() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: try enrollment())
        for (setup, launch, expectsOpen) in [(tunnel.entraSetup, true, true), (tunnel.entraSetup, false, false),
                                             ("invalid", true, false)] {
            let done = expectation(description: "The Safari status is accurate")
            var opened = false
            var launched = false
            let signIn = EntraSignIn(window: window, confirmReplacement: { _ in false }, mode: .safari, openURL: { url, reply in
                XCTAssertEqual(url.host, "login.microsoftonline.com")
                launched = true
                reply(launch)
            }, onBrowserReady: {
                opened = true
                done.fulfill()
            })
            var attempt = tunnel
            attempt.entraSetup = setup
            signIn.start(host: "desk-42", username: "user@example.com", tunnel: attempt, remember: false,
                         savedProfile: nil) { result in
                if case .success = result { XCTFail("Unexpected sign-in") }
                if !expectsOpen { done.fulfill() }
            }
            XCTAssertFalse(opened)
            wait(for: [done], timeout: 5)
            XCTAssertEqual(opened, expectsOpen)
            XCTAssertEqual(launched, setup == tunnel.entraSetup)
            signIn.cancel()
        }
    }

    func testSafariRequestUsesTheLoopbackRedirectAndWebAuthn() throws {
        let opened = expectation(description: "The Rust authorization URL opens Safari")
        var safariURL: URL?
        let browser = try EntraSystemBrowser { url, completion in
            safariURL = url
            completion(true)
            opened.fulfill()
        }
        defer { browser.cancel() }
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: try enrollment())
        let request = try EntraRequest(host: "desk-42", username: "user@example.com", tunnel: tunnel,
                                       redirect: browser.redirect.absoluteString, broker: false)
        let url = try XCTUnwrap(request.url)
        browser.open(url) { _ in }
        wait(for: [opened], timeout: 5)
        XCTAssertEqual(safariURL, url)
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertFalse(request.broker)
        XCTAssertEqual(query.filter { $0.name == "redirect_uri" }.compactMap(\.value), [browser.redirect.absoluteString])
        XCTAssertEqual(query.filter { $0.name == "webauthn" }.compactMap(\.value), ["1"])
        XCTAssertFalse(query.contains { $0.name == "prompt" })
        let wrong = try XCTUnwrap(URL(string: browser.redirect.absoluteString + "?state=wrong&code=unused"))
        XCTAssertThrowsError(try request.complete(wrong))
    }

    func testBrowserWebAuthnKeepsTheConfiguredRegistrationAndRedirect() throws {
        let client = UUID()
        let tunnel = Tailcat.Tunnel(
            helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: try enrollment(client: client))
        let redirect = "msauth.com.microsoft.rdc.macos://auth"
        for callback in [EntraRequest.nativeRedirect, redirect, "msauth.dev.kafes.Kafes://auth"] {
            let request = try EntraRequest(
                host: "desk-42", username: "user@example.com", tunnel: tunnel, redirect: callback, broker: false)
            let url = try XCTUnwrap(request.url)
            let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertFalse(request.broker)
            XCTAssertEqual(query.filter { $0.name == "client_id" }.map(\.value), [client.uuidString.lowercased()])
            XCTAssertEqual(query.filter { $0.name == "redirect_uri" }.compactMap(\.value), [callback])
            XCTAssertEqual(query.filter { $0.name == "webauthn" }.map(\.value), ["1"])
            XCTAssertFalse(query.contains { $0.name == "prompt" })
            XCTAssertEqual(request.redirect, callback)
        }
        XCTAssertThrowsError(try EntraRequest(
            host: "desk-42", username: "user@example.com", tunnel: tunnel, redirect: redirect + ".example.org"
        ))
    }

    func testUnconfiguredBrokerDoesNotFallBackToTheEmbeddedPasskeyWindow() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let signIn = EntraSignIn(window: window, confirmReplacement: { _ in false },
                                 mode: .broker(redirect: EntraRequest.nativeRedirect))
        let tunnel = Tailcat.Tunnel(helper: URL(fileURLWithPath: "/unused"), input: "", entraSetup: "unused")
        var outcome: Result<EntraRequest, Error>?
        signIn.start(host: "desk-42", username: "user@example.com", tunnel: tunnel, remember: false,
                     savedProfile: nil) { outcome = $0 }
        let result = try XCTUnwrap(outcome)
        XCTAssertThrowsError(try result.get()) { error in
            XCTAssertTrue(error.localizedDescription.contains("KafesEntraClientID")
                          || error.localizedDescription.contains("Rebuild Kafes with Company Portal"),
                          error.localizedDescription)
        }
        XCTAssertNil(window.attachedSheet)
    }

    private func entraHelper() throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let helper = root.appendingPathComponent("build/Kafes.app/Contents/Helpers/KafesTailcat")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw XCTSkip("Build with KAFES_TAILCAT=1 to exercise TailcatKit.")
        }
        return helper
    }

    func testCancelledEntraSignInRestoresTheOriginalDomainAccountOnRestart() throws {
        let helper = try entraHelper()
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("office-pc", forKey: "host")
        defaults.set("alice", forKey: "username")
        defaults.set("WORK", forKey: "domain")
        defaults.set(true, forKey: "audio") // Already migrated to domain-specific accounts.
        defaults.set(true, forKey: "tailcat.desk-42")
        var reads: [String] = []
        let keychain = Keychain.Operations(read: { reads.append($0); return "existing" })
        var secrets = ["Server desk-42": "tcomFwWCCcjS5nKNqAod034nWoJZW0LZqDhhC8U_dKdnDRYQ8uNGFpGQEu"]
        let tailcat = Tailcat(helper: helper, read: { secrets[$0] }, save: { secrets[$0] = $1 })
        let controller = ConnectWindowController(defaults: defaults, keychain: keychain, tailcat: tailcat)
        controller.fill(host: "desk-42", username: "alice@example.com", password: "")
        let content = try XCTUnwrap(controller.window?.contentView)
        let toggle = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Sign in with Microsoft Entra"
        })
        toggle.performClick(nil)
        var pending: ConnectionSettings?
        controller.onConnect = { pending = $0 }
        controller.connectClicked()
        XCTAssertNotNil(pending?.entraSetup)
        XCTAssertEqual(pending?.domain, "")
        controller.close() // Cancel before Windows reports a successful connection.

        let restored = ConnectWindowController(
            defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), keychain: keychain, tailcat: tailcat)
        defer { restored.close() }
        XCTAssertEqual(reads, [#"WORK\alice@office-pc"#, #"WORK\alice@office-pc"#])
    }

    func testEntraSignInRequiresTailcatAndLeavesPasswordAccountsAlone() throws {
        let helper = try entraHelper()
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("desk-42", forKey: "host")
        defaults.set("user@example.com", forKey: "username")
        defaults.set("WORK", forKey: "domain")
        defaults.set(true, forKey: "audio") // The saved password is already scoped to the domain.
        defaults.set(true, forKey: "tailcat.desk-42")
        defaults.set(true, forKey: "savePassword")
        var secrets: [String: String] = [:]
        let client = UUID().uuidString
        let tailcat = Tailcat(helper: helper, read: { secrets[$0] }, save: { secrets[$0] = $1 }, clientID: client)
        var reads = 0
        var savedAccounts: [String] = []
        let keychain = Keychain.Operations(
            remove: { _ in XCTFail("Unexpected deletion"); return errSecSuccess },
            read: { _ in reads += 1; return "existing" },
            save: { _, account in savedAccounts.append(account); return true }
        )
        let controller = ConnectWindowController(
            defaults: defaults, keychain: keychain, tailcat: tailcat, prompts: .init(status: { _ in .authorized })
        )
        defer { controller.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        func field(_ label: String) -> NSTextField? {
            visibleControls(in: content).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == label }
        }
        let password = try XCTUnwrap(field("Password"))
        XCTAssertEqual(password.stringValue, "existing")
        XCTAssertEqual(field("Domain")?.stringValue, "WORK")
        let toggle = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Sign in with Microsoft Entra"
        })
        toggle.performClick(nil)
        XCTAssertNil(field("Password"))
        XCTAssertEqual(password.stringValue, "")
        XCTAssertNil(field("Domain"))
        var attempts: [ConnectionSettings] = []
        controller.onConnect = { attempts.append($0) }
        controller.connectClicked()
        XCTAssertTrue(attempts.isEmpty)
        let address = try XCTUnwrap(field("Tailcat"))
        let sample = "tcomFwWCCcjS5nKNqAod034nWoJZW0LZqDhhC8U_dKdnDRYQ8uNGFpGQEu"
        let identity = try enrollment()
        let pairing = sample + "#" + identity
        XCTAssertThrowsError(try tailcat.tunnel(host: "desk-42", address: pairing))
        for value in [sample + "#", sample + "#invalid", pairing + "#", "tcgarbage#" + identity] {
            address.stringValue = value
            controller.connectClicked()
            XCTAssertTrue(attempts.isEmpty)
            XCTAssertTrue(secrets.isEmpty)
        }
        let options = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Options"
        })
        options.performClick(nil)
        XCTAssertNil(field("Entra setup"))
        XCTAssertEqual(address.placeholderString, "Pairing code")
        address.stringValue = sample
        controller.connectClicked()
        let plain = try XCTUnwrap(attempts.popLast())
        XCTAssertEqual(plain.password, "")
        XCTAssertEqual(plain.domain, "")
        XCTAssertEqual(defaults.string(forKey: "domain"), "WORK")
        let first = try XCTUnwrap(plain.entraSetup)
        let data = try XCTUnwrap(Data(base64Encoded: first))
        var fields = try JSONDecoder().decode([String: String].self, from: data)
        XCTAssertEqual(fields["pc"], "desk-42")
        XCTAssertEqual(fields["client"], client)
        XCTAssertEqual(Set(fields.keys), ["pc", "client", "serverKey"])
        let key = try XCTUnwrap(fields["serverKey"])
        XCTAssertTrue(key.hasPrefix("nodekey:"))
        XCTAssertFalse(fields.description.contains(sample))
        XCTAssertNil(secrets["Server desk-42"])
        XCTAssertNil(defaults.string(forKey: "entraSetup.desk-42"))
        // Only the native core may fill in the device identity for a plain address.
        fields["tenant"] = UUID().uuidString
        fields["device"] = UUID().uuidString
        let discovered = try JSONEncoder().encode(fields).base64EncodedString()
        var savedTailcat = tailcat
        savedTailcat.read = { $0 == "Server desk-42" ? sample : secrets[$0] }
        let next = try savedTailcat.tunnel(host: "desk-42", address: "", useEntra: true, savedSetup: discovered)
        let nextData = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(next.entraSetup)))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: nextData), fields)
        XCTAssertNil(next.previousDevice)
        XCTAssertThrowsError(try tailcat.tunnel(host: "desk-42", address: sample + "#" + discovered, useEntra: true))
        XCTAssertThrowsError(try tailcat.tunnel(host: "desk-42", address: sample, useEntra: true, savedSetup: first))

        // An explicit address can replace a rebuilt PC, including one that kept its Tailcat key.
        let replacementID = UUID()
        var rebuilt = fields
        rebuilt["device"] = replacementID.uuidString
        let candidateSetup = try JSONEncoder().encode(rebuilt).base64EncodedString()
        for savedKey in [key, "nodekey:" + String(repeating: "1", count: 64)] {
            fields["serverKey"] = savedKey
            let saved = try JSONEncoder().encode(fields).base64EncodedString()
            let pasted = try tailcat.tunnel(host: "desk-42", address: sample, useEntra: true, savedSetup: saved)
            XCTAssertEqual(pasted.entraSetup, first)
            let previous = try XCTUnwrap(pasted.previousDevice)
            XCTAssertThrowsError(try previous.verifyDiscovery(candidateSetup) { _ in false })
            var confirmed: UUID?
            try previous.verifyDiscovery(candidateSetup) { pc in
                confirmed = pc.device
                XCTAssertEqual(pc.serverKey, key)
                return true
            }
            XCTAssertEqual(confirmed, replacementID)
            if savedKey == key {
                try previous.verifyDiscovery(discovered) { _ in XCTFail("Unchanged PC"); return false }
            } else {
                XCTAssertThrowsError(try previous.verifyDiscovery(discovered) { _ in false })
                XCTAssertThrowsError(try savedTailcat.tunnel(host: "desk-42", address: "", useEntra: true, savedSetup: saved))
            }
        }
        XCTAssertNil(secrets["Server desk-42"])
        XCTAssertNil(defaults.string(forKey: "entraSetup.desk-42"))
        XCTAssertThrowsError(try tailcat.tunnel(host: "192.0.2.1", address: sample, useEntra: true))
        address.stringValue = pairing
        controller.connectClicked()
        XCTAssertEqual(attempts.count, 1)
        XCTAssertNil(secrets["Server desk-42"])
        XCTAssertEqual(address.stringValue, "")
        var settings = try XCTUnwrap(attempts.last)
        XCTAssertEqual(settings.password, "")
        XCTAssertEqual(settings.domain, "")
        XCTAssertNotNil(settings.tunnel)
        let setup = try XCTUnwrap(settings.entraSetup)
        let input = try XCTUnwrap(settings.tunnel?.input)
        XCTAssertTrue(input.hasPrefix(sample + "\n"))
        XCTAssertFalse(input.contains(identity))
        var tunnel = try XCTUnwrap(settings.tunnel)
        XCTAssertTrue(settings.rememberEntra)
        let request = try EntraRequest(
            host: settings.host, username: settings.username, tunnel: tunnel, remember: settings.rememberEntra
        )
        XCTAssertEqual(request.setup, setup)
        let url = try XCTUnwrap(request.url)
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.filter { $0.name == "redirect_uri" }.compactMap(\.value), [EntraRequest.nativeRedirect])
        XCTAssertTrue(url.absoluteString.contains("offline_access"))
        XCTAssertNil(request.profileID)
        XCTAssertFalse(request.remember())
        XCTAssertFalse(url.absoluteString.contains(sample))
        XCTAssertTrue(url.absoluteString.lowercased().contains(client.lowercased()))
        XCTAssertNil(defaults.string(forKey: "entraSetup.desk-42"))
        XCTAssertFalse(defaults.bool(forKey: "entraLogin." + settings.accountKey))
        tunnel.entraSetup = "invalid"
        XCTAssertThrowsError(try EntraRequest(host: settings.host, username: settings.username, tunnel: tunnel))
        XCTAssertThrowsError(try RemoteSession(
            settings: settings,
            geometry: DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 500), scale: 2),
            workArea: .init(x: 0, y: 0, width: 1600, height: 1000)
        ) { _ in XCTFail("Must not start RDP before sign-in completes") })
        XCTAssertThrowsError(try controller.verifyProfile(nil, for: settings))
        settings.entraProfiles = try controller.verifyProfile("account-one", for: settings).finish()
        try controller.rememberEnrollment(for: settings)
        XCTAssertEqual(defaults.string(forKey: "domain"), "")
        // Returning to the paired account must ignore the previous Windows domain.
        let username = try XCTUnwrap(field("User name"))
        for name in ["other@example.com", settings.username] {
            username.stringValue = name
            controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: username))
            XCTAssertEqual(toggle.state, name == settings.username ? .on : .off)
        }
        XCTAssertNil(field("Password"))
        XCTAssertEqual(secrets["Server desk-42"], pairing)
        XCTAssertNoThrow(try controller.verifyProfile("account-one", for: settings))
        XCTAssertThrowsError(try controller.verifyProfile("reassigned", for: settings))
        XCTAssertFalse(try XCTUnwrap(defaults.persistentDomain(forName: suite)).description.contains(sample))
        XCTAssertEqual(defaults.string(forKey: "entraSetup.desk-42"), setup)
        let restored = ConnectWindowController(defaults: defaults, keychain: keychain, tailcat: tailcat)
        defer { restored.close() }
        restored.onConnect = { attempts.append($0) }
        restored.connectClicked()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.last?.entraSetup, setup)
        XCTAssertEqual(attempts.last?.rememberEntra, true)
        XCTAssertEqual(restored.savedProfile(for: settings), "account-one")
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(savedAccounts.isEmpty)
        let passwordTarget = ProgramLaunchers.Target(
            host: "desk-42", username: "local", domain: "WORK", program: "one.exe"
        )
        restored.prepareLaunchers([passwordTarget])
        restored.connectClicked()
        XCTAssertEqual(attempts.last?.password, "existing")
        XCTAssertEqual(attempts.last?.domain, "WORK")
        XCTAssertNil(attempts.last?.entraSetup)
        XCTAssertNotNil(attempts.last?.tunnel)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(savedAccounts, [Keychain.account(host: "desk-42", username: "local", domain: "WORK")])
        _ = restored.takeLaunchers(for: try XCTUnwrap(attempts.last))
        restored.prepareLaunchers([ProgramLaunchers.Target(
            host: settings.host, username: settings.username, domain: "", program: "two.exe"
        )])
        restored.connectClicked()
        XCTAssertEqual(attempts.last?.entraSetup, setup)
        XCTAssertEqual(attempts.last?.password, "")
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(savedAccounts.count, 1)
        XCTAssertTrue(defaults.bool(forKey: "savePassword"))
        // A PC paired before single-field enrollment has a plain address in Keychain.
        secrets["Server desk-42"] = sample
        let sharing = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Sharing"
        })
        sharing.performClick(nil)
        let microphone = try sharingSwitch("Share microphone", in: content)
        microphone.state = .on
        controller.connectClicked()
        XCTAssertEqual(attempts.count, 5)
        XCTAssertEqual(attempts.last?.entraSetup, setup)
        let enrolled = try EntraEnrollment.verified(setup, host: settings.host)
        let replacement = sample + "#" + (try enrollment(tenant: enrolled.tenant))
        address.stringValue = replacement
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: address))
        XCTAssertEqual(microphone.state, .off)
        var confirmations = 0
        controller.confirmReplacement = { _ in
            confirmations += 1
            return false
        }
        controller.connectClicked()
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(attempts.count, 5)
        XCTAssertEqual(secrets["Server desk-42"], sample)
        controller.confirmReplacement = { _ in true }
        try sharingSwitch("Share camera", in: content).state = .on
        try sharingSwitch("Share default Mac printer", in: content).state = .on
        controller.connectClicked()
        var candidate = try XCTUnwrap(attempts.last)
        XCTAssertEqual(candidate.sharing, DeviceSharing(camera: true, printer: true))
        XCTAssertNotEqual(candidate.entraSetup, setup)
        XCTAssertEqual(secrets["Server desk-42"], sample)
        XCTAssertEqual(defaults.string(forKey: "entraSetup.desk-42"), setup)
        // If the handshake fails, a blank retry must still use the previous enrollment.
        controller.connectClicked()
        XCTAssertEqual(attempts.last?.entraSetup, setup)
        XCTAssertEqual(attempts.last?.sharing, DeviceSharing(microphone: true))
        candidate.entraProfiles = try controller.verifyProfile("account-one", for: candidate).finish()
        try controller.rememberEnrollment(for: candidate)
        XCTAssertEqual(secrets["Server desk-42"], replacement)
        XCTAssertEqual(defaults.string(forKey: "entraSetup.desk-42"), candidate.entraSetup)
        controller.confirmReplacement = { _ in XCTFail("Unexpected repeat confirmation"); return false }
        controller.connectClicked()
        XCTAssertEqual(attempts.last?.entraSetup, candidate.entraSetup)
        XCTAssertEqual(attempts.last?.sharing, DeviceSharing(camera: true))
        options.performClick(nil)
        if let path = ProcessInfo.processInfo.environment["KAFES_SNAPSHOT"] {
            controller.show(status: "")
            content.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".entra.png"))
        }
        let remember = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Keep me signed in"
        })
        remember.performClick(nil)
        var removed = false
        controller.forgetSignIn = { host, user in
            removed = host == settings.host && user == settings.username
            return removed ? errSecSuccess : errSecAuthFailed
        }
        controller.connectClicked()
        XCTAssertTrue(removed)
        let once = try XCTUnwrap(attempts.last)
        XCTAssertFalse(once.rememberEntra)
        let interactive = try EntraRequest(
            host: once.host, username: once.username, tunnel: try XCTUnwrap(once.tunnel), remember: once.rememberEntra
        )
        XCTAssertFalse(try XCTUnwrap(interactive.url).absoluteString.contains("offline_access"))
        let route = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSSegmentedControl }.first)
        route.selectedSegment = 0
        route.sendAction(route.action, to: route.target)
        XCTAssertNil(field("Entra setup"))
        XCTAssertEqual(field("Password")?.stringValue, "existing")
        XCTAssertFalse(visibleControls(in: content).contains(toggle))
        controller.connectClicked()
        XCTAssertNil(attempts.last?.tunnel)
        XCTAssertEqual(attempts.last?.password, "existing")
    }

    func testSavedTailcatNeverFallsBackToDirect() throws {
        let defaults = try isolatedDefaults()
        defaults.set("pc", forKey: "host")
        defaults.set("me", forKey: "username")
        defaults.set(false, forKey: "savePassword")
        defaults.set(true, forKey: "tailcat.pc")
        for helper: URL? in [nil, URL(fileURLWithPath: "/missing-helper")] {
            let tailcat = Tailcat(helper: helper, read: { _ in throw SessionError(message: "Locked") },
                                  save: { _, _ in XCTFail("Never replace a locked identity") })
            XCTAssertThrowsError(try tailcat.publicKey())
            let controller = ConnectWindowController(defaults: defaults, tailcat: tailcat)
            defer { controller.close() }
            controller.onConnect = { _ in XCTFail("Unexpected direct connection") }
            controller.connectClicked()
            XCTAssertTrue(defaults.bool(forKey: "tailcat.pc"))
        }
    }

    func testTailcatHelperIsJudgedByItsExitStatus() throws {
        let helper = FileManager.default.temporaryDirectory.appendingPathComponent("KafesTest-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: helper) }
        let key = "nodekey:" + String(repeating: "a", count: 64)
        let identity = #"{"public_key":"\#(key)"}"#
        let print = "[ \"$1\" = generate ] && echo '\(identity)' || { read address; echo \(key); }"
        func run(_ end: String) throws -> Tailcat.Tunnel {
            try Data("#!/bin/sh\n\(print)\n\(end)\n".utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
            return try Tailcat(helper: helper, read: { _ in nil }, save: { _, _ in }).tunnel(host: "pc", address: "tcabc")
        }
        // The end of its output is not yet its exit, and only the exit tells whether that output counts.
        for end in ["exit 0", "exec >&-; sleep 0.2; exit 0"] {
            let tunnel = try run(end)
            XCTAssertEqual(tunnel.serverKey, key, end)
            XCTAssertEqual(tunnel.input, "tcabc\n\(identity)\n", end)
        }
        for end in ["exit 1", "exec >&-; sleep 0.2; exit 1", "kill -KILL $$"] {
            XCTAssertThrowsError(try run(end), end) {
                XCTAssertEqual($0.localizedDescription, "Enter the complete Tailcat address starting with tc.", end)
            }
        }
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testTheLastConnectionBecomesTheFirstSavedPC() throws {
        let defaults = try isolatedDefaults()
        defaults.set("pc", forKey: "host")
        defaults.set("me", forKey: "username")
        ConnectWindowController(defaults: defaults).close()
        let old = SavedPC(host: "PC", username: "me", domain: "")
        XCTAssertEqual(SavedPC.all(in: defaults), [old])
        // An attempt to connect to another PC neither replaces nor joins it.
        defaults.set("another", forKey: "host")
        XCTAssertEqual(SavedPC.all(in: defaults), [old])
        SavedPC(host: "another", username: "me", domain: "Work").save(in: defaults)
        old.save(in: defaults)
        XCTAssertEqual(SavedPC.all(in: defaults).map(\.host), ["another", "PC"])
        SavedPC.all(in: defaults).forEach { $0.remove(from: defaults) }
        // The last connection doesn't come back.
        SavedPC.migrate(defaults)
        XCTAssertTrue(SavedPC.all(in: defaults).isEmpty)

        let new = try isolatedDefaults()
        new.set("pc", forKey: "host")
        SavedPC.migrate(new)
        new.set("me", forKey: "username")
        XCTAssertTrue(SavedPC.all(in: new).isEmpty)
    }

    func testASavedPCConnectsInOneStepOrAsksForItsPassword() throws {
        let defaults = try isolatedDefaults()
        let saved = SavedPC(host: "pc", username: "me", domain: "Work")
        let locked = SavedPC(host: "other", username: "you", domain: "")
        saved.save(in: defaults)
        locked.save(in: defaults)
        var removed: [String] = []
        let controller = ConnectWindowController(defaults: defaults, keychain: .init(
            rename: { _, _ in errSecItemNotFound }, remove: { removed.append($0); return errSecSuccess },
            read: { $0 == #"Work\me@pc"# ? "secret" : nil }, save: { _, _ in true }
        ))
        defer { controller.close() }
        var attempts: [ConnectionSettings] = []
        controller.onConnect = { attempts.append($0) }
        controller.connect(to: locked)
        XCTAssertTrue(attempts.isEmpty)
        controller.connect(to: saved)
        XCTAssertEqual(attempts.map(\.password), ["secret"])
        XCTAssertEqual(attempts.first?.accountKey, saved.account.lowercased())

        // A connection attempt in progress is not replaced.
        controller.show(status: "Connecting…", busy: true)
        controller.connect(to: saved)
        XCTAssertEqual(attempts.count, 1)
        controller.show(status: "")

        controller.confirmRemoval = { _ in false }
        controller.remove(saved)
        XCTAssertEqual(SavedPC.all(in: defaults), [locked, saved])
        controller.confirmRemoval = { _ in true }
        controller.remove(saved)
        XCTAssertEqual(SavedPC.all(in: defaults), [locked])
        XCTAssertEqual(removed, [saved.account])
        XCTAssertNil(defaults.string(forKey: "host"))
        controller.connectClicked()
        XCTAssertEqual(attempts.count, 1, "The form still named the removed PC")
    }

    func testASavedPCStaysUntilItsSignInIsGone() throws {
        let defaults = try isolatedDefaults()
        let saved = SavedPC(host: "pc", username: "me", domain: "")
        saved.save(in: defaults)
        let key = "entraLogin." + saved.account.lowercased()
        defaults.set(true, forKey: key)
        let controller = ConnectWindowController(defaults: defaults, keychain: .init(
            rename: { _, _ in errSecItemNotFound }, remove: { _ in errSecSuccess },
            read: { _ in nil }, save: { _, _ in true }
        ))
        defer { controller.close() }
        controller.confirmRemoval = { _ in true }
        controller.forgetSignIn = { _, _ in errSecInteractionNotAllowed }
        controller.remove(saved)
        XCTAssertEqual(SavedPC.all(in: defaults), [saved])
        XCTAssertTrue(defaults.bool(forKey: key))
        // The same user name with a password, in a domain.
        let other = SavedPC(host: "pc", username: "me", domain: "Work")
        other.save(in: defaults)
        controller.forgetSignIn = { _, _ in XCTFail("The other account still uses it"); return errSecSuccess }
        controller.remove(other)
        XCTAssertEqual(SavedPC.all(in: defaults), [saved])
        other.save(in: defaults)
        var forgotten = 0
        controller.forgetSignIn = { _, _ in forgotten += 1; return errSecSuccess }
        controller.remove(saved)
        XCTAssertEqual(SavedPC.all(in: defaults), [other])
        XCTAssertEqual(forgotten, 1, "The password account never used it")
        XCTAssertFalse(defaults.bool(forKey: key))
    }

    func testEverySavedPCKeepsItsOwnChoiceToSaveThePassword() throws {
        let defaults = try isolatedDefaults()
        let shared = SavedPC(host: "shared", username: "me", domain: "")
        let home = SavedPC(host: "home", username: "me", domain: "")
        let older = SavedPC(host: "older", username: "me", domain: "")
        [shared, home, older].forEach { $0.save(in: defaults) }
        var passwords = [home.account: "one", older.account: "two"]
        let controller = ConnectWindowController(defaults: defaults, keychain: .init(
            rename: { _, _ in errSecItemNotFound }, remove: { passwords[$0] = nil; return errSecSuccess },
            read: { passwords[$0] }, save: { passwords[$1] = $0; return true }
        ))
        defer { controller.close() }
        var attempts: [String] = []
        controller.onConnect = { attempts.append($0.password) }
        controller.connect(to: home)

        // The password for this one is not to be saved.
        controller.connect(to: shared)
        let content = try XCTUnwrap(controller.window?.contentView)
        let box = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Save password in Keychain"
        })
        box.performClick(nil)
        controller.fill(host: "shared", username: "me", password: "typed")
        controller.connectClicked()
        XCTAssertNil(passwords[shared.account])

        controller.connect(to: home)
        XCTAssertEqual(box.state, .on)
        controller.connect(to: shared)
        XCTAssertEqual(box.state, .off)
        controller.fill(host: "shared", username: "me", password: "typed")
        controller.connectClicked()
        // Kafes saved this one's password before it kept a choice for each.
        controller.connect(to: older)
        XCTAssertEqual(attempts, ["one", "typed", "one", "typed", "two"])
        XCTAssertEqual(passwords, [home.account: "one", older.account: "two"])

        // The same goes for a name that is typed.
        let host = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSTextField }.first {
            $0.isEditable && $0.stringValue == "older"
        })
        func type(_ name: String) {
            host.stringValue = name
            controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: host))
            controller.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: host))
        }
        type("shared")
        XCTAssertEqual(box.state, .off)
        type("new")
        XCTAssertEqual(box.state, .off)
        type("home")
        XCTAssertEqual(box.state, .on)
        box.performClick(nil)
        type("home")
        XCTAssertEqual(box.state, .off, "The user changed it since")
        // Typing can pass a saved PC on the way to a new one.
        type("shared")
        type("home")
        XCTAssertEqual(box.state, .on)
        type("new")
        XCTAssertEqual(box.state, .off)
        defaults.removeObject(forKey: "savePassword." + older.account)
        type("older")
        XCTAssertEqual(box.state, .on)
    }

    func testRemovingAPCForgetsAnEarlierMicrosoftSignIn() throws {
        let defaults = try isolatedDefaults()
        let saved = SavedPC(host: "pc", username: "me", domain: "Work")
        let other = SavedPC(host: "other", username: "you", domain: "")
        saved.save(in: defaults)
        other.save(in: defaults)
        // The last sign-in used a password.
        defaults.set("subject", forKey: "entraProfile.me@pc")
        let controller = ConnectWindowController(defaults: defaults, keychain: .init(
            rename: { _, _ in errSecItemNotFound }, remove: { _ in errSecSuccess },
            read: { _ in nil }, save: { _, _ in true }
        ))
        defer { controller.close() }
        controller.confirmRemoval = { _ in true }
        var forgotten: [String] = []
        controller.forgetSignIn = { forgotten.append($1 + "@" + $0); return errSecInteractionNotAllowed }
        controller.remove(other)
        XCTAssertTrue(forgotten.isEmpty)
        controller.remove(saved)
        XCTAssertEqual(forgotten, ["me@pc"])
        XCTAssertEqual(SavedPC.all(in: defaults), [saved])
        XCTAssertTrue(defaults.bool(forKey: "entraForget.me@pc"), "Not the account in the form")
    }

    func testOnlyARealConnectionIsSaved() throws {
        let defaults = try isolatedDefaults()
        let controller = ConnectWindowController(defaults: defaults)
        defer { controller.close() }
        let width = try XCTUnwrap(controller.window?.frame.width)
        var settings = ConnectionSettings(host: "pc", username: "me", password: "", domain: "",
                                          commandAsControl: true, insecure: true)
        controller.remember(settings)
        XCTAssertTrue(SavedPC.all(in: defaults).isEmpty)
        settings.insecure = false
        controller.remember(settings)
        XCTAssertEqual(SavedPC.all(in: defaults).map(\.host), ["pc"])
        XCTAssertEqual(controller.window?.frame.width, width + SavedPCList.width)
    }

    /// KAFES_SNAPSHOT_LIST and KAFES_SNAPSHOT_SETTINGS save pictures for a look by eye.
    func testSavedPCsAndSettingsFitTheirWindows() throws {
        let defaults = try isolatedDefaults()
        for host in ["build.example", "office", "surface-laptop-with-a-long-name.example"] {
            SavedPC(host: host, username: "me@example.com", domain: "").save(in: defaults)
        }
        for domain in ["CORP", "WEST"] {
            SavedPC(host: "office", username: "alex", domain: domain).save(in: defaults)
        }
        defaults.set("office", forKey: "host")
        defaults.set("me@example.com", forKey: "username")
        let controller = ConnectWindowController(defaults: defaults, keychain: .init(read: { _ in "secret" }))
        defer { controller.close() }
        for (window, variable) in [(try XCTUnwrap(controller.window), "KAFES_SNAPSHOT_LIST"),
                                   (SettingsView.makeWindow(), "KAFES_SNAPSHOT_SETTINGS")] {
            window.orderFront(nil)
            defer { window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let content = try XCTUnwrap(window.contentView)
            XCTAssertGreaterThanOrEqual(content.bounds.height, content.fittingSize.height)
            try saveSnapshot(of: content, to: variable)
        }
    }

    /// Every control stays inside the window, even with a long error message.
    func testControlsFitInsideTheWindow() throws {
        let defaults = try isolatedDefaults()
        defaults.set("windows.example", forKey: "host")
        defaults.set(true, forKey: "tailcat.windows.example")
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
        try saveSnapshot(of: content, to: snapshot)
    }

    private func saveSnapshot(of content: NSView, to snapshot: String) throws {
        if let path = ProcessInfo.processInfo.environment[snapshot],
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}
