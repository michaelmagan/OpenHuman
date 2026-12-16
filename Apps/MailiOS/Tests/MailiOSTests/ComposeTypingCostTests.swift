import Foundation
import MailFakes
import MailFeatures
import MailModel
import MailRender
import Testing
import UIKit
@testable import OpenHumanMail

@MainActor
private struct TypingRig {
    let phone: PhoneMail
    let session: ComposeSession
    let view: ComposerTextView
    let coordinator: ComposerEditorView.Coordinator
    let reads: Counter

    final class Counter { var value = 0 }

    static func make(initial: String = "") async throws -> TypingRig {
        let phone = await loadedPhone()
        // The pause timer never fires inside these tests: only reads convert the body
        phone.compose.timing.bodySyncDelay = .seconds(3_600)
        phone.newMessage()
        let session = try #require(phone.composer)
        session.updateBody(ComposeSheet.document(initial))
        let view = ComposerTextView(bridge: AttributedBridge())
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
        let coordinator = ComposerEditorView.Coordinator(session: session, manager: phone.compose)
        view.delegate = coordinator
        coordinator.attach(view, formatBar: FormatBarModel(), touch: .light)
        coordinator.sync(view)
        let reads = Counter()
        coordinator.onDocumentRead = { reads.value += 1 }
        return TypingRig(phone: phone, session: session, view: view, coordinator: coordinator, reads: reads)
    }

    func type(_ text: String) {
        for character in text { view.insertText(String(character)) }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ComposeTypingCostTests {
    private static let longDraft = (0..<500).map { "Paragraph \($0) of a long draft." }.joined(separator: "\n")

    @Test func typingDoesNotConvertTheBodyUntilSomethingReadsIt() async throws {
        let rig = try await TypingRig.make(initial: Self.longDraft)
        rig.type(String(repeating: "x", count: 40))
        #expect(rig.reads.value == 0)
        _ = rig.session.document
        #expect(rig.reads.value == 1, "one conversion for the whole burst of typing")
        _ = rig.session.document
        #expect(rig.reads.value == 1, "nothing is pending, so a second read converts nothing")
    }

    @Test func aSendRightAfterTypingIncludesTheLastCharacter() async throws {
        let rig = try await TypingRig.make(initial: "Hello")
        rig.view.selectedRange = NSRange(location: rig.view.textStorage.length, length: 0)
        rig.type(" there!")
        let fields = rig.session.assembledFields()
        #expect(fields.bodyHTML.contains("Hello there!"), "\(fields.bodyHTML)")
        #expect(rig.reads.value == 1)
    }

    @Test func emptinessFollowsTheEditorWithoutConvertingTheBody() async throws {
        let rig = try await TypingRig.make()
        #expect(rig.session.isBodyEmpty)
        rig.type("  ")
        #expect(rig.session.isBodyEmpty, "whitespace alone is not a body")
        rig.type("a")
        #expect(!rig.session.isBodyEmpty)
        #expect(rig.reads.value == 0)
    }
}
