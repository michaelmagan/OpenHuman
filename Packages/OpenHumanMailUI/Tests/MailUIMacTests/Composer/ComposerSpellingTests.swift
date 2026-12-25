import AppKit
import MailFakes
import MailFeatures
import MailModel
import OpenHumanCore
import Testing
@testable import MailUIMac

@MainActor
struct ComposerSpellingTests {
    @Test func aNewEditorHasTheSystemFeaturesButNoWritingTools() {
        let text = ComposerTextView.make()
        #expect(text.writingToolsBehavior == .none, "D1: off until allowed")
        #expect(text.isContinuousSpellCheckingEnabled && text.isAutomaticSpellingCorrectionEnabled)
        #expect(!text.isGrammarCheckingEnabled && text.isAutomaticLinkDetectionEnabled)
        #expect(text.textFlags == ComposeTextFlags.standard)
    }

    @Test func configureSetsEveryFlag() {
        let text = ComposerTextView.make()
        let flags = ComposeTextFlags(continuousSpelling: false, autocorrect: false, grammar: true, textReplacement: false,
                                     quoteSubstitution: false, dashSubstitution: true, writingTools: true)
        text.configure(with: flags)
        #expect(!text.isContinuousSpellCheckingEnabled && !text.isAutomaticSpellingCorrectionEnabled)
        #expect(text.isGrammarCheckingEnabled && !text.isAutomaticTextReplacementEnabled)
        #expect(!text.isAutomaticQuoteSubstitutionEnabled && text.isAutomaticDashSubstitutionEnabled)
        #expect(text.isAutomaticLinkDetectionEnabled)
        #expect(text.writingToolsBehavior == .complete)
        var off = flags
        off.writingTools = false
        text.configure(with: off)
        #expect(text.writingToolsBehavior == .none && text.textFlags == off)
    }

    @Test func theEditorFollowsTheEnvironmentsSettingsForItsAccount() async {
        let env = AppEnvironment.fake(corpus: .make(threadCount: 3, now: fixedNowForSpelling), featureFlags: FeatureFlags())
        #expect(env.compose.textSettings === env.composeText)
        let account = Account(id: AccountID(1), email: "robin@example.com", displayName: "Work", alias: nil, health: .active)
        env.composeText.allowWritingTools = true
        env.composeText.autocorrect = .off
        let text = ComposerTextView.make()
        text.configure(with: env.compose.textSettings.flags(for: account))
        #expect(text.writingToolsBehavior == .complete && !text.isAutomaticSpellingCorrectionEnabled)
    }

    @Test func correctionsTouchingProtectedTextAreDroppedAndMarksAreKept() {
        let body = "teh ;;teh {{frist_name}} write to teh@exmaple.com or https://exmaple.com/teh -- teh"
        let ns = body as NSString
        let plain = ns.range(of: "teh")
        let trigger = NSRange(location: ns.range(of: ";;teh").location + 2, length: 3)
        let variable = ns.range(of: "frist")
        let address = ns.range(of: "exmaple")
        let link = ns.range(of: "teh", options: [], range: NSRange(location: ns.range(of: "https").location,
                                                                     length: ns.length - ns.range(of: "https").location))
        let dash = ns.range(of: "--")
        let results: [NSTextCheckingResult] = [
            .correctionCheckingResult(range: plain, replacementString: "the"),
            .correctionCheckingResult(range: trigger, replacementString: "the"),
            .replacementCheckingResult(range: variable, replacementString: "first"),
            .correctionCheckingResult(range: address, replacementString: "example"),
            .correctionCheckingResult(range: link, replacementString: "the"),
            .dashCheckingResult(range: dash, replacementString: "–"),
            .spellCheckingResult(range: trigger),
        ]
        let kept = ComposerTextView.protecting(results, in: body as NSString)
        #expect(kept.map(\.range) == [plain, dash, trigger], "the plain word, the dash and the spelling mark stay")
    }

    @Test func aCorrectionSearchesOnlyItsOwnParagraphForProtectedText() throws {
        let filler = String(repeating: "Notes for ;;teh and teh@exmaple.com with {{frist}} at https://exmaple.com/teh\n",
                            count: 5_000)
        let edited = "I wrote teh word and ;;teh here\n"
        let body = filler + edited + filler + "last line"
        let ns = body as NSString
        let line = ns.range(of: edited)
        let plain = NSRange(location: line.location + 8, length: 3)
        let trigger = NSRange(location: line.location + 23, length: 3)
        #expect(ns.substring(with: plain) == "teh" && ns.substring(with: trigger) == "teh")
        let results: [NSTextCheckingResult] = [
            .correctionCheckingResult(range: plain, replacementString: "the"),
            .correctionCheckingResult(range: trigger, replacementString: "the"),
            .spellCheckingResult(range: NSRange(location: 8, length: 3)),
        ]
        let scope = try #require(ComposerTextView.protectedScope(for: results, in: ns))
        #expect(scope == line, "the edited paragraph, not the \(ns.length) characters of the draft")
        let kept = ComposerTextView.protecting(results, in: ns)
        #expect(kept.map(\.range) == [plain, results[2].range], "the trigger stays protected in its own paragraph")

        let quiet = ComposerTextView.protecting([.spellCheckingResult(range: plain)], in: ns)
        #expect(quiet.map(\.range) == [plain])
        #expect(ComposerTextView.protectedScope(for: [.spellCheckingResult(range: plain)], in: ns) == nil,
                "a batch with nothing to rewrite searches nothing")
    }

    @Test func everyComposerSharesOneSpellDocument() {
        let a = ComposerTextView.make()
        let b = ComposerTextView.make()
        #expect(a.spellCheckerDocumentTag == b.spellCheckerDocumentTag)
    }
}

private let fixedNowForSpelling = Date(timeIntervalSince1970: 1_791_000_000)
