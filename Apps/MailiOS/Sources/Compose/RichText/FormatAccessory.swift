import MailFeatures
import MailRender
import Observation
import SwiftUI
import UIKit

/// What the keyboard accessory shows and does. The editor updates `state`; the buttons call back into the editor.
@MainActor @Observable
final class FormatBarModel {
    var state = ComposeFormatState()
    var isPlainText = false
    var theme: TouchTheme = .light
    @ObservationIgnored var command: (ComposeFormatCommand) -> Void = { _ in }
    @ObservationIgnored var changeLevel: (_ outdent: Bool) -> Void = { _ in }
    @ObservationIgnored var attach: () -> Void = {}
    var offersAttach = true
    var insertSnippet: (() -> Void)?
    var insertMention: (() -> Void)?
    @ObservationIgnored var dismissKeyboard: () -> Void = {}
}

/// One row above the keyboard: marks, link, lists, quote, clear, attach. Scrolls sideways on a narrow phone.
struct FormatAccessoryBar: View {
    let model: FormatBarModel

    static let height: CGFloat = 48

    var body: some View {
        let theme = model.theme
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: theme.tokens.space1) {
                    if !model.isPlainText {
                        ForEach(Array(Self.groups.enumerated()), id: \.offset) { index, group in
                            if index > 0 { divider }
                            ForEach(group, id: \.self) { item in button(item) }
                        }
                        divider
                    }
                    if model.offersAttach {
                        iconButton("paperclip", label: "Attach", id: "compose.accessory.attach") { model.attach() }
                    }
                    if let insertSnippet = model.insertSnippet {
                        iconButton("text.badge.plus", label: "Snippets", id: "compose.accessory.snippets", action: insertSnippet)
                    }
                    if let insertMention = model.insertMention {
                        iconButton("at", label: "Mention", id: "compose.accessory.mention", action: insertMention)
                    }
                }
                .padding(.horizontal, theme.tokens.space3)
            }
            iconButton("keyboard.chevron.compact.down", label: "Hide keyboard", id: "compose.accessory.hide") {
                model.dismissKeyboard()
            }
            .padding(.trailing, theme.tokens.space2)
        }
        .frame(height: Self.height)
        .background(theme.window)
        .overlay(alignment: .top) {
            Rectangle().fill(theme.hairline).frame(height: theme.tokens.borderWidthHairline)
        }
    }

    enum Item: Hashable {
        case format(ComposeFormatCommand)
        case indent
        case outdent
    }

    static let groups: [[Item]] = [
        [.format(.bold), .format(.italic), .format(.underline), .format(.strikethrough)],
        [.format(.link)],
        [.format(.bulletList), .format(.numberedList), .outdent, .indent],
        [.format(.quote), .format(.clearFormatting)],
    ]

    private var divider: some View {
        Rectangle()
            .fill(model.theme.hairline)
            .frame(width: model.theme.tokens.borderWidthHairline, height: 24)
            .padding(.horizontal, model.theme.tokens.space1)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func button(_ item: Item) -> some View {
        switch item {
        case .format(let command):
            iconButton(Self.symbol(command), label: command.title, id: "compose.accessory.\(command.rawValue)",
                       isOn: model.state.isActive(command)) { model.command(command) }
        case .indent:
            iconButton("increase.indent", label: "Indent", id: "compose.accessory.indent",
                       isEnabled: model.state.list != nil) { model.changeLevel(false) }
        case .outdent:
            iconButton("decrease.indent", label: "Outdent", id: "compose.accessory.outdent",
                       isEnabled: model.state.list != nil) { model.changeLevel(true) }
        }
    }

    private func iconButton(_ symbol: String, label: String, id: String, isOn: Bool = false, isEnabled: Bool = true,
                            action: @escaping () -> Void) -> some View {
        let theme = model.theme
        return Button(action: action) {
            Image(systemName: symbol)
                .font(theme.smallIcon)
                .foregroundStyle(isOn ? theme.onAccent : (isEnabled ? theme.textPrimary : theme.textTertiary))
                .frame(width: 44, height: 44)
                .background(RoundedRectangle(cornerRadius: theme.tokens.radiusLG).fill(isOn ? theme.accent : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    static func symbol(_ command: ComposeFormatCommand) -> String {
        switch command {
        case .bold: "bold"
        case .italic: "italic"
        case .underline: "underline"
        case .strikethrough: "strikethrough"
        case .link: "link"
        case .bulletList: "list.bullet"
        case .numberedList: "list.number"
        case .quote: "text.quote"
        case .clearFormatting: "textformat"
        }
    }
}

/// The accessory as a UIKit input view, so the text view can own it.
@MainActor
final class FormatAccessoryView: UIInputView {
    private let host: UIHostingController<FormatAccessoryBar>

    init(model: FormatBarModel) {
        host = UIHostingController(rootView: FormatAccessoryBar(model: model))
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: FormatAccessoryBar.height), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: FormatAccessoryBar.height),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: FormatAccessoryBar.height)
    }
}
