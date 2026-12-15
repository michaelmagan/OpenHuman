import AppKit
import MailFakes
import MailFeatures
import MailModel
import MailUI
import OpenHumanCore
import SwiftUI
import Testing
@testable import MailUIMac

@MainActor
@Suite(.serialized) struct ComposerTriggerFastPathTests {
    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 700), styleMask: [.titled],
                          backing: .buffered, defer: false)

    init() { window.isReleasedWhenClosed = false }

    private func assertMentionEquivalent(_ text: String, caret: Int) {
        let fast = ComposerTriggerScanner.mentionPending(in: text as NSString, caret: caret)
        let reference = MentionTrigger.pending(in: text, caret: caret)
        #expect(fast?.range == reference?.range, "mention range mismatch at caret \(caret)")
        #expect(fast?.query == reference?.query, "mention query mismatch at caret \(caret)")
    }

    private func assertSnippetEquivalent(_ text: String, caret: Int, shortcuts: Set<String>) {
        let fastDetect = ComposerTriggerScanner.snippetDetect(in: text as NSString, caret: caret, shortcuts: shortcuts)
        let refDetect = SnippetTrigger.detect(in: text, caret: caret, shortcuts: shortcuts)
        #expect(fastDetect == refDetect, "snippet detect mismatch at caret \(caret)")

        let fastPending = ComposerTriggerScanner.snippetPendingQuery(in: text as NSString, caret: caret)
        let refPending = SnippetTrigger.pendingQuery(in: text, caret: caret)
        #expect(fastPending?.range == refPending?.range, "snippet pending range mismatch at caret \(caret)")
        #expect(fastPending?.query == refPending?.query, "snippet pending query mismatch at caret \(caret)")
    }

    @Test func mentionScannerMatchesReferenceAcrossShortLongAndUnicodeDrafts() {
        let exactLimit = "@" + String(repeating: "a", count: MentionTrigger.maxQueryLength)
        let overLimit = "@" + String(repeating: "a", count: MentionTrigger.maxQueryLength + 1)
        let samples = [
            "",
            "@",
            "+",
            "@a",
            "+bob",
            "Hello @alice",
            "(@alice",
            "[@alice",
            "foo@bar",
            "email+tag",
            "\u{00A0}@alice",
            "\u{2028}@alice",
            "\u{2029}@alice",
            "🎉 @alice",
            "Café @josé",
            "👋 +🎉bob_1-2.3's",
            exactLimit,
            overLimit,
        ]
        for sample in samples {
            let length = (sample as NSString).length
            for caret in [0, 1, max(0, length - 2), max(0, length - 1), length, length + 1] {
                assertMentionEquivalent(sample, caret: caret)
            }
        }
        // Explicitly verify exact boundary behavior around maxQueryLength.
        #expect(ComposerTriggerScanner.mentionPending(in: exactLimit as NSString, caret: (exactLimit as NSString).length) != nil)
        #expect(ComposerTriggerScanner.mentionPending(in: overLimit as NSString, caret: (overLimit as NSString).length) == nil)

        // Long 2,000-line draft with Unicode and triggers at start, middle, and end.
        let line = "Line with café and 🚀 emoji before prose.\n"
        let prefix = "@start " + String(repeating: line, count: 1_000)
        let middle = "Middle 🎉 @mid_user and +plus.name "
        let suffix = String(repeating: line, count: 1_000) + "[@end_user"
        let longDraft = prefix + middle + suffix
        let ns = longDraft as NSString
        let prefixLen = (prefix as NSString).length
        let midMentionEnd = prefixLen + ("Middle 🎉 @mid_user" as NSString).length
        let midPlusEnd = prefixLen + ("Middle 🎉 @mid_user and +plus.name" as NSString).length
        let probeOffsets = [
            0,
            6,
            7,
            prefixLen,
            midMentionEnd - 4,
            midMentionEnd,
            midMentionEnd + 1,
            midPlusEnd,
            midPlusEnd + 1,
            ns.length - 1,
            ns.length,
            ns.length + 1,
        ]
        for caret in probeOffsets {
            assertMentionEquivalent(longDraft, caret: caret)
        }
    }

    @Test func snippetScannerMatchesReferenceAcrossShortLongAndUnicodeDrafts() {
        let shortcuts: Set<String> = ["sig", "intro-1", "cal_link"]
        let samples = [
            "",
            ";",
            ";;",
            "hello ;;",
            "(;;",
            "foo;;",
            ";;sig ",
            ";;sig\t",
            ";;SIG ",
            ";;intro-1 ",
            ";;cal_link\t",
            ";;unknown ",
            "🎉 ;;sig ",
            "\u{00A0};;sig ",
            "\u{2028};;sig",
            ";;partial_query",
            "prose without triggers",
        ]
        for sample in samples {
            let length = (sample as NSString).length
            for caret in [0, 1, max(0, length - 2), max(0, length - 1), length, length + 1] {
                assertSnippetEquivalent(sample, caret: caret, shortcuts: shortcuts)
                assertSnippetEquivalent(sample, caret: caret, shortcuts: [])
            }
        }

        // Long 2,000-line draft with Unicode and snippet triggers at start, middle, and end.
        let line = "A long paragraph with résumé and ✨ details.\n"
        let prefix = ";; " + String(repeating: line, count: 1_000)
        let middle = "Check ;;sig and (;;intro-1\tnow "
        let suffix = String(repeating: line, count: 1_000) + ";;cal_link"
        let longDraft = prefix + middle + suffix
        let ns = longDraft as NSString
        let prefixLen = (prefix as NSString).length
        let sigEnd = prefixLen + ("Check ;;sig " as NSString).length
        let introEnd = prefixLen + ("Check ;;sig and (;;intro-1\t" as NSString).length
        let probeOffsets = [
            0,
            2,
            3,
            prefixLen + 8,
            sigEnd - 1,
            sigEnd,
            introEnd - 1,
            introEnd,
            ns.length - 2,
            ns.length,
            ns.length + 1,
        ]
        for caret in probeOffsets {
            assertSnippetEquivalent(longDraft, caret: caret, shortcuts: shortcuts)
        }
    }

    private func composer() async throws -> (env: AppEnvironment, session: ComposeSession, text: ComposerTextView, host: NSView) {
        let env = AppEnvironment.fake(corpus: .small, options: .init(remoteAck: .immediate))
        env.router.start()
        await awaitObserved("list loads") { env.router.list?.state == .loaded }
        let manager = env.compose
        manager.timing.bodySyncDelay = .seconds(3_600)
        let session = try #require(manager.openNew(placement: .modal))
        let host = NSHostingView(rootView: ComposerHostView(manager: manager).frame(width: 900, height: 700))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        window.contentView?.addSubview(host)
        host.layoutSubtreeIfNeeded()
        let text = try #require(ComposerTests.descendants(of: host).compactMap { $0 as? ComposerTextView }.first)
        return (env, session, text, host)
    }

    private func type(_ typed: String, into text: ComposerTextView) {
        for character in typed { text.insertText(String(character), replacementRange: text.selectedRange()) }
    }

    @Test func typingInALongDraftSkipsFullStringTriggerReadsForNormalAndSnippetKeystrokes() async throws {
        let (env, session, text, host) = try await composer()
        defer {
            host.removeFromSuperview()
            env.router.stop()
        }
        let coordinator = try #require(text.delegate as? ComposerEditor.Coordinator)

        let line = "A line from a long draft with 👋 emoji.\n"
        let body = String(repeating: line, count: 2_000)
        text.insertText(body, replacementRange: NSRange(location: 0, length: 0))
        let middle = (line as NSString).length * 1_000
        text.setSelectedRange(NSRange(location: middle, length: 0))
        let beforeFullReads = coordinator.fullTextTriggerReads
        let beforeDocReads = text.documentReads

        type("Normal prose with spaces and punctuation, no triggers. ", into: text)
        #expect(coordinator.fullTextTriggerReads == beforeFullReads)
        #expect(text.documentReads == beforeDocReads)

        // Snippet trigger (';;') opens the snippet picker and updates its query without bridging the full string.
        type(";;", into: text)
        #expect(session.snippetPicker != nil)
        type("sig", into: text)
        #expect(session.snippetPicker?.query == "sig")
        #expect(coordinator.fullTextTriggerReads == beforeFullReads)
        session.closeSnippetPicker()

        // Mention trigger ('@a') still bridges to update the mention range accurately, then normal typing stays zero-copy.
        type(" @a", into: text)
        let afterMention = coordinator.fullTextTriggerReads
        #expect(afterMention > beforeFullReads)

        type(" back to normal prose", into: text)
        #expect(coordinator.fullTextTriggerReads == afterMention)
    }

    @Test func publicOnTypedCallbackStillFiresWhenExplicitlySet() {
        let text = ComposerTextView.make()
        var received: [(String, Int)] = []
        text.onTyped = { received.append(($0, $1)) }
        text.insertText("hi", replacementRange: NSRange(location: 0, length: 0))
        #expect(received.count == 1)
        #expect(received[0].0 == "hi" && received[0].1 == 2)
    }
}
