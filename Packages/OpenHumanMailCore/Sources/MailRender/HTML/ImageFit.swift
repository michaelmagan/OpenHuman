import Foundation

// A picture's own inline style can outrank the reader's `img { max-width; height: auto }`: a max-width of none or a
// fixed size lets it run past the pane, a min-width holds it wide, and a fixed height stretches it once the width is
// capped. These rewrites keep the size it asks for whenever there is room and shrink it, in shape, when there is not.
enum ImageFit {
    static let keywords: Set<String> = ["none", "initial", "unset", "inherit", "revert", "revert-layer"]

    static func fitted(_ style: [CSSDeclaration], widthAttribute: String) -> [CSSDeclaration] {
        guard !style.isEmpty else { return style }
        var out: [CSSDeclaration] = []
        var width = attributePixels(widthAttribute)
        var height: Double?
        for declaration in style {
            let (body, important) = split(declaration.value)
            switch declaration.lowerName {
            case "max-width":
                if keyword(body) != nil { continue }
                out.append(CSSDeclaration(name: declaration.name, value: capped(body) + important))
            case "min-width":
                out.append(keyword(body) == nil ? CSSDeclaration(name: declaration.name, value: capped(body) + important)
                                                : declaration)
            case "width":
                width = pixels(body)
                out.append(declaration)
            case "height":
                height = pixels(body)
                out.append(declaration)
            default:
                out.append(declaration)
            }
        }
        // Both sides known: the height follows the width in the declared shape, and is that height when nothing shrinks
        guard let width, let height, width > 0, height > 0 else { return out }
        out = out.map { declaration in
            guard declaration.lowerName == "height" else { return declaration }
            return CSSDeclaration(name: declaration.name, value: [.token(.ident("auto"))] + split(declaration.value).important)
        }
        out.removeAll { $0.lowerName == "aspect-ratio" }
        out.append(CSSDeclaration(name: "aspect-ratio", value: [
            .token(.number(number(width))), .token(.whitespace), .token(.delim("/")), .token(.whitespace),
            .token(.number(number(height))),
        ]))
        return out
    }

    static func capped(_ body: [CSSComponent]) -> [CSSComponent] {
        [.function("min", [.token(.percentage("100")), .token(.comma), .token(.whitespace)] + body)]
    }

    static func split(_ value: [CSSComponent]) -> (body: [CSSComponent], important: [CSSComponent]) {
        let bang = value.firstIndex { $0 == .token(.delim("!")) } ?? value.endIndex
        var body = Array(value[..<bang])
        while body.first == .token(.whitespace) { body.removeFirst() }
        while body.last == .token(.whitespace) { body.removeLast() }
        let important: [CSSComponent] = bang < value.endIndex ? [.token(.whitespace)] + Array(value[bang...]) : []
        return (body, important)
    }

    static func keyword(_ body: [CSSComponent]) -> String? {
        guard body.count == 1, case .token(.ident(let name)) = body[0], keywords.contains(name.lowercased()) else {
            return nil
        }
        return name
    }

    static let pixelsPerUnit: [String: Double] = [
        "px": 1, "pt": 96.0 / 72, "pc": 16, "in": 96, "cm": 96 / 2.54, "mm": 96 / 25.4, "q": 96 / 101.6,
    ]

    static func pixels(_ body: [CSSComponent]) -> Double? {
        guard body.count == 1 else { return nil }
        switch body[0] {
        case .token(.dimension(let n, let unit)):
            guard let v = Double(n), let factor = pixelsPerUnit[unit.lowercased()], v.isFinite, v > 0 else { return nil }
            return v * factor
        case .token(.number(let n)):
            guard let v = Double(n), v == 0 else { return nil }
            return 0
        default:
            return nil
        }
    }

    static func attributePixels(_ value: String) -> Double? {
        let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()
        let digits = trimmed.hasSuffix("px") ? String(trimmed.dropLast(2)) : trimmed
        guard let v = Double(digits), v.isFinite, v > 0 else { return nil }
        return v
    }

    static func number(_ v: Double) -> String {
        let rounded = (v * 100).rounded() / 100
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }
}
