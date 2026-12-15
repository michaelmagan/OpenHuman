import Foundation

public enum Chunker {
    enum Level: Int, CaseIterable {
        case paragraph, line, sentence, word, character
    }

    public static func split(_ text: String, fits: (String) async -> Bool) async throws -> [String] {
        let pieces: [String]
        if try await probe(text, fits: fits) {
            pieces = [text]
        } else {
            pieces = try await splitRejected(text, level: .paragraph, fits: fits)
        }
        let nonblank = pieces.filter { !$0.allSatisfy(\.isWhitespace) }
        try Task.checkCancellation()
        return nonblank
    }

    private static func probe(_ candidate: String, fits: (String) async -> Bool) async throws -> Bool {
        try Task.checkCancellation()
        let accepted = await fits(candidate)
        try Task.checkCancellation()
        return accepted
    }

    private static func splitRejected(_ text: String, level: Level, fits: (String) async -> Bool) async throws -> [String] {
        try Task.checkCancellation()
        guard let next = Level(rawValue: level.rawValue + 1) else { return try await hardSplit(text, fits: fits) }
        let units = try segment(text, level: level)
        if units.count <= 1 { return try await splitRejected(text, level: next, fits: fits) }

        var pieces: [String] = []
        var start = 0
        while start < units.count {
            func run(_ end: Int) -> String {
                if end == start + 1 { return units[start] }
                return units[start..<end].joined()
            }
            func fitsRun(_ end: Int) async throws -> Bool {
                try Task.checkCancellation()
                let candidate = run(end)
                if start == 0, end == units.count, candidate.utf8.elementsEqual(text.utf8) { return false }
                return try await probe(candidate, fits: fits)
            }
            var good = start
            var bad = units.count + 1
            var step = 1
            while start + step <= units.count {
                if try await fitsRun(start + step) {
                    good = start + step
                    step *= 2
                } else {
                    bad = start + step
                    break
                }
            }
            var low = good
            var high = min(bad - 1, units.count)
            while low < high {
                let mid = (low + high + 1) / 2
                if try await fitsRun(mid) { low = mid } else { high = mid - 1 }
            }
            if low == start {
                // The first probe rejected this exact unit.
                pieces += try await splitRejected(units[start], level: next, fits: fits)
                start += 1
            } else {
                pieces.append(run(low))
                start = low
            }
        }
        return pieces
    }

    private static func hardSplit(_ text: String, fits: (String) async -> Bool) async throws -> [String] {
        var pieces: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            try Task.checkCancellation()
            let length = rest.count
            var low = 0
            var high = length
            while low < high {
                let mid = (low + high + 1) / 2
                if mid < length, try await probe(String(rest.prefix(mid)), fits: fits) {
                    low = mid
                } else {
                    high = mid - 1
                }
            }
            guard low > 0 else { throw AIError.contextOverflow(counted: 1, limit: 0) }
            pieces.append(String(rest.prefix(low)))
            rest = rest.dropFirst(low)
            if rest.isEmpty { break }
            let remainder = String(rest)
            if try await probe(remainder, fits: fits) {
                pieces.append(remainder)
                break
            }
        }
        return pieces
    }

    private static func segment(_ text: String, level: Level) throws -> [String] {
        try Task.checkCancellation()
        var units: [String] = []
        var current = ""
        let characters = Array(text)
        var index = 0
        func flush() {
            if !current.isEmpty { units.append(current) }
            current = ""
        }
        func appendCharacter() throws {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            current.append(characters[index])
            index += 1
        }
        func appendWhitespaceAndFlush() throws {
            while index < characters.count, characters[index].isWhitespace {
                try appendCharacter()
            }
            flush()
        }
        while index < characters.count {
            let character = characters[index]
            try appendCharacter()
            switch level {
            case .paragraph:
                if character.isNewline {
                    var look = index
                    while look < characters.count, characters[look].isWhitespace, !characters[look].isNewline {
                        if look.isMultiple(of: 256) { try Task.checkCancellation() }
                        look += 1
                    }
                    if look < characters.count, characters[look].isNewline {
                        try appendWhitespaceAndFlush()
                    }
                }
            case .line:
                if character.isNewline { flush() }
            case .sentence:
                if character == "." || character == "!" || character == "?" || character == "\u{3002}" {
                    if index >= characters.count || characters[index].isWhitespace {
                        try appendWhitespaceAndFlush()
                    }
                }
            case .word:
                if character.isWhitespace {
                    try appendWhitespaceAndFlush()
                }
            case .character:
                flush()
            }
        }
        flush()
        return units
    }

    public static func truncate(_ text: String, marker: String = AIPolicy.truncationMarker,
                                fits: (String) async -> Bool) async throws -> String
    {
        if try await probe(text, fits: fits) { return text }
        let characters = Array(text)
        for level in [Level.sentence, .word, .character] {
            try Task.checkCancellation()
            var ends: [Int] = []
            if level == .character {
                ends = characters.count > 1 ? Array(1..<characters.count) : []
            } else {
                var offset = 0
                for unit in try segment(text, level: level).dropLast() {
                    offset += unit.count
                    ends.append(offset)
                }
            }
            var low = -1
            var high = ends.count - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if try await probe(cut(String(characters[0..<ends[mid]]), marker: marker), fits: fits) {
                    low = mid
                } else {
                    high = mid - 1
                }
            }
            if low >= 0 { return cut(String(characters[0..<ends[low]]), marker: marker) }
        }
        if try await probe(marker, fits: fits) { return marker }
        throw AIError.contextOverflow(counted: TokenHeuristic.count(marker), limit: 0)
    }

    private static func cut(_ prefix: String, marker: String) -> String {
        var trimmed = prefix
        while let last = trimmed.last, last.isWhitespace { trimmed.removeLast() }
        return trimmed + "\n" + marker
    }
}
