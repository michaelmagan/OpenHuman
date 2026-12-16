import Foundation
import MailRender

/// List handling shared by the text-view bridges: pure functions that do not depend on AppKit or UIKit.
public enum ComposeListMarkers {
    /// The range of a paragraph's text after its leading `\t marker \t`, or the whole range when it has none.
    public static func droppingMarker(_ range: NSRange, in ns: NSString) -> NSRange {
        let line = ns.substring(with: range)
        guard line.hasPrefix("\t"), let second = line.dropFirst().firstIndex(of: "\t") else { return range }
        let skip = line.distance(from: line.startIndex, to: line.index(after: second))
        let utf16Skip = (String(line[..<line.index(line.startIndex, offsetBy: skip)]) as NSString).length
        return NSRange(location: range.location + utf16Skip, length: max(0, range.length - utf16Skip))
    }
}

/// Turns consecutive paragraphs that carry their enclosing list levels into nested `.list` blocks.
public enum ComposeListGrouping {
    public struct Entry<Level: AnyObject> {
        public var lists: [Level]
        public var content: [RichTextDocument.Block]
        /// A paragraph without a marker of its own: another paragraph of the item before it, not a new item.
        public var continuesItem: Bool

        public init(lists: [Level], content: [RichTextDocument.Block], continuesItem: Bool = false) {
            self.lists = lists
            self.content = content
            self.continuesItem = continuesItem
        }
    }

    /// `isOrdered` and `start` read a level's kind and its first item number.
    public static func block<Level: AnyObject>(_ entries: ArraySlice<Entry<Level>>, depth: Int,
                                               isOrdered: (Level) -> Bool,
                                               startingNumber: (Level) -> Int) -> RichTextDocument.Block {
        let own = entries.first.map { $0.lists[min(depth, $0.lists.count - 1)] }
        var items: [[RichTextDocument.Block]] = []
        var i = entries.startIndex
        while i < entries.endIndex {
            let entry = entries[i]
            guard entry.lists.count > depth + 1 else {
                if entry.continuesItem, !items.isEmpty {
                    items[items.count - 1].append(contentsOf: entry.content)
                } else {
                    items.append(entry.content)
                }
                i += 1
                continue
            }
            let nestedTop = entry.lists[depth + 1]
            var j = i
            while j < entries.endIndex, entries[j].lists.count > depth + 1, entries[j].lists[depth + 1] === nestedTop { j += 1 }
            if items.isEmpty { items.append([]) }
            // A bare marker line above a nested list is an item that starts with that list
            if items[items.count - 1] == [.paragraph([])] { items[items.count - 1] = [] }
            items[items.count - 1].append(block(entries[i..<j], depth: depth + 1, isOrdered: isOrdered,
                                                startingNumber: startingNumber))
            i = j
        }
        let ordered = own.map(isOrdered) ?? false
        return .list(ordered: ordered, items: items,
                     start: RichTextDocument.listStart(own.map(startingNumber), ordered: ordered))
    }
}
