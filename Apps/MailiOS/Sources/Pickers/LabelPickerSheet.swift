import MailFeatures
import MailModel
import SwiftUI

/// Checkmark list that adds and removes labels on the given conversations.
struct LabelPickerSheet: View {
    let phone: PhoneMail
    let threads: [ThreadKey]

    var body: some View {
        LabelPickerHost(phone: phone, threads: threads, mode: .label)
    }
}

/// Searchable list that moves the given conversations to a label, a place or a split.
struct MovePickerSheet: View {
    let phone: PhoneMail
    let threads: [ThreadKey]

    var body: some View {
        LabelPickerHost(phone: phone, threads: threads, mode: .move)
    }
}

private struct LabelPickerHost: View {
    let phone: PhoneMail
    let threads: [ThreadKey]
    let mode: LabelPickerMode
    @State private var model: LabelPickerModel?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let model {
                LabelPickerContent(model: model)
                    .onChange(of: model.isClosed) { _, closed in if closed { dismiss() } }
                    .onDisappear {
                        model.close()
                        release(model)
                    }
            } else {
                Color.clear
            }
        }
        .onAppear { if model == nil { model = adoptOrMake() } }
    }

    private func release(_ model: LabelPickerModel) {
        let overlays = phone.environment.overlays
        if case .label(let shown) = overlays.overlay, shown === model { overlays.overlay = .none }
    }

    private func adoptOrMake() -> LabelPickerModel {
        let overlays = phone.environment.overlays
        if case .label(let shown) = overlays.overlay, shown.mode == mode, shown.targets == threads {
            overlays.overlay = .none
            return shown
        }
        return overlays.makeLabelPicker(targets: threads, mode: mode)
    }
}

private struct LabelPickerContent: View {
    @Bindable var model: LabelPickerModel
    @Environment(\.touch) private var theme

    var body: some View {
        PickerChrome(title: model.title, onClose: { model.close() }, trailing: {
            if model.mode == .label { Button("Done") { model.applyChanges() }.fontWeight(.semibold) }
        }, content: {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                        if let header = model.header(before: index) {
                            Text(header)
                                .font(theme.chip)
                                .textCase(.uppercase)
                                .foregroundStyle(theme.textTertiary)
                                .padding(.horizontal, theme.gutter)
                                .padding(.top, theme.tokens.space4)
                                .padding(.bottom, theme.tokens.space1)
                                .accessibilityAddTraits(.isHeader)
                        }
                        Button { model.choose(row) } label: { rowLabel(row) }
                            .buttonStyle(.plain)
                            .disabled(!row.isEnabled)
                    }
                    if model.rows.isEmpty {
                        Text("No labels")
                            .font(theme.body)
                            .foregroundStyle(theme.textSecondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, theme.tokens.space8)
                    }
                }
                .padding(.bottom, theme.tokens.space8)
            }
            .scrollDismissesKeyboard(.interactively)
            .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text(model.placeholder))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        })
    }

    private func rowLabel(_ row: LabelPickerModel.Row) -> some View {
        HStack(spacing: theme.tokens.space3) {
            icon(row)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 0) {
                    if let path = row.parentPath {
                        Text(path).foregroundStyle(theme.textTertiary)
                    }
                    Text(row.title).foregroundStyle(row.isEnabled ? theme.textPrimary : theme.textTertiary)
                }
                .font(theme.body)
                .lineLimit(1)
                if let reason = row.disabledReason {
                    Text(reason).font(theme.date).foregroundStyle(theme.textTertiary)
                }
            }
            Spacer(minLength: theme.tokens.space3)
            if let tag = row.tag {
                Text(tag).font(theme.chip).foregroundStyle(theme.textTertiary)
            }
            switch row.check {
            case .on?:
                Image(systemName: "checkmark").foregroundStyle(theme.accent).accessibilityLabel("Applied")
            case .mixed?:
                Image(systemName: "minus").foregroundStyle(theme.accent).accessibilityLabel("Applied to some")
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, theme.gutter)
        .frame(minHeight: 50)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func icon(_ row: LabelPickerModel.Row) -> some View {
        switch row.kind {
        case .label(let label):
            Circle()
                .fill(theme.labelColor(label.colorBackground) ?? theme.textTertiary)
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
        case .create:
            Image(systemName: "plus").foregroundStyle(theme.accent).frame(width: 12).accessibilityHidden(true)
        case .place:
            Image(systemName: "tray").foregroundStyle(theme.textSecondary).frame(width: 12).accessibilityHidden(true)
        case .split, .addSender:
            Image(systemName: "rectangle.split.3x1").foregroundStyle(theme.textSecondary).frame(width: 12)
                .accessibilityHidden(true)
        }
    }
}
