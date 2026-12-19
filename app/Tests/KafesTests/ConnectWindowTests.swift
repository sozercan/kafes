import AppKit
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
        let controller = ConnectWindowController(defaults: defaults, keychain: keychain, tailcat: tailcat)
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
        address.stringValue = sample
        controller.connectClicked()
        XCTAssertEqual(address.stringValue, "")
        let first = try XCTUnwrap(attempts.first)
        XCTAssertEqual(first.host, host)
        XCTAssertEqual(first.password, "typed")
        XCTAssertFalse(first.insecure)
        let input = try XCTUnwrap(first.tunnel?.input)
        XCTAssertTrue(input.hasPrefix(sample + "\n"))
        XCTAssertTrue(input.contains(key))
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
        XCTAssertEqual(controller.takeLaunchers(for: second), [target])
        XCTAssertEqual(try tailcat.publicKey(), key)
    }

    func testEntraSignInRequiresTailcatAndLeavesPasswordAccountsAlone() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let helper = root.appendingPathComponent("build/Kafes.app/Contents/Helpers/KafesTailcat")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw XCTSkip("Build with KAFES_TAILCAT=1 to exercise TailcatKit.")
        }
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("desk-42", forKey: "host")
        defaults.set("user@example.com", forKey: "username")
        defaults.set(true, forKey: "tailcat.desk-42")
        defaults.set(true, forKey: "savePassword")
        var secrets: [String: String] = [:]
        let tailcat = Tailcat(helper: helper, read: { secrets[$0] }, save: { secrets[$0] = $1 })
        var reads = 0
        var savedAccounts: [String] = []
        let keychain = Keychain.Operations(
            remove: { _ in XCTFail("Unexpected deletion"); return errSecSuccess },
            read: { _ in reads += 1; return "existing" },
            save: { _, account in savedAccounts.append(account); return true }
        )
        let controller = ConnectWindowController(defaults: defaults, keychain: keychain, tailcat: tailcat)
        defer { controller.close() }
        let content = try XCTUnwrap(controller.window?.contentView)
        func field(_ label: String) -> NSTextField? {
            visibleControls(in: content).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == label }
        }
        let password = try XCTUnwrap(field("Password"))
        XCTAssertEqual(password.stringValue, "existing")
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
        address.stringValue = "tcomFwWCCcjS5nKNqAod034nWoJZW0LZqDhhC8U_dKdnDRYQ8uNGFpGQEu"
        XCTAssertNil(field("Entra setup"))
        controller.connectClicked()
        XCTAssertEqual(attempts.first?.entraSetup, .azure)
        XCTAssertNotNil(attempts.first?.tunnel)
        XCTAssertEqual(attempts.first?.password, "")
        let options = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Options"
        })
        options.performClick(nil)
        let setup = try XCTUnwrap(field("Entra setup"))
        setup.stringValue = "public-setup"
        controller.connectClicked()
        var settings = try XCTUnwrap(attempts.last)
        XCTAssertEqual(settings.password, "")
        XCTAssertEqual(settings.domain, "")
        XCTAssertNotNil(settings.tunnel)
        XCTAssertEqual(settings.entraSetup, .enrolled("public-setup"))
        XCTAssertNil(defaults.string(forKey: "entraSetup.desk-42"))
        XCTAssertFalse(defaults.bool(forKey: "entraLogin." + settings.accountKey))
        XCTAssertThrowsError(try EntraRequest(host: settings.host, username: settings.username, setup: "invalid"))
        XCTAssertThrowsError(try RemoteSession(
            settings: settings,
            geometry: DesktopGeometry(screenFrame: CGRect(x: 0, y: 0, width: 800, height: 500), scale: 2),
            workArea: .init(x: 0, y: 0, width: 1600, height: 1000)
        ) { _ in XCTFail("Must not start RDP before sign-in completes") })
        XCTAssertThrowsError(try controller.verifyProfile(nil, for: settings))
        try controller.verifyProfile("account-one", for: settings)
        settings.entraProfileID = "account-one"
        controller.rememberEnrollment(for: settings)
        XCTAssertNoThrow(try controller.verifyProfile("account-one", for: settings))
        XCTAssertThrowsError(try controller.verifyProfile("reassigned", for: settings))
        XCTAssertEqual(setup.stringValue, "")
        let restored = ConnectWindowController(defaults: defaults, keychain: keychain, tailcat: tailcat)
        defer { restored.close() }
        restored.onConnect = { attempts.append($0) }
        restored.connectClicked()
        XCTAssertEqual(attempts.count, 3)
        XCTAssertEqual(attempts.last?.entraSetup, .enrolled("public-setup"))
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
        XCTAssertEqual(attempts.last?.entraSetup, .enrolled("public-setup"))
        XCTAssertEqual(attempts.last?.password, "")
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(savedAccounts.count, 1)
        XCTAssertTrue(defaults.bool(forKey: "savePassword"))
        let refresh = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSButton }.first {
            $0.title == "Refresh"
        })
        refresh.performClick(nil)
        controller.connectClicked()
        XCTAssertEqual(attempts.last?.entraSetup, .azure)
        XCTAssertEqual(defaults.string(forKey: "entraSetup.desk-42"), "public-setup")
        options.performClick(nil)
        if let path = ProcessInfo.processInfo.environment["KAFES_SNAPSHOT"] {
            controller.show(status: "")
            content.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".entra.png"))
        }
        let route = try XCTUnwrap(visibleControls(in: content).compactMap { $0 as? NSSegmentedControl }.first)
        route.selectedSegment = 0
        route.sendAction(route.action, to: route.target)
        XCTAssertNil(field("Entra setup"))
        XCTAssertNotNil(field("Password"))
        XCTAssertFalse(visibleControls(in: content).contains(toggle))
    }

    func testSavedTailcatNeverFallsBackToDirect() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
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

    /// Every control stays inside the window, even with a long error message.
    func testControlsFitInsideTheWindow() throws {
        let suite = "KafesTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("windows.example", forKey: "host")
        defaults.set(true, forKey: "tailcat.windows.example")
        let controller = ConnectWindowController(defaults: defaults)
        let window = try XCTUnwrap(controller.window)
        let content = try XCTUnwrap(window.contentView)
        controller.show(status: String(repeating: "The disconnection was initiated by the server. ", count: 3))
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
        if let path = ProcessInfo.processInfo.environment["KAFES_SNAPSHOT"],
           let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}
