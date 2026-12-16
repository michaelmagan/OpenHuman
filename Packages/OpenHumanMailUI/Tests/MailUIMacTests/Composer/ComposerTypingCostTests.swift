import AppKit
import MailFakes
import MailFeatures
import MailModel
import MailRender
import MailUI
import OpenHumanCore
import SwiftUI
import Testing
@testable import MailUIMac

@MainActor
private final class ChangeCounter: NSObject, NSTextViewDelegate {
    private(set) var changes = 0
    func textDidChange(_ notification: Notification) { changes += 1 }
}

private final class SendableCenter: @unchecked Sendable {
    let center: NotificationCenter
    init(_ center: NotificationCenter) { self.center = center }
    func postUndoAndRedo(object: AnyObject?) {
        center.post(name: .NSUndoManagerDidUndoChange, object: object)
        center.post(name: .NSUndoManagerDidRedoChange, object: object)
    }
}

@MainActor
@Suite(.serialized) struct ComposerTypingCostTests {
    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 700), styleMask: [.titled],
                          backing: .buffered, defer: false)

    init() { window.isReleasedWhenClosed = false }

    // A composer on screen whose body is read only when something needs it: the timer that reads it after typing
    // pauses never fires inside these tests
    private func composer() async throws -> (session: ComposeSession, text: ComposerTextView, host: NSView) {
        let env = AppEnvironment.fake(corpus: .small, options: .init(remoteAck: .immediate))
        env.router.start()
        try await until { env.router.list?.state == .loaded }
        let manager = env.compose
        manager.timing.bodySyncDelay = .seconds(3_600)
        let session = try #require(manager.openNew(placement: .modal))
        let host = NSHostingView(rootView: ComposerHostView(manager: manager).frame(width: 900, height: 700))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        window.contentView?.addSubview(host)
        host.layoutSubtreeIfNeeded()
        let text = try #require(ComposerTests.descendants(of: host).compactMap { $0 as? ComposerTextView }.first)
        return (session, text, host)
    }

    private func type(_ typed: String, into text: ComposerTextView) {
        for character in typed { text.insertText(String(character), replacementRange: text.selectedRange()) }
    }

    @Test func aTypingPauseReadsDatesOnlyInTheEditedParagraph() async throws {
        let text = ComposerTextView.make()
        text.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView?.addSubview(text)
        defer { text.removeFromSuperview() }
        let filler = String(repeating: "Status line with nothing in it to put on a calendar, only words.\n", count: 1_000)
        text.insertText(filler + "Can we talk Tuesday at 3pm about it?\nThanks",
                        replacementRange: NSRange(location: 0, length: 0))
        text.dateTimeZone = TimeZone(identifier: "America/New_York")
        await text.dateScanSettled()
        #expect(text.dateScans == 1)
        #expect(text.dateSpans.count == 1 && text.dateSpans.first?.words.contains("Tuesday") == true)
        #expect(text.lastDateScanLength == text.string.utf16.count, "the first scan reads the whole draft")
        let marks = text.dateMarkApplications

        text.setSelectedRange(NSRange(location: text.string.utf16.count, length: 0))
        text.insertText("!", replacementRange: text.selectedRange())
        text.scheduleDateScan(after: .zero)
        await text.dateScanSettled()
        #expect(text.dateScans == 2)
        #expect(text.lastDateScanLength == "Thanks!".utf16.count, "a pause reads only the paragraph typed in")
        #expect(text.dateMarkApplications == marks, "no date changed, so the underlines are left as they are")

        text.insertText("Hi,\n", replacementRange: NSRange(location: 0, length: 0))
        text.scheduleDateScan(after: .zero)
        await text.dateScanSettled()
        #expect(text.dateScans == 3)
        #expect(text.lastDateScanLength == "Hi,\n".utf16.count)
        let span = try #require(text.dateSpans.first)
        #expect((text.string as NSString).substring(with: span.range) == span.words, "the date moved with its text")
        #expect(text.dateMarkApplications == marks + 1, "and its underline was laid again")
    }

    @Test func typingInALongDraftConvertsTheBodyOnlyWhenItIsRead() async throws {
        let (session, text, host) = try await composer()
        defer { host.removeFromSuperview() }
        text.insertText(String(repeating: "A line from the long draft that came before.\n", count: 2_000),
                        replacementRange: NSRange(location: 0, length: 0))
        let before = text.documentReads
        let typed = "Thanks, Thursday at ten works for me."

        for (index, character) in typed.enumerated() {
            type(String(character), into: text)
            if index % 8 == 0 {
                // Let SwiftUI update the composer between keystrokes, as it does while someone types
                await Task.yield()
                host.layoutSubtreeIfNeeded()
            }
        }

        #expect(text.documentReads == before, "\(typed.count) keystrokes converted the body \(text.documentReads - before) times")
        #expect(session.plainText.hasSuffix(typed), "a read brings in the last keystroke")
        #expect(text.documentReads == before + 1)
        #expect(session.hasUserEdits && text.documentReads == before + 1)
    }

    @Test func whatIsSentHoldsTheLastKeystrokeAndThePicture() async throws {
        let (session, text, host) = try await composer()
        defer { host.removeFromSuperview() }
        let ref = try #require(session.addInlineImage(data: ComposerRichTextTests.pngData(), fileExtension: "png"))
        let editor = try #require(session.editor)
        #expect(editor.replaceText(in: editor.editorSelection, with: RichTextDocument(blocks: [.image(ref)])) != nil)
        text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0))
        type("Below the chart", into: text)

        let fields = session.assembledFields()

        #expect(fields.bodyHTML.contains("cid:\(ref.contentID)"))
        #expect(fields.bodyText?.contains("Below the chart") == true)
        #expect(fields.attachments.map(\.contentID) == [ref.contentID])
    }

    @Test func undoNoticesFromOtherThreadsAreIgnored() async throws {
        let center = SendableCenter(NotificationCenter())
        let text = ComposerTextView.make()
        text.undoNotifications = center.center
        let counter = ChangeCounter()
        text.delegate = counter
        text.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        window.contentView?.addSubview(text)
        defer { text.removeFromSuperview() }
        #expect(text.undoObservers.count == 2)

        await Task.detached { center.postUndoAndRedo(object: nil) }.value
        #expect(counter.changes == 0)

        let manager = try #require(text.undoManager)
        center.postUndoAndRedo(object: manager)
        #expect(counter.changes == 2, "this editor's own undo and redo still report like typing")
        center.postUndoAndRedo(object: UndoManager())
        #expect(counter.changes == 2, "another undo manager's are not this editor's")
    }

    @Test func undoObserversGoWithTheWindowAndTheView() async throws {
        let center = SendableCenter(NotificationCenter())
        let counter = ChangeCounter()
        let text = ComposerTextView.make()
        text.undoNotifications = center.center
        text.delegate = counter
        window.contentView?.addSubview(text)
        #expect(text.undoObservers.count == 2)
        text.removeFromSuperview()
        #expect(text.undoObservers.isEmpty)

        autoreleasepool {
            let spare = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300), styleMask: [.titled],
                                 backing: .buffered, defer: false)
            spare.isReleasedWhenClosed = false
            let other = ComposerTextView.make()
            other.undoNotifications = center.center
            other.delegate = counter
            spare.contentView?.addSubview(other)
            #expect(other.undoObservers.count == 2)
        }
        // The editor left with its window still around it; nothing it registered may act on later notices
        await Task.detached { center.postUndoAndRedo(object: nil) }.value
        center.postUndoAndRedo(object: nil)
        #expect(counter.changes == 0)
    }
}
