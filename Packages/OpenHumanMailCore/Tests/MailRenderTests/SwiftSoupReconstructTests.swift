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
