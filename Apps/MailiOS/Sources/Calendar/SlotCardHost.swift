import MailFeatures
import MailModel
import SwiftUI

/// Whether a chip starts an event instead of a reply, and the short text of a scheduling card, apart from the view.
enum SlotCardPresentation {
    static func startsEvent(_ chip: ReplySuggestion) -> Bool {
        if case .createEvent = chip.kind { return true }
        return false
    }

    static func short(_ text: String) -> String {
        text.count <= 24 ? text : String(text.prefix(23)).trimmingCharacters(in: .whitespaces) + "…"
    }

    @MainActor static func followUpQuestion(_ context: SchedulingReplyContext, assistant: SchedulingAssistant) -> String {
        context.conflicts.isEmpty
            ? String(localized: "Reply sent. Add \(assistant.clockText(context.proposal.start)) to your calendar?")
            : String(localized: "Reply sent. What about \(short(context.conflicts[0].title))?")
    }
}

/// The scheduling card of a conversation that proposes a time: the quick answers, the conflict, the choice of reply
/// and the follow-up after sending. The assistant reads the calendar and writes only what the user chooses.
struct SlotCardHost: View {
    let phone: PhoneMail
    let thread: ThreadKey
    var showsChips = true
    @Environment(\.touch) private var theme

    var body: some View {
        if let assistant = phone.environment.scheduling {
            card(assistant)
        }
    }

