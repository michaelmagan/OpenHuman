import MailModel
import Testing

@Suite struct SearchScopeTests {
    /// [trash, spam]
    func scope(_ query: String) -> [Bool] {
        let s = SearchScope(query)
        return [s.trash, s.spam]
    }

    @Test func aPlainSearchOpensNeither() {
        for query in ["from:bob", "", "in:inbox budget", "in:all report", "label:trash", "trash spam anywhere",
                      "subject:in:trash", "\"in:trash\"", "-in:trash", "-in:anywhere from:bob", "-(in:spam OR in:trash)",
                      "-{in:trash in:spam}"] {
            #expect(scope(query) == [false, false], "\(query)")
        }
    }

    @Test func namedPlacesOpen() {
        #expect(scope("in:trash from:bob") == [true, false])
        #expect(scope("IN:Spam") == [false, true])
        #expect(scope("from:bob in:anywhere") == [true, true])
        #expect(scope("(in:trash OR in:spam) budget") == [true, true])
        #expect(scope("{in:trash label:x}") == [true, false])
        #expect(scope("- in:trash") == [true, false], "a lone dash negates nothing")
        #expect(scope("-from:bob in:spam") == [false, true])
        #expect(scope("\"quoted\" in:trash") == [true, false])
    }
}
