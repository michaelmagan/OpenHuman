import Foundation
import MailFakes
import MailFeatures
import MailModel
import OpenHumanCore
import Testing
@testable import OpenHumanMail

/// The models behind the phone's inbox-configuration pages, driven the way the pages drive them, on the fake store.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct InboxSettingsModelTests {
    private func environment() -> AppEnvironment {
        AppEnvironment.fake(corpus: .small, options: .init(remoteAck: .immediate))
    }

    @Test func theSplitEditorCountsMatchesWhileTheRuleIsTyped() async {
        let model = SplitSettingsModel(environment: environment())
        model.start()
        await untilObserved { model.account != nil && !model.splits.isEmpty }
        model.beginAdd()
        model.draft?.ruleText = "from:(nobody-at-all@nowhere.invalid)"
        model.updatePreview()
        await untilObserved { model.preview == "Matches 0 conversations" }
        model.draft?.ruleText = "is:important"
        model.updatePreview()
        await untilObserved { model.preview?.hasPrefix("Matches") == true && model.preview != "Matches 0 conversations" }
        model.cancelEdit()
        #expect(model.preview == nil && model.draft == nil)
    }

    @Test func anImportanceRuleCanBeAddedEditedAndDeleted() async throws {
        let model = ImportanceSettingsModel(environment: environment())
        model.start()
        await untilObserved { model.account != nil && model.hasLoaded }
        model.beginAdd()
        model.draft?.match = .domain
        model.draft?.effect = .neverImportant
        model.draft?.value = "Example.com"
        #expect(model.canSave)
        await model.save()
        await untilObserved { model.rules.count == 1 }
        #expect(model.rules.first?.kind == .neverDomain && model.rules.first?.value == "example.com")

        let row = try #require(model.groups.first?.rows.first)
        model.beginEdit(row)
        model.draft?.effect = .important
        await model.save()
        await untilObserved { model.rules.first?.kind == .alwaysDomain }
        #expect(model.rules.count == 1)

        let edited = try #require(model.groups.first?.rows.first)
        await model.delete(edited)
        await untilObserved { model.rules.isEmpty }
    }

    @Test func aBadImportanceValueIsRefusedInWords() async {
        let model = ImportanceSettingsModel(environment: environment())
        model.start()
        await untilObserved { model.account != nil && model.hasLoaded }
        model.beginAdd(.sender)
        model.draft?.value = "not an address"
        #expect(model.draftCheck?.isProblem == true)
        await model.save()
        #expect(model.errorMessage != nil, "Save refuses in words, and the rule list stays empty")
        #expect(model.rules.isEmpty)
    }

    @Test func aSenderCanBeBlockedAndUnblocked() async throws {
        let model = BlockedSettingsModel(environment: environment())
        model.start()
        await untilObserved { model.account != nil && model.hasLoaded }
        #expect(model.canEdit)
        model.newValue = "someone@example.com"
        await model.addTyped()
        await untilObserved { model.rules.count == 1 }
        #expect(model.errorMessage == nil)
        model.newValue = "someone@example.com"
        await model.addTyped()
        #expect(model.errorMessage?.contains("already blocked") == true)
        await model.unblock(try #require(model.rules.first))
        await untilObserved { model.rules.isEmpty }
        model.newValue = "not valid"
        await model.addTyped()
        #expect(model.errorMessage != nil)
    }

    @Test func snippetsExportAndImportOnAnotherStore() async throws {
        let source = environment()
        let sourceStore = try #require(source.data as? FakeMailStore)
        _ = try await sourceStore.upsertSnippet(SnippetInfo(account: nil, name: "Sign-off", shortcut: "so", subject: nil,
                                                            bodyHTML: SnippetBody.html(fromPlain: "Thanks, {{first_name}}."),
                                                            variables: []))
        let file = try await SnippetTransferModel(environment: source).export()
        let json = try #require(String(data: file, encoding: .utf8))
        #expect(json.contains("Sign-off"))

        let target = environment()
        let targetStore = try #require(target.data as? FakeMailStore)
        let transfer = SnippetTransferModel(environment: target)
        let preview = try await transfer.prepareImport(file)
        #expect(preview.toAdd == 1 && preview.storedItemsNote == nil)
        var before: [SnippetInfo] = []
        for try await list in targetStore.snippets(nil) { before = list; break }
        #expect(!before.contains { $0.name == "Sign-off" }, "the preview writes nothing")
        #expect(await transfer.applyImport().hasPrefix("Imported "))
        var after: [SnippetInfo] = []
        for try await list in targetStore.snippets(nil) { after = list; break }
        #expect(after.count == before.count + 1)
        #expect(after.contains { $0.name == "Sign-off" && $0.shortcut == "so" })
    }

    @Test func aFileThatIsNotSnippetsIsRefused() async {
        let transfer = SnippetTransferModel(environment: environment())
        await #expect(throws: (any Error).self) { _ = try await transfer.prepareImport(Data("{}".utf8)) }
    }
}
