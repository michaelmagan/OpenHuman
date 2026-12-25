import Foundation
import SwiftSoup
import Testing
@testable import MailRender

// Reconstructing active formatting elements used to share the original element's Attribute objects with every copy.
// Each copy added an owner that later copies rescanned, so these shapes took seconds to minutes at 80-300 KB.
// The copies must now carry their own attributes, with the same keys, values and serialization.

private func attributeIdentities(_ elements: [Element]) -> [ObjectIdentifier] {
    elements.flatMap { element in (element.getAttributes()?.asList() ?? []).map { ObjectIdentifier($0) } }
}

@Test func reconstructedFormattingElementsGetTheirOwnAttributes() throws {
    let paragraphs = 2_000
    let html = "<p><font face=\"Times &amp; Co\" nowrap>" + String(repeating: "<p>x", count: paragraphs)
    let fonts = try SwiftSoup.parse(html).select("font").array()
    #expect(fonts.count >= paragraphs)

    let identities = attributeIdentities(fonts)
    #expect(identities.count == 2 * fonts.count)
    #expect(Set(identities).count == identities.count)

    let first = try #require(fonts.first?.getAttributes())
    let last = try #require(fonts.last?.getAttributes())
    let firstHTML = try first.html()
    let lastHTML = try last.html()
    #expect(first.get(key: "face") == "Times & Co")
    #expect(last.get(key: "face") == "Times & Co")
    #expect(last.hasKey(key: "nowrap"))
    #expect(lastHTML == firstHTML)
}

@Test func limitedBoldDefinitionRunsDoNotShareAttributes() throws {
    let html = String(repeating: "<b x><dd>x", count: 2_000)
    let limited = NestingLimiter.limit(html, maxDepth: 60, maxTableDepth: 24).html
    let bolds = try SwiftSoup.parse(limited).select("b").array()
    #expect(!bolds.isEmpty)

    let identities = attributeIdentities(bolds)
    #expect(Set(identities).count == identities.count)
    for bold in bolds {
        #expect(bold.hasAttr("x"))
    }
}

// A wide element used to cost k² per copy: each attribute was put one by one, and every put rebuilt the key index.
// The copies are now stored in one step; check that they are complete, ordered, separate and still searchable.
@Test func wideReconstructedElementsKeepEveryAttribute() throws {
    let names = (0..<2_000).map { "a\($0)" }
    let html = "<p><font \(names.joined(separator: " ")) nowrap face=\"T &amp; C\">" + String(repeating: "<p>x", count: 200)
    let fonts = try SwiftSoup.parse(html).select("font").array()
    #expect(fonts.count == 201)

    let identities = attributeIdentities(fonts)
    #expect(identities.count == 2_002 * fonts.count)
    #expect(Set(identities).count == identities.count)

    let first = try #require(fonts.first?.getAttributes())
    let firstHTML = try first.html()
    for font in fonts {
        let attributes = try #require(font.getAttributes())
        let copyHTML = try attributes.html()
        #expect(copyHTML == firstHTML)
    }

    let last = try #require(fonts.last?.getAttributes())
    let keys = last.asList().map { $0.getKey() }
    #expect(keys == names + ["nowrap", "face"])
    let nowrap = try #require(last.asList().first { $0.getKey() == "nowrap" })
    #expect(nowrap.isBooleanAttribute())
    #expect(last.get(key: "face") == "T & C")
    #expect(last.get(key: "a1999") == "")
    #expect(last.hasKey(key: "a1000"))
    #expect(last.hasKeyIgnoreCase(key: "FACE"))

    // Later puts must find the copied keys through the rebuilt index, and must not reach the first element.
    try last.put("a5", "changed")
    try last.put("added", "new")
    #expect(last.get(key: "a5") == "changed")
    #expect(last.get(key: "added") == "new")
    #expect(last.size() == 2_003)
    #expect(first.get(key: "a5") == "")
    #expect(!first.hasKey(key: "added"))
}

@Test func adoptionAgencyCopyDoesNotShareAttributes() throws {
    let bolds = try SwiftSoup.parse("<b x title=\"T &amp; C\"><div>y</b>").select("b").array()
    #expect(bolds.count == 2)

    let identities = attributeIdentities(bolds)
    #expect(identities.count == 4)
    #expect(Set(identities).count == 4)

    let original = try #require(bolds.first?.getAttributes())
    let adopter = try #require(bolds.last?.getAttributes())
    let originalHTML = try original.html()
    let adopterHTML = try adopter.html()
    #expect(adopterHTML == originalHTML)
    let x = try #require(adopter.asList().first { $0.getKey() == "x" })
    #expect(x.isBooleanAttribute())

    try adopter.put("title", "changed")
    #expect(original.get(key: "title") == "T & C")
}

@Test func reconstructedCopiesKeepCaseInsensitiveLookups() throws {
    let parser = Parser.htmlParser()
    parser.settings(ParseSettings(true, true))
    let html = "<p><font Face=x DATA-A=1 b c d>" + String(repeating: "<p>x", count: 3)
    let fonts = try SwiftSoup.parse(html, "", parser).select("font").array()
    let last = try #require(fonts.last?.getAttributes())
    let firstHTML = try #require(fonts.first?.getAttributes()).html()
    let lastHTML = try last.html()
    #expect(lastHTML == firstHTML)
    #expect(last.hasKeyIgnoreCase(key: "face"))
    #expect(last.hasKeyIgnoreCase(key: "data-a"))
    let dataA = try last.getIgnoreCase(key: "data-a")
    #expect(dataA == "1")
    #expect(last.get(key: "Face") == "x")
}

// Repeated <html> and <body> start tags add only the attributes that are missing, ignoring case, in source order.
@Test func repeatedBodyAndHtmlTagsAddOnlyMissingAttributes() throws {
    let document = try SwiftSoup.parse("<html lang=en><body class=a id=x><body CLASS=b data-k=1 id=y><html lang=fr dir=rtl>")
    let body = try #require(document.body()?.getAttributes())
    let bodyHTML = try body.html()
    #expect(bodyHTML == " class=\"a\" id=\"x\" data-k=\"1\"")
    let root = try #require(document.select("html").first()?.getAttributes())
    let rootHTML = try root.html()
    #expect(rootHTML == " lang=\"en\" dir=\"rtl\"")

    let count = 2_000
    let many = "<body b0>" + (0..<count).map { "<body b\($0) c\($0)>" }.joined()
    let wideDocument = try SwiftSoup.parse(many)
    let wideBody = try #require(wideDocument.body()?.getAttributes())
    let keys = wideBody.asList().map { $0.getKey() }
    #expect(keys == ["b0", "c0"] + (1..<count).flatMap { ["b\($0)", "c\($0)"] })
    #expect(wideBody.hasKeyIgnoreCase(key: "C1999"))
}
