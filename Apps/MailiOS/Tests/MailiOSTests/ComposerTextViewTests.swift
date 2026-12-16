import Foundation
import MailFeatures
import MailModel
import MailRender
import Testing
import UIKit
@testable import OpenHumanMail


private func text(_ string: String, _ marks: Doc.Marks = []) -> Doc.Block { .paragraph([.text(string, marks)]) }

@MainActor
private final class ChangeProbe: NSObject, UITextViewDelegate {
    var changes = 0
    func textViewDidChange(_ textView: UITextView) { changes += 1 }
}

@MainActor
private func editor(_ document: Doc = Doc()) -> ComposerTextView {
    let view = ComposerTextView(bridge: AttributedBridge())
    view.frame = CGRect(x: 0, y: 0, width: 320, height: 600)
    view.load(document)
    return view
}

@MainActor
private func caretAtEnd(_ view: ComposerTextView) {
    view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
}

private func firstList(_ document: Doc) -> (ordered: Bool, items: [[Doc.Block]])? {
    for block in document.blocks {
        if case .list(let ordered, let items, _) = block { return (ordered, items) }
    }
    return nil
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ComposerTextViewTests {
    @Test func loadingADocumentAndReadingItBackChangesNothing() {
        let document = Doc(blocks: [text("Hello "), text("world", .bold)]).normalized
        #expect(editor(document).document == document)
    }

    @Test func loadingDoesNotReportAnEdit() {
        let view = ComposerTextView(bridge: AttributedBridge())
        let probe = ChangeProbe()
        view.delegate = probe
        view.load(Doc(blocks: [text("draft")]))
        #expect(probe.changes == 0)
    }

    @Test func dashAndSpaceStartABulletedList() {
        let view = editor()
        view.insertText("-")
        view.insertText(" ")
        let list = firstList(view.document)
        #expect(list?.ordered == false)
        #expect(list?.items.count == 1)
    }

    @Test func numberAndSpaceStartANumberedList() {
        let view = editor()
        view.insertText("1")
        view.insertText(".")
        view.insertText(" ")
        #expect(firstList(view.document)?.ordered == true)
    }

    @Test func returnInAListItemAddsAnItemAndReturnOnAnEmptyOneLeavesTheList() {
        let view = editor(Doc(blocks: [.list(ordered: true, items: [[text("a")]])]))
        caretAtEnd(view)
        view.insertText("\n")
        #expect(firstList(view.document)?.items.count == 2)
        view.insertText("\n")
        #expect(firstList(view.document)?.items.count == 1)
    }

    @Test func switchingNumberedListOffRestoresAParagraph() {
        let view = editor(Doc(blocks: [text("one")]))
        view.selectedRange = NSRange(location: 0, length: 0)
        view.apply(.numberedList)
        #expect(firstList(view.document)?.ordered == true)
        view.apply(.numberedList)
        #expect(firstList(view.document) == nil)
        #expect(view.document == Doc(blocks: [text("one")]))
    }

    @Test func indentNestsAnItemUnderItsPredecessorAndOutdentBringsItBack() {
        let view = editor(Doc(blocks: [.list(ordered: false, items: [[text("a")], [text("b")]])]))
        view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
        view.changeListLevel(outdent: false)
        guard case .list(_, let nested, _)? = view.document.blocks.first else {
            Issue.record("expected a list")
            return
        }
        #expect(nested.count == 1)
        view.changeListLevel(outdent: true)
        #expect(firstList(view.document)?.items.count == 2)
    }

    @Test func formatCommandsToggleMarksOnTheSelection() {
        let view = editor(Doc(blocks: [text("hello")]))
        view.selectedRange = NSRange(location: 0, length: 5)
        let marks: [(ComposeFormatCommand, Doc.Marks)] = [(.bold, .bold), (.italic, .italic), (.underline, .underline),
                                                         (.strikethrough, .strikethrough)]
        for (command, mark) in marks {
            view.apply(command)
            #expect(view.document == Doc(blocks: [text("hello", mark)]), "\(command)")
            #expect(view.formatState.isActive(command))
            view.apply(command)
            #expect(view.document == Doc(blocks: [text("hello")]), "\(command) off")
        }
    }

    @Test func clearFormattingRemovesMarksButKeepsTheLink() {
        let url = URL(string: "https://example.com")!
        let view = editor(Doc(blocks: [.paragraph([.link(url, [.text("site", [.bold, .italic])])])]))
        view.selectedRange = NSRange(location: 0, length: view.textStorage.length)
        view.apply(.clearFormatting)
        #expect(view.document == Doc(blocks: [.paragraph([.link(url, [.text("site", [])])])]))
    }

    @Test func quoteTogglesOnAndOffForTheParagraph() {
        let view = editor(Doc(blocks: [text("said")]))
        view.selectedRange = NSRange(location: 0, length: 0)
        view.apply(.quote)
        #expect(view.document == Doc(blocks: [.quote([text("said")])]))
        #expect(view.formatState.isQuote)
        view.apply(.quote)
        #expect(view.document == Doc(blocks: [text("said")]))
    }

    @Test func linkingTheSelectionAndRemovingTheLink() {
        let view = editor(Doc(blocks: [text("site")]))
        view.selectedRange = NSRange(location: 0, length: 4)
        let url = URL(string: "https://example.com")!
        view.setLink(url)
        #expect(view.document == Doc(blocks: [.paragraph([.link(url, [.text("site", [])])])]))
        #expect(view.currentLink == url)
        view.setLink(nil)
        #expect(view.document == Doc(blocks: [text("site")]))
    }

    @Test func theFormatStateFollowsTheSelection() {
        let view = editor(Doc(blocks: [.paragraph([.text("plain ", []), .text("bold", .bold)])]))
        view.selectedRange = NSRange(location: 0, length: 3)
        #expect(!view.formatState.marks.contains(.bold))
        view.selectedRange = NSRange(location: 7, length: 2)
        #expect(view.formatState.marks.contains(.bold))
        #expect(view.formatState.hasSelection)
    }

    @Test func theNormalizerStripsColourAndSizeButKeepsMarks() {
        let view = editor()
        let styled = NSAttributedString(string: "pasted", attributes: [
            .font: UIFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: UIColor.red,
        ])
        view.textStorage.setAttributedString(styled)
        view.normalizeAttributes(in: NSRange(location: 0, length: view.textStorage.length))
        #expect(view.document == Doc(blocks: [text("pasted", .bold)]))
        let attrs = view.textStorage.attributes(at: 0, effectiveRange: nil)
        #expect((attrs[.foregroundColor] as? UIColor) == view.bridge.textColor)
        #expect((attrs[.font] as? UIFont)?.pointSize == view.bridge.font.pointSize)
    }

    @Test func replacingARangeWithADocumentPlacesAndSelectsIt() {
        let view = editor(Doc(blocks: [text("before after")]))
        let list = Doc(blocks: [.list(ordered: false, items: [[text("x")], [text("y")]])])
        let placed = view.replaceText(in: NSRange(location: 6, length: 0), with: list)
        #expect(placed?.location == 6)
        #expect(firstList(view.document)?.items.count == 2)
    }

    @Test func replacingARangeWithTextKeepsTheRest() {
        let view = editor(Doc(blocks: [text("one two three")]))
        #expect(view.replaceText(in: NSRange(location: 4, length: 3), with: "2"))
        #expect(view.document == Doc(blocks: [text("one 2 three")]))
    }

    @Test func aPlainTextEditorTurnsListsIntoDashLines() {
        let view = editor(Doc(blocks: [text("- a")]))
        view.isPlainTextMode = true
        caretAtEnd(view)
        view.insertText("\n")
        #expect(view.textStorage.string == "- a\n- ")
    }

    @Test func aReloadWithUndoReplacesTheTextAsOneEdit() {
        let view = editor(Doc(blocks: [text("mine")]))
        view.load(Doc(blocks: [text("theirs")]), keepingUndo: true)
        #expect(view.document == Doc(blocks: [text("theirs")]))
    }

    @Test func insertingAPictureAddsItAsItsOwnBlock() {
        let view = editor(Doc(blocks: [text("ab")]))
        view.selectedRange = NSRange(location: 1, length: 0)
        let ref = InlineImageRef(contentID: "p@example.com", width: 80, height: 40)
        view.insertPasted(Doc(blocks: [.image(ref)]))
        #expect(view.document.blocks.contains(.image(ref)))
        #expect(view.document.inlineImageIDs == ["p@example.com"])
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PhotoImportTests {
    private func picture(width: CGFloat, height: CGFloat, opaque: Bool = true) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = opaque
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    @Test func aLargePictureIsScaledToTheLongEdge() {
        let scaled = PhotoImport.scaled(picture(width: 4096, height: 1024), maxLongEdge: PhotoImport.maxLongEdge)
        #expect(scaled.size == CGSize(width: 2048, height: 512))
    }

    @Test func aSmallPictureIsNotScaledUp() {
        let small = picture(width: 100, height: 50)
        #expect(PhotoImport.scaled(small, maxLongEdge: PhotoImport.maxLongEdge).size == CGSize(width: 100, height: 50))
    }

    @Test func smallPNGBytesPassThroughUnchanged() throws {
        let data = try #require(picture(width: 64, height: 64).pngData())
        let prepared = try #require(PhotoImport.prepare(data: data))
        #expect(prepared.fileExtension == "png")
        #expect(prepared.data == data)
    }

    @Test func aLargeJPEGIsRedrawnWithinTheLimit() throws {
        let data = try #require(picture(width: 3000, height: 1500).jpegData(compressionQuality: 0.9))
        let prepared = try #require(PhotoImport.prepare(data: data))
        #expect(prepared.fileExtension == "jpg")
        let image = try #require(UIImage(data: prepared.data))
        #expect(max(image.size.width, image.size.height) <= PhotoImport.maxLongEdge)
    }

    @Test func nonImageBytesAreRefused() {
        #expect(PhotoImport.prepare(data: Data("not a picture".utf8)) == nil)
    }

    @Test func everyOutputExtensionCanGoInline() throws {
        for image in [picture(width: 10, height: 10), picture(width: 3000, height: 100)] {
            let prepared = try #require(PhotoImport.prepare(image: image))
            #expect(InlineImages.fileExtensions.contains(prepared.fileExtension))
        }
    }
}
