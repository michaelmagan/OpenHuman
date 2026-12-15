import Foundation
import MailTheme

public enum ReaderDocument {
    public static func contentSecurityPolicy(allowRemoteImages: Bool) -> String {
        let images = allowRemoteImages ? "ohcid: data: https: http:" : "ohcid: data:"
        return "default-src 'none'; img-src \(images); style-src 'unsafe-inline'; font-src data:; media-src 'none'; "
            + "frame-src 'none'; form-action 'none'; base-uri 'none'"
    }

    // Why: GrayText is translucent in WebKit (about 2:1 on white), so secondary text is a color-mix of CanvasText
    public static func structureCSS(theme: ThemeTokens) -> String {
        let inset = Int(theme.space5.rounded())
        return """
        @media screen { html { overflow-y: hidden; } }
        #oh-root { display: flow-root; }
        .oh-body { display: flow-root; }
        :where(.oh-body > :first-child, .oh-body > :first-child > :first-child) { margin-top: 0; }
        :where(.oh-original) { color-scheme: light; color: CanvasText; --oh-text: CanvasText; \
        --oh-text-secondary: color-mix(in srgb, CanvasText 62%, Canvas); --oh-link: LinkText; \
        --oh-quote: color-mix(in srgb, CanvasText 45%, Canvas); --oh-sunken: ButtonFace; }
        .oh-body.oh-card, .oh-body.oh-paper { padding: \(inset)px !important; }
        .oh-paper { background: var(--oh-card-bg); border-radius: var(--oh-card-radius); }
        a:not([href]) { color: inherit; text-decoration: none; }
        details.oh-quoted > summary { color: var(--oh-text-secondary); font-size: 10px; line-height: 16px; \
        text-align: center; letter-spacing: 1px; }
        details.oh-quoted > summary::-webkit-details-marker { display: none; }
        .oh-placeholder { color: var(--oh-text-secondary); }
        img.oh-blocked { background: var(--oh-sunken); }
        """
    }

    static func wrapperClasses(_ treatment: ColorTreatment, appearance: ThemeAppearance) -> [String] {
        guard treatment == .original else { return [] }
        return ["oh-original", appearance == .dark ? "oh-card" : "oh-paper"]
    }

    public static func make(_ sanitized: SanitizedHTML, theme: ThemeTokens, allowRemoteImages: Bool,
                            appearance: ThemeAppearance = .light, underlineLinks: Bool = false,
                            keepOriginalSpacing: Bool = false) -> String {
        let scheme = DarkModePolicy.colorScheme(for: sanitized.treatment, appearance: appearance)
        let csp = contentSecurityPolicy(allowRemoteImages: allowRemoteImages)
        let baseCSS = ReaderCSS.stylesheet(tokens: theme, colorScheme: scheme, underlineLinks: underlineLinks)
        let structCSS = structureCSS(theme: theme)
        let headCSSBytes = sanitized.headCSS.reduce(0) { $0 + $1.utf8.count + 15 }
        var capacity = 256 + csp.utf8.count + baseCSS.utf8.count + structCSS.utf8.count
            + sanitized.bodyAttributeCSS.utf8.count + headCSSBytes
            + sanitized.bodyClass.utf8.count + sanitized.bodyAttributes.utf8.count + sanitized.bodyHTML.utf8.count
        if !sanitized.bodyAttributeCSS.isEmpty { capacity += 40 }
        var html = ""
        html.reserveCapacity(capacity)
        html.append("<!doctype html><html><head><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"")
        appendEscapedAttribute(csp, to: &html)
        html.append("\"><meta name=\"referrer\" content=\"no-referrer\"><style id=\"oh-base\">")
        html.append(baseCSS)
        html.append("</style><style id=\"oh-structure\">")
        html.append(structCSS)
        html.append("</style>")
        if !sanitized.bodyAttributeCSS.isEmpty {
            html.append("<style id=\"oh-body-attributes\">")
            html.append(sanitized.bodyAttributeCSS)
            html.append("</style>")
        }
        for css in sanitized.headCSS {
            html.append("<style>")
            html.append(css)
            html.append("</style>")
        }
        html.append("</head><body><div id=\"oh-root\"><div class=\"oh-body")
        if keepOriginalSpacing { html.append(" oh-original-spacing") }
        for cls in wrapperClasses(sanitized.treatment, appearance: appearance) {
            html.append(" ")
            html.append(cls)
        }
        if !sanitized.bodyClass.isEmpty {
            html.append(" ")
            appendEscapedAttribute(sanitized.bodyClass, to: &html)
        }
        html.append("\"")
        html.append(sanitized.bodyAttributes)
        html.append(">")
        html.append(sanitized.bodyHTML)
        html.append("</div></div></body></html>")
        return html
    }
}
