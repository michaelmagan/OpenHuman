import Foundation
import MailFeatures
import OpenHumanCloudSync
import OpenHumanCloudSyncAdapters
import OpenHumanCloudSyncTesting
import OpenHumanCore
import OpenHumanStore
import Testing

@Suite("Adapters on two devices")
struct AdapterSyncTests {
    // MARK: Splits

    @Test func splitEditsCrossInBothDirections() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)

        let split = try a.store.upsertSplit(account: a.account, id: nil, name: "Team", ruleText: "from:team@example.test",
                                            position: nil, enabled: true)
        await world.settle(a, b)
        #expect(try splitNames(b).contains("Team"))

        let onB = try #require(b.store.splits(account: b.account).first { $0.name == "Team" })
        world.later()
        _ = try b.store.upsertSplit(account: b.account, id: onB.id, name: "Team mail", ruleText: onB.ruleText,
                                    position: onB.position, enabled: false)
        await world.settle(a, b)
        let back = try #require(a.store.splits(account: a.account).first { $0.id == split })
        #expect(back.name == "Team mail" && back.enabled == false)

        world.later()
        try a.store.deleteSplit(split)
        await world.settle(a, b)
        #expect(try !splitNames(b).contains("Team mail"))
    }

    @Test func defaultSplitsAreOneRecordEverywhereAndNothingIsDeleted() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        func idsByName(_ node: Node) throws -> [String: String] {
            let ids = try node.store.splitSyncIDs(account: node.account)
            return Dictionary(uniqueKeysWithValues: try node.store.splits(account: node.account).map { ($0.name, ids[$0.id] ?? "") })
        }
        #expect(try idsByName(a) == idsByName(b), "every device derives the same ids for the default splits")

        await world.settle(a, b)

        #expect(try splitNames(a) == ["Calendar", "Important"])
        #expect(try splitNames(b) == ["Calendar", "Important"])
        let splits = world.records(.account(email: "me@example.test"), prefix: "split.")
        #expect(splits.isEmpty, "an untouched default split stays on its device; nothing is deleted for another device")
        // The setting that names the hidden Calendar split points at a split that exists on each device
        for node in [a, b] {
            let hidden = try node.store.setting(.hideSplitWhenEmpty, scope: .account(node.account))
            let calendar = try #require(node.store.splits(account: node.account).first { $0.name == "Calendar" })
            #expect(hidden == [calendar.id.rawValue])
        }
    }

    @Test func differentFieldsOfOneSplitBothSurvive() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        _ = try a.store.upsertSplit(account: a.account, id: nil, name: "Work", ruleText: "from:work.example.test", position: nil, enabled: true)
        await world.settle(a, b)

        let onA = try #require(a.store.splits(account: a.account).first { $0.name == "Work" })
        let onB = try #require(b.store.splits(account: b.account).first { $0.name == "Work" })
        world.later()
        _ = try a.store.upsertSplit(account: a.account, id: onA.id, name: "Work mail", ruleText: onA.ruleText, position: onA.position, enabled: true)
        world.later()
        _ = try b.store.upsertSplit(account: b.account, id: onB.id, name: "Work", ruleText: onB.ruleText, position: onB.position, enabled: false)
        await world.settle(a, b)

        for node in [a, b] {
            let split = try #require(node.store.splits(account: node.account).first { $0.id == onA.id })
            #expect(split.name == "Work mail" && split.enabled == false)
        }
    }

    // MARK: Rules

    @Test func theSameRuleMadeOfflineOnBothDevicesIsOneRule() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        let definition: (Node) throws -> ImportanceRuleDefinition = {
            ImportanceRuleDefinition(accountID: try $0.account, kind: .sender, value: "news@example.test", effect: .neverImportant)
        }
        _ = try a.store.addImportanceRule(definition(a))
        _ = try b.store.addImportanceRule(definition(b))
        await world.settle(a, b)

        for node in [a, b] {
            let rules = try node.store.importanceRules(account: nil).filter { $0.definition.value == "news@example.test" }
            #expect(rules.count == 1)
        }
        #expect(try a.store.importanceRuleSyncIDs(account: nil).values.sorted() == b.store.importanceRuleSyncIDs(account: nil).values.sorted())
        #expect(world.cloud.records(in: .account(email: "me@example.test")).filter { $0.id.name.hasPrefix("rule.") }.count == 1)
    }

    @Test func ruleEditsAndDeletesCross() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        let receipt = try a.store.addImportanceRule(ImportanceRuleDefinition(accountID: a.account, kind: .domain, value: "example.test",
                                                                              effect: .important))
        await world.settle(a, b)
        #expect(try b.store.importanceRules(account: nil).contains { $0.definition.value == "example.test" })
        let placementBefore = b.placement.withLock { $0.count }
        #expect(placementBefore > 0, "placement is recomputed after rules arrive")

        world.later()
        let onB = try #require(b.store.importanceRules(account: nil).first { $0.definition.value == "example.test" })
        var changed = onB.definition
        changed.effect = .neverImportant
        _ = try b.store.updateImportanceRule(onB.id, to: changed)
        await world.settle(a, b)
        let edited = try #require(a.store.importanceRules(account: nil).first { $0.id == receipt.ruleIDs[0] })
        #expect(edited.definition.effect == .neverImportant)

        world.later()
        _ = try a.store.deleteImportanceRules([edited.id])
        await world.settle(a, b)
        #expect(try b.store.importanceRules(account: nil).allSatisfy { $0.definition.value != "example.test" })
    }

    // MARK: Snippets

    @Test func snippetsAndTheirFilesCross() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        let bytes = Data("synthetic attachment".utf8)
        let file = try a.store.storeSnippetAttachment(data: bytes, filename: "notes.txt", mimeType: "text/plain")
        try a.store.upsertSnippet(SnippetItem(id: "snip-1", accountID: try a.account, name: "Intro", shortcut: ";hi", subject: "Hello",
                                              bodyHTML: "<p>Hi</p>", variables: [SnippetVariable(name: "name", defaultValue: "there")],
                                              useCount: 3, to: [EmailAddress(name: "Dana", email: "dana@example.test")],
                                              attachments: [file]))
        await world.settle(a, b)

        let received = try #require(b.store.snippets(account: nil).first { $0.name == "Intro" })
        #expect(received.bodyHTML == "<p>Hi</p>" && received.useCount == 0 && received.attachments == [file])
        #expect(received.to == [EmailAddress(name: "Dana", email: "dana@example.test")])
        let url = try #require(b.store.location.snippetFileURL(file))
        #expect(try Data(contentsOf: url) == bytes)

        world.later()
        try a.store.deleteSnippet(id: "snip-1")
        await world.settle(a, b)
        #expect(try b.store.snippets(account: nil).isEmpty)
    }

    // MARK: Settings

    @Test func storeAndDefaultsSettingsCrossAndDeviceLocalOnesDoNot() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)

        try a.store.setSetting(.undoSendSeconds, 30, scope: .global)
        try a.store.setSetting(.remoteImages, "allow", scope: .account(a.account))
        try a.settings.write(.bool(false), forKey: "compose.auto_lists")
        try a.store.setSetting(.pollIntervalSeconds, 5, scope: .global)
        await world.settle(a, b)

        #expect(try b.store.setting(.undoSendSeconds, scope: .global) == 30)
        #expect(try b.store.setting(.remoteImages, scope: .account(b.account)) == "allow")
        #expect(try b.settings.value(forKey: "compose.auto_lists") == .bool(false))
        #expect(try b.store.setting(.pollIntervalSeconds, scope: .global) == SettingKey<Int>.pollIntervalSeconds.defaultValue,
                "a device-local key never syncs")
        let names = world.cloud.records(in: .app).map(\.id.name) + world.cloud.records(in: .account(email: "me@example.test")).map(\.id.name)
        #expect(!names.contains { $0.contains("poll_interval") })
    }

    @Test func aSettingForAnAccountMissingHereWaitsForTheAccount() async throws {
        let world = World()
        let a = try await world.node("A")
        _ = try a.store.addAccount(email: "other@example.test", displayName: nil, scopes: [])
        let b = try await world.node("B")
        let other = try #require(a.store.accounts().first { $0.email == "other@example.test" }).id
        try a.store.setSetting(.remoteImages, "allow", scope: .account(other))
        await world.settle(a, b)
        #expect(try b.store.accounts().count == 1)

        let added = try b.store.addAccount(email: "other@example.test", displayName: nil, scopes: [])
        await world.settle(a, b)
        #expect(try b.store.setting(.remoteImages, scope: .account(added)) == "allow")
        // Removing an account here must not delete its data for the other device
        try b.store.removeAccountData(added) { _ in }
        await world.settle(a, b)
        #expect(try a.store.setting(.remoteImages, scope: .account(other)) == "allow")
    }

    @Test func aThemeThatIsUnknownHereFallsBackToTheDefault() async throws {
        let world = World()
        let a = try await world.node("A")
        let remote = ThemeFixture.preferencesData(light: "custom.sunrise")
        try a.settings.write(.data(remote), forKey: ThemeFixture.key)
        let b = try await world.node("B")
        await world.settle(a, b)
        let received = try #require(try b.settings.value(forKey: ThemeFixture.key))
        guard case .data(let data) = received else { Issue.record("not data"); return }
        #expect(ThemeFixture.lightID(data) == ThemeFixture.defaultLightID)
    }

    // MARK: Echo, launch scan, sources

    @Test func anAppliedChangeIsNotUploadedAgain() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        _ = try a.store.upsertSplit(account: a.account, id: nil, name: "Echo", ruleText: "from:echo.example.test", position: nil, enabled: true)
        try a.store.setSetting(.undoSendSeconds, 12, scope: .global)
        await a.sync()
        world.keychain.deliver()
        _ = await b.engine.fetch()
        await b.reconciler.reconcile()
        #expect(await b.engine.pendingUploadCount() == 0)
        #expect(try splitNames(b).contains("Echo"))
    }

    @Test func anEditMadeWhileTheAppWasClosedIsFoundByTheLaunchScan() async throws {
        let world = World()
        let a = try await world.node("A")
        let b = try await world.node("B")
        await world.settle(a, b)
        // Another process (the command line tool) writes to the store; no observer of A runs
        try a.store.setSetting(.undoSendSeconds, 45, scope: .global)
        _ = try a.store.addImportanceRule(ImportanceRuleDefinition(accountID: nil, kind: .keyword, value: "invoice", effect: .important))
        #expect(try b.store.setting(.undoSendSeconds, scope: .global) != 45)
        await world.settle(a, b) // the first reconcile of a launch
        #expect(try b.store.setting(.undoSendSeconds, scope: .global) == 45)
        #expect(try b.store.importanceRules(account: nil).contains { $0.definition.value == "invoice" })
    }

    @Test func aRemoteValueIsNotOverwrittenByTheDefaultOfAFreshDevice() async throws {
        let world = World()
        let a = try await world.node("A")
        try a.store.setSetting(.undoSendSeconds, 40, scope: .global)
        await a.sync()
        world.keychain.deliver()
        let b = try await world.node("B")
        await world.settle(a, b)
        #expect(try a.store.setting(.undoSendSeconds, scope: .global) == 40)
        #expect(try b.store.setting(.undoSendSeconds, scope: .global) == 40)
    }

    @Test func adaptersNeverTouchTheQueueTheLeaseOrTheChangeFeed() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/OpenHumanCloudSyncAdapters")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for banned in ["pending_operations", "sync_lease", "change_feed", "acquireLease", "enqueue"] {
                #expect(!text.contains(banned), "\(file.lastPathComponent) mentions \(banned)")
            }
        }
    }
}
