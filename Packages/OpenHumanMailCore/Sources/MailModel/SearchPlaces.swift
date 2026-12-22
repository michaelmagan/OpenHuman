/// The hidden places a search lists messages from. A search leaves out messages in Trash and Spam unless its query
/// opens them, so a listed conversation can hide such messages. The data source reads the query as its search does.
public struct SearchPlaces: Hashable, Sendable {
    public var trash: Bool
    public var spam: Bool

    public init(trash: Bool = false, spam: Bool = false) {
        self.trash = trash
        self.spam = spam
    }

    public static let none = SearchPlaces()
}
