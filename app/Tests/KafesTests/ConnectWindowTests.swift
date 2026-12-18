import AppKit
import Security
import XCTest

@testable import Kafes

final class ConnectWindowTests: XCTestCase {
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
        func launcherFields(in view: NSView) -> [NSTextField] {
            if let field = view as? NSTextField,
               [first.host, first.username, first.domain, first.program].contains(field.stringValue) {
                return [field]
            }
            return view.subviews.flatMap { launcherFields(in: $0) }
        }
        let fields = launcherFields(in: try XCTUnwrap(controller.window?.contentView))
        XCTAssertEqual(fields.count, 4)
        controller.show(status: "Connecting", busy: true)
        XCTAssertTrue(fields.allSatisfy { !$0.isEnabled })
        controller.show(status: "Sign-in failed")
        XCTAssertTrue(fields.allSatisfy(\.isEnabled))
        controller.fill(host: "pc", username: "me", password: "corrected")
        controller.connectClicked()
        XCTAssertEqual(attempts.map(\.program), ["one.exe", "one.exe"])
        let connected = try XCTUnwrap(attempts.last)
        XCTAssertEqual(controller.takeAdditionalLaunchers(for: connected), [second])
        XCTAssertTrue(controller.takeAdditionalLaunchers(for: connected).isEmpty)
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
        XCTAssertEqual(settings.program, "one.exe")
        let batch = controller.takeAdditionalLaunchers(for: settings)
        XCTAssertEqual(batch, [target("two.exe"), target("three.exe")])
        // A transport reconnect continues the same Windows session.
        XCTAssertTrue(controller.takeAdditionalLaunchers(for: settings).isEmpty)
        controller.prepareLaunchers([target("four.exe")], connecting: true)
        // Windows signs out before a window appears. The retry starts one.exe itself.
        controller.restoreLaunchers(batch)
        XCTAssertEqual(controller.program, "one.exe")
        XCTAssertEqual(controller.takeAdditionalLaunchers(for: settings), [
            target("two.exe"), target("three.exe"), target("four.exe"),
        ])
        XCTAssertTrue(controller.takeAdditionalLaunchers(for: settings).isEmpty)

        // A changed account must never inherit the restored requests.
        controller.restoreLaunchers(batch)
        var other = settings
        other.username = "someone-else"
        XCTAssertTrue(controller.takeAdditionalLaunchers(for: other).isEmpty)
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
        XCTAssertEqual(settings.program, first.program)
        XCTAssertEqual(settings.password, "typed")
        controller.show(status: "Connecting", busy: true)
        let fourth = ProgramLaunchers.Target(host: "pc", username: "me", domain: "Work", program: "four.exe")
        controller.prepareLaunchers([fourth], connecting: true)
        XCTAssertEqual(controller.takeAdditionalLaunchers(for: settings), [second, third, fourth])
        XCTAssertNil(controller.pendingLauncher)
        XCTAssertTrue(controller.takeAdditionalLaunchers(for: settings).isEmpty)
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

    /// Every control stays inside the window, even with a long error message.
    func testControlsFitInsideTheWindow() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = ConnectWindowController(defaults: defaults)
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        controller.show(status: String(repeating: "The disconnection was initiated by the server. ", count: 3))
        content.layoutSubtreeIfNeeded()

        var controls: [NSView] = []
        func collect(_ view: NSView) {
            if view is NSControl { controls.append(view) }
            view.subviews.forEach(collect)
        }
        collect(content)
        XCTAssertGreaterThan(controls.count, 8)
        for control in controls where !control.isHiddenOrHasHiddenAncestor {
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
        if let path = ProcessInfo.processInfo.environment["KAFES_SNAPSHOT"],
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}
