import AppKit
import MailFeatures
import MailModel
import MailTheme
import MailUI

@MainActor
final class ThreadRowStyle {
    let theme: ThemeTokens
    let row: ThemeTokens.Components.Row
    let rowHeight: CGFloat
    let lineHeight: CGFloat
    let bodyFont: NSFont
    let strongFont: NSFont
    let readSenderFont: NSFont
    let unreadFont: NSFont
    let metaFont: NSFont
    let dateFont: NSFont
    let headerFont: NSFont
    let chipDotFont: NSFont
    let chips: LabelChipRenderer
    var chipFont: NSFont { chips.chipFont }
    var chipType: TypeStyle { chips.chipType }
    static var minimumChipTextSize: Double { LabelChipRenderer.minimumTextSize }
    let window: NSColor
    let primary: NSColor
    let secondary: NSColor
    let snippet: NSColor
    let tertiary: NSColor
    let success: NSColor
    let warning: NSColor
    let danger: NSColor
    let accentRing: NSColor
    let accentFill: NSColor
    let accentOnFill: NSColor
    let hover: NSColor
    let cursor: NSColor
    let inactiveCursor: NSColor
    let checked: NSColor
    let plateEdge: NSColor
    let drawsPlateEdge: Bool
    let actionTint: NSColor
    let actionTintUnderPointer: NSColor
    let actionPointerFill: NSColor
    let actionPressedFill: NSColor
    let actionPointerFillCG: CGColor
    let actionPressedFillCG: CGColor
    let unreadDot: NSColor
    let senderColor: NSColor
    let ai: NSColor
    let plateInsetX: CGFloat
    let plateInsetY: CGFloat
    let plateRadius: CGFloat
    let hoverTarget: CGFloat
    let unreadDotSize: CGFloat
    static let chipsAreFilled = true
    static let maximumFilledChips = 2
    static let dimRun = NSAttributedString.Key("oh.row.dim")
    private var fillVariants: [ObjectIdentifier: (source: NSAttributedString, variant: NSAttributedString)] = [:]
    private let metaSpaceWidth: CGFloat
    private struct SymbolKey: Hashable {
        let name: String
        let color: NSColor
    }

    private struct ActionImageKey: Hashable {
        let symbol: String
        let title: String
    }

    private struct ChipCutKey: Hashable {
        let count: Int
        let leadingGap: Bool
    }

    private struct DateEntry {
        let text: NSAttributedString
        let width: CGFloat
    }

    private let truncating: NSParagraphStyle
    private let rightAligned: NSParagraphStyle
    private let baseline: CGFloat
    private let senderUnreadAttrs: [NSAttributedString.Key: Any]
    private let senderReadAttrs: [NSAttributedString.Key: Any]
    private let senderMutedAttrs: [NSAttributedString.Key: Any]
    private let countAttrs: [NSAttributedString.Key: Any]
    private let subjectUnreadAttrs: [NSAttributedString.Key: Any]
    private let subjectReadAttrs: [NSAttributedString.Key: Any]
    private let subjectMutedAttrs: [NSAttributedString.Key: Any]
    private let snippetAttrs: [NSAttributedString.Key: Any]
    private let dateNormalAttrs: [NSAttributedString.Key: Any]
    private let dateUpcomingAttrs: [NSAttributedString.Key: Any]
    private let draftPrefixUnread: NSAttributedString
    private let draftPrefixRead: NSAttributedString
    private let draftPrefixMuted: NSAttributedString
    private let noSubjectText: NSAttributedString
    private let gap4: NSAttributedString
    private let gap8: NSAttributedString
    private let chipGap: NSAttributedString
    private let chipTrailingGap: NSAttributedString
    private let buttonSymbolConfig: NSImage.SymbolConfiguration
    private var sparkleText: NSAttributedString?
    private var symbols: [SymbolKey: NSImage] = [:]
    private var indicatorImages: [ThreadRowIndicator: NSImage] = [:]
    private var actionButtonImages: [ActionImageKey: NSImage] = [:]
    private var chipCuts: [ChipCutKey: ChipCut] = [:]
    private(set) var dateFormatCount = 0

    private struct Entry {
        let row: ThreadRow
        let chips: [ThreadRowChip]
        let draftPrefix: Bool
        let muted: Bool
        let followUpReason: String?
        let sender: NSAttributedString
        let line: NSAttributedString
    }

    private var texts: [ThreadKey: Entry] = [:]
    private var dates: [String: DateEntry] = [:]
    static let cacheLimit = 4_000

    let metrics: Metrics

