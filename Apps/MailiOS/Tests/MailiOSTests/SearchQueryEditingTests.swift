import MailFeatures
import Testing
@testable import OpenHumanMail

@Suite(.timeLimit(.minutes(1)))
struct SearchQueryEditingTests {
    @Test func togglingAddsAndRemovesAnOperator() {
        let added = SearchQueryEditing.toggling(.is, "unread", in: "invoice")
        #expect(added == "invoice is:unread ")
        #expect(SearchQueryEditing.isOn(.is, "unread", in: added))
        #expect(SearchQueryEditing.toggling(.is, "unread", in: added) == "invoice ")
    }

    @Test func anExclusivePlaceReplacesTheOldOne() {
        let result = SearchQueryEditing.toggling(.in, "sent", in: "in:inbox report", exclusive: true)
        #expect(result == "report in:sent ")
    }

    @Test func removingATokenKeepsTheRest() {
        let text = "from:ann budget label:\"Q4 plans\""
        let tokens = SearchSyntax.tokens(text)
        let label = tokens.first { $0.operator == .label }
        #expect(label != nil)
        #expect(SearchQueryEditing.removing(label!, from: text) == "from:ann budget ")
    }

    @Test func labelsWithSpacesAreQuoted() {
        #expect(SearchQueryEditing.toggling(.label, "Q4 plans", in: "") == "label:\"Q4 plans\" ")
    }
}
