import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import OpenHumanStore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanMailLive

/// Move to Inbox from a search untrashes or un-spams only when the search lists Trash or Spam, and asks the data source
/// which of them the query opens. These pin the live adapter (the store's own reading) and the fake used by the
/// action tests to the same answers, so neither can open a place the store's search keeps closed.
@Suite(.timeLimit(.minutes(1))) struct SearchPlacesParityTests {
    /// query → [trash, spam], as the store's search reads it
    static let table: [(String, [Bool])] = [
        ("in:trash", [true, false]),
        ("in:spam", [false, true]),
        ("in:anywhere", [true, true]),
        ("from:bob", [false, false]),
        ("NOT in:trash", [false, false]),
        ("NOT (in:spam)", [false, false]),
        ("{NOT in:trash}", [false, false]),
        ("-in:trash", [false, false]),
        ("-(in:spam OR in:trash)", [false, false]),
        ("from:(in:trash)", [false, false]),
        ("label:(in:spam x)", [false, false]),
        ("\"in:trash\"", [false, false]),
        ("in:\"trash\"", [true, false]),
        ("in:(trash)", [true, false]),
        ("subject:in:trash", [false, false]),
        ("label:trash", [false, false]),
        ("in:trash OR in:spam", [true, true]),
        ("(in:trash OR from:bob) budget", [true, false]),
        ("{in:spam label:x}", [false, true]),
        ("in:trash -from:bob", [true, false]),
        ("IN:TRASH", [true, false]),
        ("In:Spam", [false, true]),
        ("in:ANYWHERE", [true, true]),
        ("not in:trash", [true, false]),
        // The store opens Trash here although the query also excludes it; the action follows the store.
        ("in:anywhere -in:trash", [true, true]),
        ("(in:trash", [false, false]),
    ]

    static func pair(_ places: SearchPlaces) -> [Bool] { [places.trash, places.spam] }

    @Test func theLiveAdapterReadsTheQueryAsTheStoreSearchDoes() throws {
        let (store, _) = try OpenHumanStoreTesting.storeWithAccount()
        let adapter = MailStoreAdapter(store: store)
        for (query, expected) in Self.table {
            #expect(Self.pair(adapter.searchPlaces(query)) == expected, "\(query)")
            if let parsed = try? store.parseSearch(query) {
                #expect([parsed.includesTrash, parsed.includesSpam] == expected, "\(query)")
            } else {
                #expect(expected == [false, false], "\(query) is invalid, so it opens nothing")
            }
        }
    }

    @Test func theFakeAgreesWithTheStore() {
        let fake = FakeMailStore(corpus: .make(threadCount: 1, now: Date(timeIntervalSince1970: 1_790_000_000)))
        for (query, expected) in Self.table {
            #expect(Self.pair(fake.searchPlaces(query)) == expected, "\(query)")
        }
    }
}
