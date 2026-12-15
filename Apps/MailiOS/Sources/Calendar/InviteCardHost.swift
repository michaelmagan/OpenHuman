import MailFeatures
import MailModel
import SwiftUI

/// What an invitation card shows for a message, apart from the view.
enum InviteCardPresentation {
    enum Mode: Equatable {
        /// No card: the message isn't an invitation, or it is still loading.
        case hidden
        /// A reply or a counter proposal: one line.
        case compact
        case full
        /// The sender's own email is showing; only the way back to the card remains.
        case original
    }

    @MainActor
    static func mode(for key: MessageKey, in center: InviteCenter) -> Mode {
        guard let card = center.card(for: key) else { return .hidden }
        if center.originals.contains(key) { return .original }
        switch card.kind {
        case .reply, .counter: return .compact
        default: return .full
        }
    }

    static func symbol(_ response: CalendarResponse?) -> String {
        switch response {
        case .accepted?: "checkmark.circle.fill"
        case .declined?: "xmark.circle.fill"
        case .tentative?: "questionmark.circle.fill"
        default: "circle"
        }
    }

    static func spoken(_ guest: InviteCard.Guest) -> String {
        var parts = [guest.isMe ? String(localized: "You") : guest.title]
        if guest.isOrganizer { parts.append(String(localized: "organizer")) }
        if guest.isOptional { parts.append(String(localized: "optional")) }
        switch guest.response {
        case .accepted?: parts.append(String(localized: "accepted"))
        case .declined?: parts.append(String(localized: "declined"))
        case .tentative?: parts.append(String(localized: "maybe"))
        default: parts.append(String(localized: "no answer yet"))
        }
        return parts.joined(separator: ", ")
    }

    /// Long notes start folded.
    static func foldsNotes(_ notes: String) -> Bool {
        notes.count > 240 || notes.split(separator: "\n").count > 3
    }

    /// The answers that cover a whole series, offered for a repeating invitation that isn't blocked.
    static let seriesAnswers: [CalendarResponse] = [.accepted, .tentative, .declined]

    static func seriesTitle(_ response: CalendarResponse) -> String {
        switch response {
        case .accepted: String(localized: "Yes to all events")
        case .tentative: String(localized: "Maybe to all events")
        default: String(localized: "No to all events")
        }
    }
}

/// The invitation card of one message in the reader: when and where, who, the answer, and Remove.
struct InviteCardHost: View {
    let phone: PhoneMail
    let message: MessageKey
    @Environment(\.touch) private var theme
    @Environment(\.openURL) private var openURL

    private var center: InviteCenter { phone.environment.invites }

