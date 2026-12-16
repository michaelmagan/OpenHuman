import Foundation

public enum AITextDiff {
    public enum Kind: Sendable, Hashable { case kept, inserted, deleted }

    public struct Segment: Sendable, Hashable {
        public let kind: Kind
        public let text: String
    }

    static let maxTokens = 600

    public static func segments(from old: String, to new: String) -> [Segment] {
        if old == new { return old.isEmpty ? [] : [Segment(kind: .kept, text: old)] }
        if old.isEmpty { return [Segment(kind: .inserted, text: new)] }
        if new.isEmpty { return [Segment(kind: .deleted, text: old)] }
        let a = tokens(old), b = tokens(new)
        guard a.count <= maxTokens, b.count <= maxTokens else {
            return merge([Segment(kind: .deleted, text: old), Segment(kind: .inserted, text: new)].filter { !$0.text.isEmpty })
        }
        var prefix = 0
        let sharedLimit = min(a.count, b.count)
        while prefix < sharedLimit, a[prefix] == b[prefix] { prefix += 1 }
        let m = a.count - prefix
        let n = b.count - prefix
        var out: [Segment] = []
        out.reserveCapacity(max(m, n) + 1)
        if prefix > 0 {
            out.append(Segment(kind: .kept, text: a[..<prefix].joined()))
        }
        if m == 0 {
            if n > 0 { out.append(Segment(kind: .inserted, text: b[prefix...].joined())) }
            return merge(out)
        }
        if n == 0 {
            out.append(Segment(kind: .deleted, text: a[prefix...].joined()))
            return merge(out)
        }
        let strideWidth = n + 1
        var lengths = [Int](repeating: 0, count: (m + 1) * strideWidth)
        for i in stride(from: m - 1, through: 0, by: -1) {
            let ai = a[prefix + i]
            let row = i * strideWidth
            let nextRow = (i + 1) * strideWidth
            for j in stride(from: n - 1, through: 0, by: -1) {
                lengths[row + j] = ai == b[prefix + j]
                    ? lengths[nextRow + j + 1] + 1
                    : max(lengths[nextRow + j], lengths[row + j + 1])
            }
        }
        var i = 0, j = 0
        while i < m, j < n {
            if a[prefix + i] == b[prefix + j] {
                out.append(Segment(kind: .kept, text: a[prefix + i])); i += 1; j += 1
            } else if lengths[(i + 1) * strideWidth + j] >= lengths[i * strideWidth + j + 1] {
                out.append(Segment(kind: .deleted, text: a[prefix + i])); i += 1
            } else {
                out.append(Segment(kind: .inserted, text: b[prefix + j])); j += 1
            }
        }
        while i < m { out.append(Segment(kind: .deleted, text: a[prefix + i])); i += 1 }
        while j < n { out.append(Segment(kind: .inserted, text: b[prefix + j])); j += 1 }
        return merge(out)
    }

    static func tokens(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        var inSpace = false
        for character in text {
            if character.isWhitespace {
                inSpace = true
                current.append(character)
            } else {
                if inSpace, !current.isEmpty {
                    out.append(current)
                    current = ""
                }
                inSpace = false
                current.append(character)
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    static func merge(_ segments: [Segment]) -> [Segment] {
        var out: [Segment] = []
        var pendingKind: Kind?
        var pendingText = ""
        for segment in segments {
            if let kind = pendingKind, kind == segment.kind {
                pendingText += segment.text
            } else {
                if let kind = pendingKind {
                    out.append(Segment(kind: kind, text: pendingText))
                }
                pendingKind = segment.kind
                pendingText = segment.text
            }
        }
        if let kind = pendingKind {
            out.append(Segment(kind: kind, text: pendingText))
        }
        return out
    }
}
