import MailFeatures
import MailModel
import SwiftUI

/// Who the conversation is with: their recent conversations, VIP suggestion, write to them, search their mail.
struct ContextSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey
    @State private var model: ContextSidebarModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    init(phone: PhoneMail, thread: ThreadKey) {
        self.phone = phone
        self.thread = thread
        _model = State(initialValue: ContextSidebarModel(environment: phone.environment))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.tokens.space4) {
                    if let person = model.person {
                        header(person)
                        actions
                        vip(person)
                        recent
                    } else if model.isLoading {
                        ProgressView().tint(theme.textSecondary).frame(maxWidth: .infinity).padding(.top, theme.tokens.space8)
                    } else {
                        ReaderNotice(text: "No one else is in this conversation.")
                    }
                }
                .padding(theme.tokens.space4)
            }
            .background(theme.window.ignoresSafeArea())
            .navigationTitle("Context")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .task { await model.show(thread: thread) }
    }

    private func header(_ person: ContextSidebarModel.Person) -> some View {
        HStack(spacing: theme.tokens.space3) {
            AvatarView(name: person.name, email: person.email, size: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(person.displayName)
                    .font(theme.headline)
                    .foregroundStyle(theme.textPrimary)
                if person.displayName != person.email {
                    Text(person.email)
                        .font(theme.snippet)
                        .foregroundStyle(theme.textSecondary)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        HStack(spacing: theme.tokens.space3) {
            actionButton("Write", systemImage: "square.and.pencil") {
                dismiss()
                model.compose()
            }
            actionButton("Search", systemImage: "magnifyingglass") {
                dismiss()
                model.searchPerson()
            }
        }
    }

    private func actionButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(theme.subject.weight(.medium))
                .foregroundStyle(theme.textPrimary)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(Capsule().fill(theme.pill))
                .overlay(Capsule().strokeBorder(theme.elevatedBorder, lineWidth: theme.tokens.borderWidthHairline))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func vip(_ person: ContextSidebarModel.Person) -> some View {
        if let suggestion = model.vipSuggestion {
            VStack(alignment: .leading, spacing: theme.tokens.space2) {
                Text("Make \(suggestion.displayName) a VIP?")
                    .font(theme.bodyStrong)
                    .foregroundStyle(theme.textPrimary)
                Text("Their mail is always important.")
                    .font(theme.snippet)
                    .foregroundStyle(theme.textSecondary)
                HStack(spacing: theme.tokens.space5) {
                    Button("Yes") { Task { await model.acceptVIP() } }
                    Button("No") { Task { await model.declineVIP() } }
                }
                .font(theme.subject.weight(.semibold))
                .foregroundStyle(theme.textLink)
            }
            .padding(theme.tokens.space4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()
        } else if let message = model.vipMessage {
            Text(message)
                .font(theme.snippet)
                .foregroundStyle(theme.textSecondary)
        } else if model.personIsVIP {
            Label("VIP", systemImage: "star.fill")
                .font(theme.subject.weight(.medium))
                .foregroundStyle(theme.textWarning)
        }
    }

    @ViewBuilder
    private var recent: some View {
        if !model.recent.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("Recent")
                    .font(theme.date)
                    .foregroundStyle(theme.textTertiary)
                    .padding(.horizontal, theme.tokens.space2)
                    .padding(.bottom, theme.tokens.space2)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(Array(model.recent.enumerated()), id: \.element.id) { index, item in
                        Button {
                            dismiss()
                            model.open(item.id)
                        } label: {
                            HStack(spacing: theme.tokens.space3) {
                                if item.isUnread {
                                    Circle().fill(theme.unreadDot).frame(width: 8, height: 8)
                                        .accessibilityLabel("Unread")
                                }
                                Text(item.subject.isEmpty ? "(no subject)" : item.subject)
                                    .font(theme.subject)
                                    .foregroundStyle(theme.textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: theme.tokens.space2)
                                Text(phone.formatting.listDate(item.date, now: Date()))
                                    .font(theme.date)
                                    .foregroundStyle(theme.textTertiary)
                                    .fixedSize()
                            }
                            .padding(.horizontal, theme.tokens.space4)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if index < model.recent.count - 1 {
                            Rectangle().fill(theme.hairline).frame(height: theme.tokens.borderWidthHairline)
                                .padding(.leading, theme.tokens.space4)
                        }
                    }
                }
                .cardSurface()
            }
        }
    }
}