    init(theme base: ThemeTokens) {
        let theme = Self.densityTyped(base)
        self.theme = theme
        metrics = Self.metrics(base)
        row = theme.component.row
        rowHeight = theme.rowHeight
        lineHeight = theme.typeBody.lineHeight
        let initBodyFont = theme.typeBody.font
        let initSecondary = theme.textSecondary.nsColor
        let initSpaceWidth = (" " as NSString).size(withAttributes: [.font: initBodyFont]).width
        let initTruncating = theme.typeBody.paragraphStyle(lineBreak: .byTruncatingTail)
        let initBaseline = theme.typeBody.baselineOffset
        bodyFont = initBodyFont
        strongFont = Self.senderType(theme, unread: true).font
        readSenderFont = Self.senderType(theme, unread: false).font
        var unread = theme.typeBody
        unread.weight = Int(theme.component.row.unreadWeight)
        if Self.openness(theme) > 0 { unread.weight = max(unread.weight, theme.typeLabel.weight) }
        unreadFont = unread.font
        metaFont = theme.typeMeta.font
        dateFont = Self.dateType(theme).font
        headerFont = theme.typeLabel.font
        chipDotFont = NSFont.systemFont(ofSize: max(6, theme.typeMeta.size * 0.6))
        chips = LabelChipRenderer(theme: theme)
        window = theme.bgWindow.nsColor
        primary = theme.component.row.subject.nsColor
        secondary = initSecondary
        snippet = initSecondary
        tertiary = theme.textTertiary.nsColor
        success = theme.component.row.draft.nsColor
        warning = theme.component.row.snoozed.nsColor
        danger = theme.textDanger.nsColor
        accentRing = theme.accentRing.nsColor
        accentFill = theme.accentFill.nsColor
        accentOnFill = theme.accentOnFill.nsColor
        hover = Self.hoverFill(theme).nsColor
        cursor = Self.cursorFill(theme).nsColor
        inactiveCursor = Self.inactiveCursorFill(theme).nsColor
        checked = Self.checkedFill(theme).nsColor
        plateEdge = theme.borderControl.nsColor
        drawsPlateEdge = theme.increaseContrast
        actionTint = Self.glyphTint(theme).nsColor
        actionTintUnderPointer = theme.listActionTintUnderPointer.nsColor
        actionPointerFill = theme.listActionPointerFill.nsColor
        actionPressedFill = theme.listActionPressedFill.nsColor
        actionPointerFillCG = actionPointerFill.cgColor
        actionPressedFillCG = actionPressedFill.cgColor
        unreadDot = theme.accentRing.nsColor
        senderColor = theme.component.row.sender.nsColor
        ai = theme.textAI.nsColor
        plateInsetX = NativeMetrics.List.plateInsetX
        plateInsetY = NativeMetrics.List.plateInsetY
        hoverTarget = CGFloat(theme.listHoverTarget)
        plateRadius = NativeMetrics.List.plateCornerRadius
        unreadDotSize = NativeMetrics.List.unreadDotSize
        metaSpaceWidth = (" " as NSString).size(withAttributes: [.font: metaFont]).width
        truncating = initTruncating
        let right = theme.typeBody.paragraphStyle(lineBreak: .byClipping).mutableCopy() as! NSMutableParagraphStyle
        right.alignment = .right
        rightAligned = right
        baseline = initBaseline
        buttonSymbolConfig = NSImage.SymbolConfiguration(pointSize: metrics.buttonGlyph, weight: .regular)
        func makeAttrs(_ font: NSFont, _ color: NSColor, extra: [NSAttributedString.Key: Any] = [:]) -> [NSAttributedString.Key: Any] {
            var result: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .baselineOffset: initBaseline,
                                                         .paragraphStyle: initTruncating]
            for (key, value) in extra { result[key] = value }
            return result
        }
        senderUnreadAttrs = makeAttrs(strongFont, senderColor)
        senderReadAttrs = makeAttrs(readSenderFont, senderColor)
        senderMutedAttrs = makeAttrs(initBodyFont, initSecondary)
        countAttrs = makeAttrs(metaFont, tertiary, extra: [Self.dimRun: true])
        subjectUnreadAttrs = makeAttrs(unreadFont, primary)
        subjectReadAttrs = makeAttrs(initBodyFont, primary)
        subjectMutedAttrs = makeAttrs(initBodyFont, initSecondary)
        snippetAttrs = makeAttrs(initBodyFont, snippet, extra: [Self.dimRun: true])
        dateNormalAttrs = makeAttrs(dateFont, tertiary, extra: [.paragraphStyle: rightAligned, Self.dimRun: true])
        dateUpcomingAttrs = makeAttrs(dateFont, warning, extra: [.paragraphStyle: rightAligned])
        let draftPrefixString = Self.draftWord + " "
        draftPrefixUnread = NSAttributedString(string: draftPrefixString, attributes: makeAttrs(strongFont, success))
        draftPrefixRead = NSAttributedString(string: draftPrefixString, attributes: makeAttrs(readSenderFont, success))
        draftPrefixMuted = NSAttributedString(string: draftPrefixString, attributes: makeAttrs(initBodyFont, success))
        noSubjectText = NSAttributedString(string: Self.noSubject, attributes: makeAttrs(initBodyFont, tertiary, extra: [Self.dimRun: true]))
        func makeGap(_ width: CGFloat) -> NSAttributedString {
            NSAttributedString(string: " ", attributes: makeAttrs(initBodyFont, initSecondary, extra: [.kern: width - initSpaceWidth]))
        }
        gap4 = makeGap(4)
        gap8 = makeGap(8)
        chipGap = makeGap(CGFloat(theme.space2))
        chipTrailingGap = makeGap(CGFloat(theme.space3))
    }

    private func attributes(_ font: NSFont, _ color: NSColor, extra: [NSAttributedString.Key: Any] = [:])
        -> [NSAttributedString.Key: Any] {
        var result: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .baselineOffset: baseline,
                                                     .paragraphStyle: truncating]
        for (key, value) in extra { result[key] = value }
        return result
    }

    func plateRect(in bounds: NSRect) -> NSRect { bounds.insetBy(dx: plateInsetX, dy: plateInsetY) }

    // The plates are tints of the accent and the label colour over the list surface, like a native list. A dark
    // accent is thinned until secondary text still reads on it.
    static func plate(_ color: ThemeColor, _ alpha: CGFloat, on theme: ThemeTokens) -> ThemeColor {
        func tinted(_ a: Double) -> ThemeColor {
            ThemeColor(red: color.red, green: color.green, blue: color.blue, alpha: a).composited(over: theme.bgWindow)
        }
        var strength = Double(alpha)
        var result = tinted(strength)
        while theme.textSecondary.contrastRatio(on: result) < minimumTextContrast, strength > plateStep * 2 {
            strength -= plateStep
            result = tinted(strength)
        }
        return result
    }

    static let minimumTextContrast = 4.5
    private static let plateStep = 0.02

    static func cursorFill(_ theme: ThemeTokens) -> ThemeColor {
        plate(theme.accentRing, NativeMetrics.List.selectedAlpha, on: theme)
    }

    static func inactiveCursorFill(_ theme: ThemeTokens) -> ThemeColor {
        plate(theme.textPrimary, NativeMetrics.List.inactiveSelectedAlpha, on: theme)
    }

    static func hoverFill(_ theme: ThemeTokens) -> ThemeColor {
        plate(theme.textPrimary, NativeMetrics.List.hoverAlpha, on: theme)
    }

    static func checkedFill(_ theme: ThemeTokens) -> ThemeColor {
        plate(theme.accentRing, NativeMetrics.List.checkedAlpha, on: theme)
    }

    static func glyphTint(_ theme: ThemeTokens) -> ThemeColor {
        let plates = [cursorFill(theme), inactiveCursorFill(theme), hoverFill(theme)]
        return plates.allSatisfy { theme.accentText.contrastRatio(on: $0) >= 3 } ? theme.accentText : theme.textSecondary
    }

    // Semibold when unread, medium when read
    static func senderType(_ theme: ThemeTokens, unread: Bool) -> TypeStyle {
        var type = theme.typeBody
        type.weight = unread ? theme.typeBodyStrong.weight : theme.typeLabel.weight
        return type
    }

    static func textScale(_ theme: ThemeTokens) -> CGFloat {
        theme.typeBody.size > 0 ? CGFloat(theme.typeBody.size) / NativeMetrics.Text.body : 1
    }

    static func dateType(_ theme: ThemeTokens) -> TypeStyle {
        var type = theme.typeMeta
        type.size = Double((NativeMetrics.List.dateTextSize * textScale(theme) * 2).rounded() / 2)
        type.monospacedDigits = true
        return type
    }

    func symbol(_ name: String, color: NSColor) -> NSImage? {
        let key = SymbolKey(name: name, color: color)
        if let image = symbols[key] { return image }
        let config = NSImage.SymbolConfiguration(pointSize: metrics.indicatorSize, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        symbols[key] = image
        return image
    }

    func indicatorImage(_ indicator: ThreadRowIndicator) -> NSImage? {
        if let image = indicatorImages[indicator] { return image }
        let color: NSColor = switch indicator {
        case .starred, .reminder: warning
        case .draft: success
        case .pending, .muted: tertiary
        case .scheduled, .attachment: secondary
        }
        guard let image = symbol(indicator.symbol, color: color) else { return nil }
        indicatorImages[indicator] = image
        return image
    }

    func actionButtonImage(symbol: String, title: String) -> NSImage {
        let key = ActionImageKey(symbol: symbol, title: title)
        if let image = actionButtonImages[key] { return image }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(buttonSymbolConfig) ?? NSImage()
        actionButtonImages[key] = image
        return image
    }

    private func retire<K, V>(_ cache: inout [K: V]) {
        let old = Retired(cache)
        cache = [:]
        releaseOffMain(old)
    }

    func forget() {
        texts.removeAll(keepingCapacity: true)
        dates.removeAll(keepingCapacity: true)
        formattedDates.removeAll(keepingCapacity: true)
        fillVariants.removeAll()
        dayWindow = nil
    }

    func onFill(_ text: NSAttributedString) -> NSAttributedString {
        let id = ObjectIdentifier(text)
        if let hit = fillVariants[id], hit.source === text { return hit.variant }
        var copy: NSMutableAttributedString?
        text.enumerateAttribute(Self.dimRun, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value != nil else { return }
            let mutable = copy ?? NSMutableAttributedString(attributedString: text)
            mutable.addAttribute(.foregroundColor, value: secondary, range: range)
            copy = mutable
        }
        let variant: NSAttributedString = copy ?? text
        if fillVariants.count >= 512 { fillVariants.removeAll(keepingCapacity: true) }
        fillVariants[id] = (text, variant)
        return variant
    }

    private static let draftWord = String(localized: "Draft")
    private static let noSubject = String(localized: "(no subject)")
    private static let yesterdayWord = String(localized: "Yesterday")

    func texts(for row: ThreadRow, chips: [ThreadRowChip], format: ThreadRowFormatting,
               location: MailLocation, muted: Bool = false,
               followUpReason: String? = nil) -> (sender: NSAttributedString, line: NSAttributedString) {
        let draftPrefix = format.showsDraftPrefix(row, location: location)
        if let entry = texts[row.id], entry.row == row, entry.chips == chips, entry.draftPrefix == draftPrefix,
           entry.muted == muted, entry.followUpReason == followUpReason {
            return (entry.sender, entry.line)
        }
        if texts.count >= Self.cacheLimit { retire(&texts) }
        let sender = makeSender(row, format: format, draftPrefix: draftPrefix, muted: muted)
        let line = makeLine(row, chips: chips, format: format, muted: muted, followUpReason: followUpReason)
        texts[row.id] = Entry(row: row, chips: chips, draftPrefix: draftPrefix, muted: muted,
                              followUpReason: followUpReason, sender: sender, line: line)
        return (sender, line)
    }

    private func makeSender(_ row: ThreadRow, format: ThreadRowFormatting, draftPrefix: Bool,
                            muted: Bool) -> NSAttributedString {
        let nameAttrs = muted ? senderMutedAttrs : (row.isUnread ? senderUnreadAttrs : senderReadAttrs)
        let sender = format.sender(row)
        if !draftPrefix, sender.count == nil {
            return NSAttributedString(string: sender.name, attributes: nameAttrs)
        }
        let text = NSMutableAttributedString()
        if draftPrefix {
            text.append(muted ? draftPrefixMuted : (row.isUnread ? draftPrefixUnread : draftPrefixRead))
        }
        text.append(NSAttributedString(string: sender.name, attributes: nameAttrs))
        if let count = sender.count {
            text.append(NSAttributedString(string: " " + count, attributes: countAttrs))
        }
        return text
    }

    private func makeLine(_ row: ThreadRow, chips: [ThreadRowChip], format: ThreadRowFormatting,
                          muted: Bool, followUpReason: String? = nil) -> NSAttributedString {
        let subjectAttrs = muted ? subjectMutedAttrs : (row.isUnread ? subjectUnreadAttrs : subjectReadAttrs)
        let line = NSMutableAttributedString()
        if Self.chipsAreFilled, !chips.isEmpty { appendFilledChips(chips, to: line) }
        if let subject = format.subject(row) {
            line.append(NSAttributedString(string: subject, attributes: subjectAttrs))
        } else {
            line.append(noSubjectText)
        }
        for chip in Self.chipsAreFilled ? [] : chips {
            line.append(gap8)
            switch chip.kind {
            case .overflow:
                line.append(NSAttributedString(string: chip.title, attributes: attributes(metaFont, tertiary)))
                continue
            case .important, .returned:
                dot("●", warning, into: line)
            case .vip:
                dot("★", warning, into: line)
            case .category, .gmailImportant, .ifNoReply:
                dot("○", tertiary, into: line)
            case .label:
                dot("●", chip.color.flatMap { ThemeColor(hex: $0)?.nsColor } ?? tertiary, into: line)
            }
            line.append(NSAttributedString(string: chip.title, attributes: attributes(metaFont, chip.isQuiet ? tertiary : secondary)))
        }
        if let followUpReason, !followUpReason.isEmpty {
            line.append(gap8)
            sparkle(into: line)
            line.append(gap4)
            line.append(NSAttributedString(string: followUpReason, attributes: snippetAttrs))
            return line
        }
        let text = format.snippet(row)
        let related = row.searchMatch == .related
        if related {
            line.append(gap8)
            sparkle(into: line)
        }
        if !text.isEmpty {
            line.append(related ? gap4 : gap8)
            line.append(NSAttributedString(string: text, attributes: snippetAttrs))
        }
        return line
    }

    private func sparkle(into text: NSMutableAttributedString) {
        if let sparkleText {
            text.append(sparkleText)
            return
        }
        guard let image = symbol(Self.relatedSymbol, color: ai) else { return }
        let height = metrics.indicatorSize
        let width = image.size.height > 0 ? (height * image.size.width / image.size.height).rounded() : height
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(x: 0, y: ((bodyFont.capHeight - height) / 2).rounded(), width: width, height: height)
        let run = NSMutableAttributedString(attributedString: NSAttributedString(attachment: attachment))
        run.addAttributes(attributes(bodyFont, ai), range: NSRange(location: 0, length: run.length))
        sparkleText = run
        text.append(run)
    }

    static let relatedSymbol = "sparkle"

    private func appendFilledChips(_ chips: [ThreadRowChip], to line: NSMutableAttributedString) {
        var named: [ThreadRowChip] = []
        named.reserveCapacity(chips.count)
        var overflowCount = 0
        for chip in chips {
            if chip.kind == .overflow {
                if overflowCount == 0, let n = Int(chip.title.dropFirst()) { overflowCount = n }
            } else {
                named.append(chip)
            }
        }
        guard !named.isEmpty else { return }
        let visible = min(named.count, max(0, Self.maximumFilledChips))
        let hidden = named.count - visible + overflowCount
        guard visible > 0 || hidden > 0 else { return }
        var shown: [(title: String, hue: LabelChipHue, muted: Bool)] = []
        shown.reserveCapacity(visible + (hidden > 0 ? 1 : 0))
        for index in 0..<visible {
            let chip = named[index]
            let title = chip.kind == .returned || chip.kind == .gmailImportant || chip.kind == .ifNoReply
                ? chip.title : chip.title.localizedLowercase
            shown.append((title: title, hue: chip.hue, muted: chip.isQuiet))
        }
        if hidden > 0 { shown.append(LabelChipRenderer.overflow(hidden)) }
        var end: CGFloat = 0
        for (index, chip) in shown.enumerated() {
            let start = line.length
            if index > 0 {
                line.append(chipGap)
                end += CGFloat(theme.space2)
            }
            let image = self.chips.image(chip.title, hue: chip.hue, muted: chip.muted)
            let chipStart = end
            line.append(chipAttachment(image))
            end += image.image.size.width
            let range = NSRange(location: start, length: line.length - start)
            line.addAttribute(Self.chipEnd, value: end, range: range)
            let dropped = max(0, visible - index) + hidden
            line.addAttribute(Self.chipCut, value: makeChipCut(count: dropped, leadingGap: index > 0), range: range)
            if index < visible, named[index].kind == .gmailImportant {
                line.addAttribute(Self.tipSpan, value: ChipSpan(start: chipStart, end: end),
                                  range: NSRange(location: line.length - 1, length: 1))
            }
        }
        let start = line.length
        line.append(chipTrailingGap)
        line.addAttribute(Self.chipsEnd, value: end + CGFloat(theme.space3),
                          range: NSRange(location: start, length: line.length - start))
    }

    static let tipSpan = NSAttributedString.Key("oh.row.tipSpan")

    final class ChipSpan: NSObject {
        let start: CGFloat
        let end: CGFloat
        init(start: CGFloat, end: CGFloat) {
            self.start = start
            self.end = end
        }
    }

    static let chipEnd = NSAttributedString.Key("oh.row.chipEnd")
    static let chipsEnd = NSAttributedString.Key("oh.row.chipsEnd")
    static let chipCut = NSAttributedString.Key("oh.row.chipCut")

    final class ChipCut: NSObject {
        let text: NSAttributedString
        let width: CGFloat
        init(text: NSAttributedString, width: CGFloat) {
            self.text = text
            self.width = width
        }
    }

    private func makeChipCut(count: Int, leadingGap: Bool) -> ChipCut {
        let key = ChipCutKey(count: count, leadingGap: leadingGap)
        if let cached = chipCuts[key] { return cached }
        let chip = LabelChipRenderer.overflow(count)
        let image = chips.image(chip.title, hue: chip.hue, muted: chip.muted)
        let text = NSMutableAttributedString()
        var width = image.image.size.width
        if leadingGap {
            text.append(chipGap)
            width += CGFloat(theme.space2)
        }
        text.append(chipAttachment(image))
        let cut = ChipCut(text: text, width: width)
        if chipCuts.count >= 64 { chipCuts.removeAll(keepingCapacity: true) }
        chipCuts[key] = cut
        return cut
    }

    static let minimumSubjectEms: CGFloat = 8
    var minimumSubjectWidth: CGFloat { (bodyFont.pointSize * Self.minimumSubjectEms).rounded() }

    func fitted(_ line: NSAttributedString, width: CGFloat) -> NSAttributedString {
        Self.fitted(line, width: width, minimumSubject: minimumSubjectWidth)
    }

    // Chips are images and cannot truncate, so ones that would starve the subject are dropped from the end.
    static func fitted(_ line: NSAttributedString, width: CGFloat, minimumSubject: CGFloat) -> NSAttributedString {
        let all = NSRange(location: 0, length: line.length)
        var chipRuns: [(start: Int, end: Int, x: CGFloat)] = []
        var location = 0
        var range = NSRange()
        while location < line.length,
              let x = line.attribute(chipEnd, at: location, longestEffectiveRange: &range, in: all) as? CGFloat {
            chipRuns.append((location, NSMaxRange(range), x))
            location = NSMaxRange(range)
        }
        guard location < line.length,
              let total = line.attribute(chipsEnd, at: location, longestEffectiveRange: &range, in: all) as? CGFloat
        else { return line }
        let budget = width - minimumSubject
        guard total > budget else { return line }
        let trailingGap = total - (chipRuns.last?.x ?? 0)
        let kept = chipRuns.lastIndex { $0.x + trailingGap <= budget }.map { $0 + 1 } ?? 0
        let keptEnd = kept > 0 ? chipRuns[kept - 1].x : 0
        let cutStart = kept > 0 ? chipRuns[kept - 1].end : 0
        let result = NSMutableAttributedString(attributedString: line)
        let cut = kept < chipRuns.count ? line.attribute(chipCut, at: chipRuns[kept].start, effectiveRange: nil) as? ChipCut : nil
        if let cut, keptEnd + cut.width + trailingGap <= budget {
            result.replaceCharacters(in: NSRange(location: cutStart, length: location - cutStart), with: cut.text)
        } else if kept > 0 {
            result.deleteCharacters(in: NSRange(location: cutStart, length: location - cutStart))
        } else {
            result.deleteCharacters(in: NSRange(location: 0, length: NSMaxRange(range)))
        }
        return result
    }

    private func chipAttachment(_ chip: (image: NSImage, baseline: CGFloat)) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = chip.image
        attachment.bounds = NSRect(x: 0, y: -chip.baseline, width: chip.image.size.width, height: chip.image.size.height)
        let text = NSMutableAttributedString(attributedString: NSAttributedString(attachment: attachment))
        text.addAttributes([.baselineOffset: baseline, .paragraphStyle: truncating], range: NSRange(location: 0, length: text.length))
        return text
    }

    func chipBaseline(_ title: String, hue: LabelChipHue = .neutral, muted: Bool = false) -> CGFloat {
        chips.image(title, hue: hue, muted: muted).baseline
    }

    private func dot(_ glyph: String, _ color: NSColor, into text: NSMutableAttributedString) {
        let offset = (metaFont.xHeight - chipDotFont.xHeight) / 2
        text.append(NSAttributedString(string: glyph, attributes: attributes(chipDotFont, color, extra: [.baselineOffset: baseline + offset])))
        text.append(NSAttributedString(string: " ", attributes: attributes(metaFont, color, extra: [.kern: 3 - metaSpaceWidth])))
    }

    private enum DateBucket: Hashable {
        case minute(Int)
        case yesterday
        case day(Int)
        case exact(Date)
    }

    private struct DateKey: Hashable {
        let bucket: DateBucket
        let location: MailLocation
        let unread: Bool
        let day: Int
    }

    private struct DayWindow {
        let calendarIdentifier: Calendar.Identifier
        let timeZoneIdentifier: String
        let localeIdentifier: String
        let hourCycle: Locale.HourCycle
        let day: Int
        let todayStart: TimeInterval
        let tomorrowStart: TimeInterval
        let yesterdayStart: TimeInterval
    }

    private var formattedDates: [DateKey: DateEntry] = [:]
    private var dayWindow: DayWindow?

    private func cachedDayWindow(calendar: Calendar, locale: Locale, now: Date, day: Int) -> DayWindow? {
        let nowInterval = now.timeIntervalSinceReferenceDate
        let hourCycle = locale.hourCycle
        if let window = dayWindow, window.day == day, window.calendarIdentifier == calendar.identifier,
           window.timeZoneIdentifier == calendar.timeZone.identifier, window.localeIdentifier == locale.identifier,
           window.hourCycle == hourCycle, nowInterval >= window.todayStart, nowInterval < window.tomorrowStart {
            return window
        }
        let today = calendar.startOfDay(for: now)
        guard let nextDay = calendar.date(byAdding: .day, value: 1, to: today),
              let previousDay = calendar.date(byAdding: .day, value: -1, to: today) else { return nil }
        let todayStart = today.timeIntervalSinceReferenceDate
        let tomorrowStart = calendar.startOfDay(for: nextDay).timeIntervalSinceReferenceDate
        let yesterdayStart = calendar.startOfDay(for: previousDay).timeIntervalSinceReferenceDate
        if let old = dayWindow, old.calendarIdentifier != calendar.identifier
            || old.timeZoneIdentifier != calendar.timeZone.identifier
            || old.localeIdentifier != locale.identifier
            || old.hourCycle != hourCycle
            || old.todayStart != todayStart {
            formattedDates.removeAll(keepingCapacity: true)
        }
        let window = DayWindow(calendarIdentifier: calendar.identifier, timeZoneIdentifier: calendar.timeZone.identifier,
                               localeIdentifier: locale.identifier, hourCycle: hourCycle, day: day,
                               todayStart: todayStart, tomorrowStart: tomorrowStart, yesterdayStart: yesterdayStart)
        dayWindow = window
        return window
    }

    func dateText(for row: ThreadRow, location: MailLocation, format: ThreadRowFormatting, now: Date,
                  day: Int, muted: Bool = false) -> NSAttributedString {
        dateTextEntry(for: row, location: location, format: format, now: now, day: day, muted: muted).text
    }

    func dateTextEntry(for row: ThreadRow, location: MailLocation, format: ThreadRowFormatting, now: Date,
                       day: Int, muted: Bool = false) -> (text: NSAttributedString, width: CGFloat) {
        let upcoming: Date? = switch location {
        case .system(.snoozed), .system(.reminders): ThreadRowFormatting.reminderDue(row)
        case .system(.scheduled): row.scheduledSendAt
        default: nil
        }
        if ThreadRowFormatting.lacksReminderTime(row, location: location) {
            return dateEntry(ThreadRowFormatting.noReminderTimeTitle, unread: row.isUnread && !muted, upcoming: true)
        }
        let window = cachedDayWindow(calendar: format.calendar, locale: format.locale, now: now, day: day)
        let bucket: DateBucket
        if let upcoming {
            bucket = .exact(upcoming)
        } else {
            let interval = row.lastMessageAt.timeIntervalSinceReferenceDate
            if let window {
                if interval >= window.todayStart, interval < window.tomorrowStart {
                    bucket = .minute(Int(floor(interval / 60)))
                } else if interval >= window.yesterdayStart, interval < window.todayStart {
                    bucket = .yesterday
                } else if let dateDay = format.calendar.ordinality(of: .day, in: .era, for: row.lastMessageAt) {
                    bucket = .day(dateDay)
                } else {
                    bucket = .exact(row.lastMessageAt)
                }
            } else if let dateDay = format.calendar.ordinality(of: .day, in: .era, for: row.lastMessageAt), dateDay != day {
                bucket = .day(dateDay)
            } else {
                bucket = .exact(row.lastMessageAt)
            }
        }
        let key = DateKey(bucket: bucket, location: upcoming == nil ? .system(.inbox) : location,
                          unread: row.isUnread && !muted, day: day)
        if let cached = formattedDates[key] { return (cached.text, cached.width) }
        dateFormatCount += 1
        let column: (text: String, isUpcoming: Bool) = if case .yesterday = bucket {
            (Self.yesterdayWord, false)
        } else {
            Self.dateColumn(row, location: location, format: format, now: now)
        }
        let entry = dateEntry(column.text, unread: row.isUnread && !muted, upcoming: column.isUpcoming)
        if formattedDates.count > 8_192 { retire(&formattedDates) }
        formattedDates[key] = DateEntry(text: entry.text, width: entry.width)
        return entry
    }

    // System style: "10:42 AM" today, "Yesterday", "Oct 12" this year, "Oct 12, 2025" before; never upper-cased
    static func dateColumn(_ row: ThreadRow, location: MailLocation, format: ThreadRowFormatting,
                           now: Date) -> (text: String, isUpcoming: Bool) {
        let upcoming: Date? = switch location {
        case .system(.snoozed), .system(.reminders): ThreadRowFormatting.reminderDue(row)
        case .system(.scheduled): row.scheduledSendAt
        default: nil
        }
        if ThreadRowFormatting.lacksReminderTime(row, location: location) {
            return (ThreadRowFormatting.noReminderTimeTitle, true)
        }
        if let upcoming, ReminderItem.isSomeday(upcoming) { return (String(localized: "Someday"), true) }
        // Why: a reminder's time matters as much as its day, so Reminders shows it on every row ("Tomorrow 8:00 AM")
        if let upcoming {
            return (format.spokenUpcomingDate(upcoming, now: now, withTime: location.isRemindersList), true)
        }
        return (listDate(row.lastMessageAt, format: format, now: now), false)
    }

    static func listDate(_ date: Date, format: ThreadRowFormatting, now: Date) -> String {
        let calendar = format.calendar
        if !calendar.isDate(date, inSameDayAs: now), let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return String(localized: "Yesterday")
        }
        return format.spokenListDate(date, now: now)
    }

    func date(_ text: String, unread: Bool, upcoming: Bool) -> NSAttributedString {
        dateEntry(text, unread: unread, upcoming: upcoming).text
    }

    func dateEntry(_ text: String, unread: Bool, upcoming: Bool) -> (text: NSAttributedString, width: CGFloat) {
        let key = "\(unread ? 1 : 0)\(upcoming ? 1 : 0)\(text)"
        if let cached = dates[key] { return (cached.text, cached.width) }
        let value = NSAttributedString(string: text, attributes: upcoming ? dateUpcomingAttrs : dateNormalAttrs)
        let width = ceil(value.size().width)
        if dates.count > 512 { dates.removeAll(keepingCapacity: true) }
        dates[key] = DateEntry(text: value, width: width)
        return (value, width)
    }

    struct Columns: Equatable {
        var dotCenterX: CGFloat
        var sender: ClosedRange<CGFloat>
        var subject: ClosedRange<CGFloat>
        var indicators: ClosedRange<CGFloat>
        var date: ClosedRange<CGFloat>
    }

    struct Metrics: Equatable {
        var leading: CGFloat
        var trailing: CGFloat
        var dotCenterX: CGFloat
        var senderGap: CGFloat
        var columnGap: CGFloat
        var senderMin: CGFloat
        var senderMax: CGFloat
        var senderPct: CGFloat
        var indicatorWidth: CGFloat
        var indicatorSize: CGFloat
        var dateWidth: CGFloat
        var buttonGap: CGFloat
        var buttonGlyph: CGFloat
    }

    static func openness(_ theme: ThemeTokens) -> CGFloat {
        let span = theme.densityComfortableRow - theme.densityDefaultRow
        guard span > 0 else { return 0 }
        return CGFloat(min(1, max(0, (theme.rowHeight - theme.densityDefaultRow) / span)))
    }

    static func typeScale(_ theme: ThemeTokens) -> CGFloat {
        guard theme.typeBody.size > 0 else { return 1 }
        return 1 + openness(theme) * CGFloat(max(0, theme.typeHeadline.size / theme.typeBody.size - 1))
    }

    static func densityTyped(_ theme: ThemeTokens) -> ThemeTokens {
        let scale = Double(typeScale(theme))
        guard scale != 1 else { return theme }
        var tokens = theme
        func scaled(_ style: inout TypeStyle) {
            style.size = (style.size * scale * 2).rounded() / 2
            style.lineHeight = (style.lineHeight * scale).rounded(.down)
        }
        scaled(&tokens.typeBody)
        scaled(&tokens.typeBodyStrong)
        scaled(&tokens.typeMeta)
        scaled(&tokens.typeCaption)
        return tokens
    }

    static let checkboxClearance: CGFloat = 6
    static let senderClearance: CGFloat = 10

    static func metrics(_ theme: ThemeTokens) -> Metrics {
        let row = theme.component.row
        let open = openness(theme)
        let type = typeScale(theme)
        let padding = CGFloat(row.paddingX), gap = CGFloat(row.columnGap)
        let box = SelectCheckbox.side
        let dot = NativeMetrics.List.plateInsetX + checkboxClearance + box / 2
        let leading = max(padding * (1 + open), ((dot + box / 2 + senderClearance) / 4).rounded(.up) * 4)
        return Metrics(leading: leading, trailing: padding * (1 + open / 2), dotCenterX: dot,
                       senderGap: gap * (1 + open), columnGap: gap,
                       senderMin: (CGFloat(row.senderMin) * type).rounded(), senderMax: CGFloat(row.senderMax),
                       senderPct: CGFloat(row.senderPct),
                       indicatorWidth: (CGFloat(row.indicatorWidth) * type).rounded(), indicatorSize: (12 * type).rounded(),
                       dateWidth: (CGFloat(row.dateWidth) * type).rounded(),
                       buttonGap: 4 + open * CGFloat(theme.space3), buttonGlyph: (14 * type).rounded())
    }

    static let narrowSenderMin: CGFloat = 100

    static func minimumSubject(for theme: ThemeTokens) -> CGFloat {
        (CGFloat(densityTyped(theme).typeBody.size) * minimumSubjectEms).rounded()
    }

    func columns(width: CGFloat) -> Columns { Self.columns(width: width, metrics: metrics, minimumSubject: minimumSubjectWidth) }

    static func columns(width: CGFloat, metrics m: Metrics, minimumSubject: CGFloat) -> Columns {
        let preferred = min(max(m.senderMin, (width * m.senderPct).rounded()), m.senderMax)
        let reserved = m.leading + m.senderGap + m.columnGap + m.indicatorWidth + m.dateWidth + m.trailing
        let room = (width - reserved - minimumSubject).rounded(.down)
        let senderWidth = max(min(m.senderMin, narrowSenderMin), min(preferred, room))
        let senderStart = m.leading
        let subjectStart = senderStart + senderWidth + m.senderGap
        let dateEnd = width - m.trailing
        let dateStart = dateEnd - m.dateWidth
        let indicatorStart = dateStart - m.indicatorWidth
        let subjectEnd = max(subjectStart, indicatorStart - m.columnGap)
        return Columns(dotCenterX: m.dotCenterX, sender: senderStart...(senderStart + senderWidth),
                       subject: subjectStart...subjectEnd, indicators: indicatorStart...dateStart, date: dateStart...dateEnd)
    }
}

// Handed to a background thread to be freed; nothing reads it afterwards, so the non-Sendable contents are safe
private final class Retired: @unchecked Sendable {
    let value: Any
    init(_ value: Any) { self.value = value }
}