    private func card(_ assistant: SchedulingAssistant) -> some View {
        let chips = showsChips ? assistant.suggestions(for: thread) : []
        let followUp = assistant.followUp.flatMap { $0.context.thread == thread ? $0 : nil }
        let checking = showsChips && assistant.status[thread] == .checking
        let failure: String? = if case .failed(let why)? = assistant.status[thread] { why } else { nil }
        return VStack(alignment: .leading, spacing: theme.tokens.space3) {
            if let followUp {
                followUpCard(assistant, followUp)
            } else if checking {
                Text("Checking your calendar…").font(theme.snippet).foregroundStyle(theme.textTertiary)
            } else {
                if !chips.isEmpty { chipList(assistant, chips) }
                if let failure { Text(verbatim: failure).font(theme.snippet).foregroundStyle(theme.textSecondary) }
                if assistant.conflictThread == thread { conflictDetail(assistant) }
                if assistant.pickerThread == thread { optionsPicker(assistant) }
                if assistant.isDrafting {
                    Text("Writing the reply…").font(theme.snippet).foregroundStyle(theme.textTertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: thread) { await assistant.analyze(thread) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.scheduling")
    }

    // MARK: Chips

    private func chipList(_ assistant: SchedulingAssistant, _ chips: [ReplySuggestion]) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            ForEach(chips) { chip in
                Button { use(chip, assistant) } label: {
                    Text(verbatim: chip.label).font(theme.snippet)
                        .foregroundStyle(chip.isWarning ? theme.textWarning : theme.textPrimary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, theme.tokens.space3)
                        .background(Capsule().fill(theme.sunken))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint(chip.help)
                .accessibilityIdentifier("scheduling.chip.\(chip.id)")
            }
        }
        .accessibilityIdentifier("scheduling.chips")
    }

    private func use(_ chip: ReplySuggestion, _ assistant: SchedulingAssistant) {
        Task {
            // A reply opens as a draft through the composer's own presentation; an event begins in the sidebar.
            _ = await assistant.use(chip, in: thread)
            if SlotCardPresentation.startsEvent(chip), phone.environment.calendarSidebar?.draft != nil {
                phone.presentNested(.eventEditor(PhoneEventEditorRoute(thread: thread, adoptsDraft: true)))
            }
        }
    }

    // MARK: Conflict

    @ViewBuilder
    private func conflictDetail(_ assistant: SchedulingAssistant) -> some View {
        if let analysis = assistant.analyses[thread], let event = analysis.conflicts.first {
            panel {
                Text(verbatim: event.title).font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
                Text(verbatim: assistant.slotText(SchedulingSlot(start: event.start, end: event.end)))
                    .font(theme.snippet).foregroundStyle(theme.textSecondary)
                if !event.attendees.isEmpty {
                    Text("With \(event.attendees.map { $0.name ?? $0.email }.joined(separator: ", "))")
                        .font(theme.snippet).foregroundStyle(theme.textSecondary).lineLimit(2)
                }
                if analysis.moves == nil {
                    Text("Mail can't move this one (someone else organizes it, or there's no free slot).")
                        .font(theme.caption).foregroundStyle(theme.textTertiary)
                }
                if let moves = analysis.moves {
                    wide(String(localized: "Accept \(assistant.clockText(analysis.proposal.start)) and move \(SlotCardPresentation.short(event.title))"),
                         id: "scheduling.conflict.move") {
                        Task { _ = await assistant.draft(.acceptAndMove(moves), in: thread) }
                    }
                }
                wide(String(localized: "Keep"), id: "scheduling.conflict.keep") { assistant.conflictThread = nil }
            }
            .accessibilityIdentifier("scheduling.conflict")
        }
    }

    // MARK: Reply options

    private func optionsPicker(_ assistant: SchedulingAssistant) -> some View {
        panel {
            Text("Reply with").font(theme.caption).foregroundStyle(theme.textTertiary)
            ForEach(Array(assistant.options(for: thread).enumerated()), id: \.offset) { index, option in
                wide(assistant.title(of: option, in: thread), id: "scheduling.option.\(index)") {
                    Task { _ = await assistant.draft(option, in: thread) }
                }
            }
            Text("The reply opens as a draft. Nothing is sent.").font(theme.caption).foregroundStyle(theme.textTertiary)
            wide(String(localized: "Cancel"), id: "scheduling.options.cancel") { assistant.pickerThread = nil }
        }
        .accessibilityIdentifier("scheduling.options")
    }

    // MARK: After the reply

    private func followUpCard(_ assistant: SchedulingAssistant, _ card: SchedulingAssistant.FollowUp) -> some View {
        let context = card.context
        return panel {
            Text(verbatim: SlotCardPresentation.followUpQuestion(context, assistant: assistant))
                .font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
            if let notify = assistant.notifyLine(card.moves) {
                Text(verbatim: notify).font(theme.snippet).foregroundStyle(theme.textSecondary)
            }
            if let note = card.note { Text(verbatim: note).font(theme.snippet).foregroundStyle(theme.textSecondary) }
            if let move = card.moves.first {
                wide(String(localized: "Move \(SlotCardPresentation.short(move.event.title)) to \(assistant.clockText(move.to.start))"),
                     id: "scheduling.followUp.move") { Task { await assistant.moveConflicts() } }
            }
            if context.conflicts.isEmpty {
                wide(String(localized: "Add to calendar"), id: "scheduling.followUp.add") {
                    Task { await assistant.acceptConflict() }
                }
            } else {
                wide(String(localized: "Accept the conflict"), id: "scheduling.followUp.accept") {
                    Task { await assistant.acceptConflict() }
                }
                wide(String(localized: "Ask for other times"), id: "scheduling.followUp.ask") {
                    Task { await assistant.followUpAskForOtherTimes() }
                }
            }
            wide(String(localized: "Dismiss"), id: "scheduling.followUp.dismiss") { assistant.dismissFollowUp() }
        }
        .accessibilityIdentifier("scheduling.followUp")
    }

    // MARK: Pieces

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) { content() }
            .padding(theme.tokens.space3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD, style: .continuous).fill(theme.sunken))
            .accessibilityElement(children: .contain)
    }

    private func wide(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title).font(theme.snippet).foregroundStyle(theme.textLink)
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

/// The scheduling card on its own, for a conversation whose reader row hands it over.
struct SlotCardSheet: View {
    let phone: PhoneMail
    let thread: ThreadKey
    @Environment(\.dismiss) private var dismiss
    @Environment(\.touch) private var theme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.tokens.space3) {
                    if phone.environment.scheduling == nil {
                        Text("Times aren't available here.").font(theme.snippet).foregroundStyle(theme.textSecondary)
                    } else {
                        SlotCardHost(phone: phone, thread: thread)
                    }
                }
                .padding(theme.tokens.space4)
            }
            .background(theme.window)
            .navigationTitle("Suggested times")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .calendarToasts(phone)
    }
}
