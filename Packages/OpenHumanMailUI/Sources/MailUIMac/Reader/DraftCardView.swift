import AppKit
import MailFeatures
import MailModel
import MailTheme
import MailUI

/// An unsent draft at the end of its conversation: "Draft", its recipients and the start of its text. A click (or
/// Edit) opens it in the composer under the conversation; Discard removes it after the undo window.
@MainActor
final class DraftCardView: NSView {
    let id: DraftKey
    private(set) var card: ReaderDraftCard
    var onEdit: (() -> Void)?
    var onDiscard: (() -> Void)?
    let separator: HairlineView
    let plate: ReaderPlateView
    let titleLabel: NSTextField
    let recipientsLabel: NSTextField
    let statusLabel: NSTextField
    let dateLabel: NSTextField
    let previewLabel: NSTextField
    private(set) var editButton: ReaderButton!
    private(set) var discardButton: ReaderButton!
    private let theme: ThemeTokens
    private let format: ThreadRowFormatting

    init(_ draft: DraftSummary, theme: ThemeTokens, format: ThreadRowFormatting, now: Date) {
        id = draft.id
        card = ReaderDraftCard(draft)
        self.theme = theme
        self.format = format
        separator = HairlineView(theme: theme)
        plate = ReaderPlateView(theme: theme)
        titleLabel = readerLabel(card.title, MessageHeaderView.senderStyle(theme), theme.component.row.draft)
        recipientsLabel = readerLabel(card.recipients, theme.typeMeta, theme.textSecondary)
        statusLabel = readerLabel(card.status ?? "", theme.typeMeta, theme.textDanger)
        dateLabel = readerLabel(format.listDate(card.updatedAt, now: now), theme.typeMeta, theme.textTertiary)
        previewLabel = NSTextField(wrappingLabelWithString: "")
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        editButton = ReaderButton.icon("pencil", help: String(localized: "Edit draft"), theme: theme) { [weak self] in
            self?.onEdit?()
        }
        discardButton = ReaderButton.icon("trash", help: String(localized: "Discard draft"), theme: theme) { [weak self] in
            self?.onDiscard?()
        }
        previewLabel.maximumNumberOfLines = 2
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.cell?.truncatesLastVisibleLine = true
        previewLabel.isSelectable = false
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        applyPreview()
        statusLabel.isHidden = card.status == nil
        for label in [titleLabel, statusLabel, dateLabel] {
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let trailing = NSStackView(views: [statusLabel, dateLabel, editButton, discardButton])
        trailing.orientation = .horizontal
        trailing.alignment = .centerY
        trailing.spacing = theme.space2
        trailing.setCustomSpacing(theme.space4, after: dateLabel)
        trailing.translatesAutoresizingMaskIntoConstraints = false
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        for v in [separator, plate, titleLabel, recipientsLabel, trailing, previewLabel] as [NSView] { addSubview(v) }
        let padding = MessageContainerView.horizontalPadding(theme)
        NSLayoutConstraint.activate([
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.topAnchor.constraint(equalTo: topAnchor),
            plate.leadingAnchor.constraint(equalTo: leadingAnchor),
            plate.trailingAnchor.constraint(equalTo: trailingAnchor),
            plate.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: theme.space1),
            plate.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -theme.space1),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            titleLabel.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: theme.cardContentInsetY),
            recipientsLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: theme.space2),
            recipientsLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            recipientsLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -theme.space5),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: CGFloat(theme.space2) - padding),
            trailing.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            previewLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding),
            previewLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
            previewLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: theme.space3),
            previewLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -theme.cardContentInsetY),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(card.accessibilityLabel)
        setAccessibilityHelp(String(localized: "Opens the draft"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    var previewText: String { previewLabel.stringValue }

    func update(_ draft: DraftSummary, now: Date) {
        let next = ReaderDraftCard(draft)
        let date = format.listDate(next.updatedAt, now: now)
        if dateLabel.stringValue != date {
            dateLabel.attributedStringValue = readerText(date, theme.typeMeta, theme.textTertiary)
        }
        guard next != card else { return }
        card = next
        titleLabel.attributedStringValue = readerText(next.title, MessageHeaderView.senderStyle(theme), theme.component.row.draft)
        recipientsLabel.attributedStringValue = readerText(next.recipients, theme.typeMeta, theme.textSecondary)
        statusLabel.attributedStringValue = readerText(next.status ?? "", theme.typeMeta, theme.textDanger)
        statusLabel.isHidden = next.status == nil
        applyPreview()
        setAccessibilityLabel(next.accessibilityLabel)
    }

    private func applyPreview() {
        let empty = card.preview.isEmpty
        previewLabel.stringValue = empty ? String(localized: "No text") : card.preview
        previewLabel.font = theme.typeReader.font
        previewLabel.textColor = (empty ? theme.textTertiary : theme.textSecondary).nsColor
    }

    var isHovered: Bool { plate.look == .hover }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { plate.look = .hover }
    override func mouseExited(with event: NSEvent) { plate.look = .none }
    override func mouseDown(with event: NSEvent) { onEdit?() }
    override func accessibilityPerformPress() -> Bool { onEdit?(); return true }
}