    var body: some View {
        if let card = center.card(for: message) {
            Group {
                switch InviteCardPresentation.mode(for: message, in: center) {
                case .original: originalToggle(showing: true)
                case .compact: compact(card)
                default: full(card)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("reader.invite")
            .confirmationDialog(center.removalQuestion.map { _ in String(localized: "Remove from calendar") } ?? "",
                                isPresented: removalShown, titleVisibility: .visible,
                                presenting: center.removalQuestion.flatMap { $0.message == message ? $0 : nil }) { question in
                ForEach(question.scopes, id: \.self) { scope in
                    Button(question.buttonTitle(scope), role: .destructive) {
                        Task { await center.confirmRemoval(scope, question: question.id) }
                    }
                }
                Button("Cancel", role: .cancel) { center.cancelRemoval() }
            } message: { question in
                Text(question.text)
            }
        }
    }

    // Why: the center owns the question; Cancel is the only way out, so a tap on a choice can't race a second dismissal
    private var removalShown: Binding<Bool> {
        Binding(get: { center.removalQuestion?.message == message }, set: { _ in })
    }

    // MARK: Full card

    private func full(_ card: InviteCard) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space4) {
            status(card)
            VStack(alignment: .leading, spacing: theme.tokens.space3) {
                HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space2) {
                    Text(verbatim: card.title).font(theme.bodyStrong)
                        .foregroundStyle(card.kind == .cancelled ? theme.textTertiary : theme.textPrimary)
                        .strikethrough(card.kind == .cancelled)
                        .accessibilityAddTraits(.isHeader)
                    if card.isUpdate {
                        Text("Updated").font(theme.caption).foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, theme.tokens.space2).padding(.vertical, 1)
                            .background(Capsule().fill(theme.sunken))
                    }
                }
                row("When") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: card.when).font(theme.body).foregroundStyle(theme.textPrimary)
                        if let repeats = card.repeats { secondary(repeats) }
                        if let note = card.whenNote { secondary(note) }
                        if let conflict = card.conflict, card.kind == .request {
                            Text(verbatim: conflict).font(theme.snippet).foregroundStyle(theme.textWarning)
                                .accessibilityIdentifier("invite.conflict")
                        }
                    }
                }
                if let place = card.location { row("Where") { placeView(place, link: card.locationLink) } }
                if !card.guests.isEmpty { row("Who") { guests(card) } }
                if let notes = card.notes { row("About") { about(notes) } }
                if let join = card.join, card.kind != .cancelled { joinButton(join) }
            }
            originalToggle(showing: false)
        }
        .padding(theme.tokens.space4)
        .background(RoundedRectangle(cornerRadius: theme.tokens.radiusMD, style: .continuous).fill(theme.sunken))
    }

    @ViewBuilder
    private func status(_ card: InviteCard) -> some View {
        if card.kind == .cancelled {
            Text("Cancelled").font(theme.bodyStrong).foregroundStyle(theme.textDanger)
                .accessibilityLabel("This event was cancelled").accessibilityIdentifier("invite.cancelled")
        } else if card.offersRSVP, let state = center.removalStates[message] {
            removalState(state)
        } else if card.offersRSVP {
            let block = center.answerBlock(for: message)
            answers(card, block: block)
            if let block {
                Label(block, systemImage: "lock.fill").font(theme.caption).foregroundStyle(theme.textWarning)
                    .accessibilityIdentifier("invite.reason")
            }
            if center.connectPrompt == message { connectPrompt }
            if let note = center.notes[message], note != block {
                Text(verbatim: note).font(theme.snippet).foregroundStyle(theme.textSecondary)
                    .accessibilityIdentifier("invite.note")
            }
        } else if card.isOutdated {
            secondary(String(localized: "This invitation was updated. Answer the newest one."))
        }
    }

    private func answers(_ card: InviteCard, block: String?) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            RSVPButtons(selected: card.response, isEnabled: block == nil, idPrefix: "invite.rsvp") { choice in
                Task { await center.respond(choice, to: message) }
            }
            HStack(spacing: theme.tokens.space3) {
                if card.invite.repeats, block == nil {
                    Menu {
                        ForEach(InviteCardPresentation.seriesAnswers, id: \.self) { response in
                            Button(InviteCardPresentation.seriesTitle(response)) {
                                Task { await center.respond(response, to: message, wholeSeries: true) }
                            }
                        }
                    } label: {
                        Text("Whole series").font(theme.snippet).foregroundStyle(theme.textSecondary)
                            .frame(minHeight: 44)
                    }
                    .accessibilityLabel("Answer the whole series")
                    .accessibilityIdentifier("invite.moreOptions")
                }
                Spacer(minLength: 0)
                if block == nil, center.offersRemoval(message), center.removalQuestion?.message != message {
                    Button { center.askToRemove(message) } label: {
                        Label("Remove", systemImage: "calendar.badge.minus").font(theme.snippet)
                            .foregroundStyle(theme.textSecondary).frame(minHeight: 44)
                    }
                    .accessibilityLabel("Remove from calendar")
                    .accessibilityHint("Asks first. Removes your copy without answering.")
                    .accessibilityIdentifier("invite.remove")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Answer the invitation")
    }

    @ViewBuilder
    private func removalState(_ state: InviteRemovalState) -> some View {
        switch state {
        case .pending:
            Label("Removing from your calendar. Undo keeps it.", systemImage: "calendar.badge.minus")
                .font(theme.snippet).foregroundStyle(theme.textSecondary).accessibilityIdentifier("invite.removing")
        case .removed:
            Label("Removed from your calendar. It stays on the organizer's calendar.", systemImage: "calendar.badge.minus")
                .font(theme.snippet).foregroundStyle(theme.textSecondary).accessibilityIdentifier("invite.removed")
        }
        if let note = center.notes[message] { secondary(note) }
    }

    private var connectPrompt: some View {
        HStack(spacing: theme.tokens.space2) {
            Button("Connect calendar to respond") {
                center.dismissConnectPrompt()
                phone.presentNested(.calendarConnect)
            }
            .font(theme.snippet).frame(minHeight: 44).accessibilityIdentifier("invite.connect")
            Spacer(minLength: 0)
            Button { center.dismissConnectPrompt() } label: {
                Image(systemName: "xmark").font(theme.caption).foregroundStyle(theme.textTertiary)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Dismiss")
        }
    }

    // MARK: Rows

    private func row<Content: View>(_ label: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(theme.caption).textCase(.uppercase).foregroundStyle(theme.textTertiary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func secondary(_ text: String) -> some View {
        Text(verbatim: text).font(theme.snippet).foregroundStyle(theme.textSecondary)
    }

    private func placeView(_ place: String, link: URL?) -> some View {
        Group {
            if let link {
                Button { openURL(link) } label: {
                    Text(verbatim: place).font(theme.body).foregroundStyle(theme.textLink)
                        .multilineTextAlignment(.leading).frame(minHeight: 44, alignment: .leading)
                }
                .accessibilityLabel("\(place), show in Maps")
                .accessibilityIdentifier("invite.where")
            } else {
                Text(verbatim: place).font(theme.body).foregroundStyle(theme.textPrimary)
            }
        }
    }

    private func guests(_ card: InviteCard) -> some View {
        let all = card.guests
        let expanded = center.expandedGuests.contains(message)
        let shown = expanded ? all : Array(all.prefix(InviteCardBuilder.visibleGuests))
        return VStack(alignment: .leading, spacing: theme.tokens.space1) {
            ForEach(shown) { guest in
                HStack(spacing: theme.tokens.space2) {
                    Image(systemName: InviteCardPresentation.symbol(guest.response)).font(theme.caption)
                        .foregroundStyle(guest.response == .declined ? theme.textDanger : theme.textSecondary)
                        .accessibilityHidden(true)
                    Text(verbatim: guest.title).font(theme.snippet).foregroundStyle(theme.textPrimary)
                        .lineLimit(1).truncationMode(.middle)
                    if guest.isOrganizer {
                        Text("organizer").font(theme.caption).foregroundStyle(theme.textSecondary)
                    } else if guest.isOptional {
                        Text("optional").font(theme.caption).foregroundStyle(theme.textTertiary)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(InviteCardPresentation.spoken(guest))
            }
            if all.count > shown.count {
                Button("and \(all.count - shown.count) more") { center.toggleGuests(message) }
                    .font(theme.snippet).frame(minHeight: 44)
            }
        }
    }

    private func about(_ notes: String) -> some View {
        let open = center.expandedNotes.contains(message)
        let folds = InviteCardPresentation.foldsNotes(notes)
        return VStack(alignment: .leading, spacing: theme.tokens.space1) {
            Text(verbatim: notes).font(theme.snippet).foregroundStyle(theme.textPrimary)
                .lineLimit(open || !folds ? nil : 3).textSelection(.enabled)
            if folds {
                Button(open ? "Show less" : "Show more") { center.toggleNotes(message) }
                    .font(theme.snippet).frame(minHeight: 44).accessibilityIdentifier("invite.showMore")
            }
        }
    }

    private func joinButton(_ join: InviteCard.Join) -> some View {
        Button { openURL(join.url) } label: {
            Label(join.title, systemImage: "video.fill").font(theme.bodyStrong).foregroundStyle(theme.onAccent)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Capsule().fill(theme.accent))
        }
        .accessibilityIdentifier("invite.join")
    }

    private func originalToggle(showing: Bool) -> some View {
        Button(showing ? "Show invitation" : "Show original") { center.toggleOriginal(message) }
            .font(theme.snippet).frame(minHeight: 44).accessibilityIdentifier("invite.showOriginal")
    }

    // MARK: Reply and counter proposal

    private func compact(_ card: InviteCard) -> some View {
        VStack(alignment: .leading, spacing: theme.tokens.space2) {
            HStack(alignment: .firstTextBaseline, spacing: theme.tokens.space2) {
                Image(systemName: card.kind == .counter ? "clock.arrow.circlepath"
                      : InviteCardPresentation.symbol(card.invite.attendees.first?.response))
                    .foregroundStyle(theme.textSecondary).accessibilityHidden(true)
                Text(verbatim: card.compactLine ?? card.title).font(theme.bodyStrong).foregroundStyle(theme.textPrimary)
            }
            .accessibilityElement(children: .combine).accessibilityIdentifier("invite.reply")
            secondary(card.title + " · " + card.when)
            originalToggle(showing: false)
        }
    }
}
