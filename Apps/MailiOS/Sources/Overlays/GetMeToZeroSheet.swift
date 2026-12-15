import MailFeatures
import MailModel
import SwiftUI

/// Archives old inbox mail in one step: pick an age, see the count, confirm.
struct GetMeToZeroSheet: View {
    let phone: PhoneMail
    @State private var model: GetMeToZeroModel?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let model {
                GetMeToZeroContent(model: model)
                    .onChange(of: model.isClosed) { _, closed in if closed { dismiss() } }
                    .task { await model.load(from: phone.environment.data) }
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

    private func release(_ model: GetMeToZeroModel) {
        let overlays = phone.environment.overlays
        if case .zero(let shown) = overlays.overlay, shown === model { overlays.overlay = .none }
    }

    private func adoptOrMake() -> GetMeToZeroModel? {
        let overlays = phone.environment.overlays
        if case .zero(let shown) = overlays.overlay {
            overlays.overlay = .none
            return shown
        }
        guard let account = phone.active?.id else {
            dismiss()
            return nil
        }
        return overlays.makeGetMeToZero(account: account)
    }
}

private struct GetMeToZeroContent: View {
    @Bindable var model: GetMeToZeroModel
    @Environment(\.touch) private var theme

    var body: some View {
        PickerChrome(title: model.title, onClose: { model.close() }) {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.tokens.space4) {
                    VStack(spacing: 0) {
                        ForEach(Array(GetMeToZeroModel.Age.allCases.enumerated()), id: \.element.id) { index, age in
                            Button { model.age = age } label: {
                                HStack {
                                    Text(age.title).font(theme.body).foregroundStyle(theme.textPrimary)
                                    Spacer()
                                    if model.age == age {
                                        Image(systemName: "checkmark").foregroundStyle(theme.accent)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, theme.tokens.space5)
                                .frame(minHeight: 54)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(model.age == age ? .isSelected : [])
                            if index < GetMeToZeroModel.Age.allCases.count - 1 { PickerRowSeparator() }
                        }
                    }
                    .cardSurface()
                    VStack(spacing: 0) {
                        Toggle("Keep unread", isOn: $model.keepUnread)
                            .padding(.horizontal, theme.tokens.space5)
                            .frame(minHeight: 54)
                        PickerRowSeparator()
                        Toggle("Keep starred", isOn: $model.keepStarred)
                            .padding(.horizontal, theme.tokens.space5)
                            .frame(minHeight: 54)
                    }
                    .font(theme.body)
                    .cardSurface()
                    status
                    Button { model.confirm() } label: {
                        Text(model.confirmTitle)
                            .font(theme.bodyStrong)
                            .foregroundStyle(theme.onAccent)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(RoundedRectangle(cornerRadius: theme.radiusCard).fill(theme.accent))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isLoading || model.matchCount == 0)
                    .opacity(model.isLoading || model.matchCount == 0 ? 0.4 : 1)
                    Text("Archived mail stays in Done and search. Undo for 7 days.")
                        .font(theme.date)
                        .foregroundStyle(theme.textTertiary)
                }
                .padding(.horizontal, theme.tokens.space4)
                .padding(.top, theme.tokens.space3)
                .padding(.bottom, theme.tokens.space8)
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if let error = model.loadError {
            Text(error).font(theme.date).foregroundStyle(theme.textWarning)
        } else if model.isLoading {
            HStack(spacing: theme.tokens.space2) {
                ProgressView()
                Text("Counting…").font(theme.date).foregroundStyle(theme.textSecondary)
            }
        } else if model.matchCount == 0 {
            Text("Nothing to archive with these choices").font(theme.date).foregroundStyle(theme.textSecondary)
        } else if model.isPartial {
            Text("The newest part of a large inbox").font(theme.date).foregroundStyle(theme.textSecondary)
        }
    }
}
