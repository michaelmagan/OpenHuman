import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

// A draft sent from Gmail's own client (web or phone) keeps its thread, but the sent copy gets a new message id and a
// Message-ID header Gmail generates. Sending it again from here must not send a second copy without asking.
@Suite struct SentElsewhereTests {
    private func ownMessageID(_ h: WriteHarness, _ id: DraftID) throws -> String {
        let account = try h.store.accounts().first { $0.id == h.account }
        return DraftMessage.messageID(for: try h.draft(id), account: account)
    }

    private func drain(_ h: WriteHarness, _ drainer: OperationDrainer, until op: OperationID,
                       passes limit: Int = 200) async throws {
        var passes = 0
        while try h.store.operation(op)?.status == .pending, passes < limit {
            await drainer.drainOnce()
            guard try h.store.operation(op)?.status == .pending,
                  let wake = try h.store.nextWakeTime(account: h.account) else { break }
            h.instant.advance(by: .seconds(max(0, wake.timeIntervalSince(h.clock.now)) + 0.01))
            passes += 1
        }
    }

    // Uploads a draft, then sends it from Gmail's own client a minute later. Returns the sent copy's id.
    private func sentFromGmailClient(_ h: WriteHarness, _ drainer: OperationDrainer, _ id: DraftID) async throws
        -> (copy: String, uploaded: DraftListItem) {
        let uploaded = try await h.upload(id, drainer: drainer)
        let gmailDraft = try #require(uploaded.gmailDraftID).rawValue
        let sent = await h.gmail.sendDraftFromGmailClient(id: gmailDraft, date: h.clock.now.addingTimeInterval(60))
        let copy = try #require(sent)
        return (copy, uploaded)
    }

    // The first send finds the Gmail draft gone and nothing it can recognise: it fails as gone, sending nothing
    private func sendFindsItGone(_ h: WriteHarness, _ drainer: OperationDrainer, _ id: DraftID) async throws {
        let first = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(first)
        try await drain(h, drainer, until: first.sendOperationID)
        let code = try h.store.operation(first.sendOperationID)?.lastErrorCode
        #expect(code == "draft_gone")
        let failed = try h.draft(id)
        #expect(failed.state == .failed && failed.lastError == MailStore.gmailDraftGoneSendError)
    }

    // MARK: What Gmail's own client does

    @Test func gmailsOwnClientSendsADraftUnderNewIdsInTheSameThread() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft(cc: ["carol@example.com"])
        let (copy, uploaded) = try await sentFromGmailClient(h, drainer, id)
        let thread = try #require(uploaded.gmailThreadID).rawValue
        #expect(copy != uploaded.gmailMessageID?.rawValue, "the sent copy has a new message id")
        let members = await h.gmail.messageIDs(inThread: thread)
        #expect(members == [copy], "it stays in the draft's thread, and the draft is gone")
        let raw = try await h.rawOnGmail(copy)
        let ours = SendPipeline.bare(try ownMessageID(h, id))
        #expect(!raw.contains(ours), "Gmail replaced the draft's Message-ID")
        let drafts = try await h.gmailDraftIDs()
        #expect(drafts.isEmpty)
    }

    // MARK: Send again after the draft was sent from another client

    @Test func sendAgainAfterADraftWasSentFromGmailsClientSendsNothingUntilTheUserConfirms() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft(cc: ["carol@example.com"])
        let (copy, _) = try await sentFromGmailClient(h, drainer, id)
        try await sendFindsItGone(h, drainer, id)

        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        let carried = try h.store.sendProgress(again.sendOperationID)
        #expect(carried.recreateGoneDraft && carried.looksForSentElsewhere)
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID)

        let code = try h.store.operation(again.sendOperationID)?.lastErrorCode
        #expect(code == "sent_elsewhere")
        let held = try h.draft(id)
        #expect(held.state == .failed && held.lastError == MailStore.mayHaveBeenSentElsewhereError)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(await h.gmail.callCount(.createDraft) == 1, "the Gmail draft was not created again")
        let sentBefore = try await h.sentOnGmail()
        #expect(sentBefore == [copy], "no second copy went out")
        #expect(events.sent.isEmpty)

        try await h.syncer.refreshDrafts()
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.lastError == MailStore.mayHaveBeenSentElsewhereError,
                "the drafts sweep keeps the text")

        // Sending again after the warning is the user's confirmation
        let confirmed = try h.store.send(id, undoWindow: .zero, origin: .app)
        let progress = try h.store.sendProgress(confirmed.sendOperationID)
        #expect(progress.sentElsewhereConfirmed && !progress.looksForSentElsewhere)
        h.advancePast(confirmed)
        try await drain(h, drainer, until: confirmed.sendOperationID)
        let status = try h.store.operation(confirmed.sendOperationID)?.status
        #expect(status == .succeeded)
        #expect(await h.gmail.callCount(.createDraft) == 2)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let sentAfter = try await h.sentOnGmail()
        #expect(sentAfter.count == 2)
        let done = try h.draft(id)
        #expect(done.state == .sent)
    }

    @Test(arguments: [true, false])
    func anUnrelatedLaterSentMessageInTheThreadDoesNotHoldTheSend(differentSubject: Bool) async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let uploaded = try await h.upload(id, drainer: drainer)
        let thread = try #require(uploaded.gmailThreadID).rawValue
        try await h.gmail.deleteDraft(id: try #require(uploaded.gmailDraftID).rawValue)
        let subject = differentSubject ? "Another topic" : "Synthetic draft"
        let to = differentSubject ? "bob@example.com" : "carol@example.com"
        let other = await h.gmail.deliver(from: h.gmail.accountEmail, to: to, subject: subject, labels: ["SENT"],
                                          threadID: thread, date: h.clock.now.addingTimeInterval(60))
        try await sendFindsItGone(h, drainer, id)

        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID)

        let status = try h.store.operation(again.sendOperationID)?.status
        #expect(status == .succeeded)
        #expect(await h.gmail.callCount(.createDraft) == 2, "the Gmail draft was created again")
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let sent = try await h.sentOnGmail()
        #expect(sent.count == 2 && sent.contains(other.messageID))
        let done = try h.draft(id)
        #expect(done.state == .sent)
        #expect(events.sent.map(\.0) == [id])
    }

    // MARK: Failing safe

    @Test func aThreadThatCannotBeReadSendsNothing() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        let (copy, uploaded) = try await sentFromGmailClient(h, drainer, id)
        try await sendFindsItGone(h, drainer, id)
        let thread = try #require(uploaded.gmailThreadID).rawValue
        await h.gmail.failThread(thread, with: .server(status: 503, message: nil))

        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID, passes: 30)

        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(await h.gmail.callCount(.createDraft) == 1, "the Gmail draft was not created again")
        let sent = try await h.sentOnGmail()
        #expect(sent == [copy])
        let state = try h.draft(id).state
        #expect(state == .sending || state == .failed)
    }

    @Test func aDraftWithNoKnownThreadIsHeldNotSent() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        probe.answerCreatedDraftsWithoutThread(true)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        let (copy, uploaded) = try await sentFromGmailClient(h, drainer, id)
        #expect(uploaded.gmailThreadID == nil)
        try await sendFindsItGone(h, drainer, id)

        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID)

        let code = try h.store.operation(again.sendOperationID)?.lastErrorCode
        #expect(code == "sent_elsewhere")
        let held = try h.draft(id)
        #expect(held.state == .failed && held.lastError == MailStore.mayHaveBeenSentElsewhereError)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(await h.gmail.callCount(.createDraft) == 1)
        let sent = try await h.sentOnGmail()
        #expect(sent == [copy])
        #expect(events.sent.isEmpty)
    }

    // MARK: An edit sent here after the Gmail draft was sent from another client

    @Test func anEditSentAfterTheDraftWasSentFromGmailsClientIsHeldNotSentTwice() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let (copy, _) = try await sentFromGmailClient(h, drainer, id)
        let edited = DraftContent(to: [EmailAddress(email: "bob@example.com")], cc: [], bcc: [],
                                  subject: "Synthetic draft", bodyHTML: "<p>Edited here</p>", attachments: [])
        _ = try h.store.updateDraft(id, content: edited, expectedVersion: nil)

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        try await drain(h, drainer, until: receipt.sendOperationID)

        let code = try h.store.operation(receipt.sendOperationID)?.lastErrorCode
        #expect(code == "sent_elsewhere")
        let held = try h.draft(id)
        #expect(held.state == .failed && held.lastError == MailStore.mayHaveBeenSentElsewhereError)
        #expect(held.content.bodyHTML == edited.bodyHTML, "the edits are kept")
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        let sent = try await h.sentOnGmail()
        #expect(sent == [copy])
        #expect(events.sent.isEmpty)
    }

    // MARK: A draft created again after its Gmail copy was gone

    private var edited: DraftContent {
        DraftContent(to: [EmailAddress(email: "bob@example.com")], cc: [], bcc: [], subject: "Synthetic draft",
                     bodyHTML: "<p>Edited here</p>", attachments: [])
    }

    // The compose window saves an edit after the phone sent the draft. Nothing is created in Gmail again, where the
    // draft would be back in Drafts on every device; it stays here with the warning. Returns the phone's copy
    private func heldByAnAutosave(_ h: WriteHarness, _ drainer: OperationDrainer, _ events: EventLog,
                                  _ id: DraftID) async throws -> String {
        let (copy, _) = try await sentFromGmailClient(h, drainer, id)
        _ = try h.store.updateDraft(id, content: edited, expectedVersion: nil)
        let save = try h.store.saveDraftRemotely(id)
        await drainer.drainOnce()

        let status = try h.store.operation(save)?.status
        #expect(status == .cancelled)
        let held = try h.draft(id)
        #expect(held.state == .failed && held.lastError == MailStore.heldAsSentElsewhereError && !held.isDirty)
        #expect(held.content.bodyHTML == edited.bodyHTML, "the edits are kept")
        #expect(await h.gmail.callCount(.createDraft) == 1, "the Gmail draft was not created again")
        let drafts = try await h.gmailDraftIDs()
        #expect(drafts.isEmpty)
        #expect(events.sendFailures.map(\.1) == [MailStore.heldAsSentElsewhereError])

        try await h.syncer.refreshDrafts()
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.lastError == MailStore.heldAsSentElsewhereError,
                "the drafts sweep keeps the text")
        return copy
    }

    // The user may not have seen the autosave's warning (the compose window was still open), so their Send is not a
    // confirmation: it looks again, finds the phone's copy and asks, sending nothing
    @Test func aSendAfterAnAutosaveHeldTheDraftLooksAgainAndAsksFirst() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let copy = try await heldByAnAutosave(h, drainer, events, id)

        let first = try h.store.send(id, undoWindow: .zero, origin: .app)
        let progress = try h.store.sendProgress(first.sendOperationID)
        #expect(!progress.sentElsewhereConfirmed && progress.looksForSentElsewhere)
        h.advancePast(first)
        try await drain(h, drainer, until: first.sendOperationID)
        let code = try h.store.operation(first.sendOperationID)?.lastErrorCode
        #expect(code == "sent_elsewhere")
        let held = try h.draft(id)
        #expect(held.state == .failed && held.lastError == MailStore.mayHaveBeenSentElsewhereError)
        #expect(held.content.bodyHTML == edited.bodyHTML)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(await h.gmail.callCount(.createDraft) == 1)
        let sent = try await h.sentOnGmail()
        #expect(sent == [copy], "no second copy went out")
        #expect(events.sent.isEmpty)
    }

    // Phone sends, an autosave holds, Send looks and asks, and Send again after that warning sends it, once
    @Test func aSecondSendAfterTheSendTimeWarningSendsIt() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let copy = try await heldByAnAutosave(h, drainer, events, id)

        let first = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(first)
        try await drain(h, drainer, until: first.sendOperationID)
        let code = try h.store.operation(first.sendOperationID)?.lastErrorCode
        #expect(code == "sent_elsewhere")
        #expect(await h.gmail.callCount(.sendDraft) == 0)

        let confirmed = try h.store.send(id, undoWindow: .zero, origin: .app)
        let progress = try h.store.sendProgress(confirmed.sendOperationID)
        #expect(progress.sentElsewhereConfirmed && !progress.looksForSentElsewhere)
        h.advancePast(confirmed)
        try await drain(h, drainer, until: confirmed.sendOperationID)
        let status = try h.store.operation(confirmed.sendOperationID)?.status
        #expect(status == .succeeded)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let sent = try await h.sentOnGmail()
        #expect(sent.count == 2 && sent.contains(copy))
        let done = try h.draft(id)
        #expect(done.state == .sent)
        #expect(events.sent.map(\.0) == [id])
    }

    // The user was told the draft is gone, edited it, and an autosave created it again in a thread of its own (a new
    // message answers nothing, so Gmail does not keep it in the old thread). A Send later still looks in the old thread,
    // an edit after that warning asks again, and only sending right after the warning sends it
    @Test func aDraftCreatedAgainAfterTheGoneWarningIsHeldAtSendAndAskedAgainAfterAnEdit() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let (copy, uploaded) = try await sentFromGmailClient(h, drainer, id)
        try await sendFindsItGone(h, drainer, id)

        _ = try h.store.updateDraft(id, content: edited, expectedVersion: nil)
        let recreated = try await h.upload(id, drainer: drainer)
        #expect(recreated.state == .editing && recreated.lastError == nil, "no second notice that it is gone")
        #expect(await h.gmail.callCount(.createDraft) == 2)
        let oldThread = try #require(uploaded.gmailThreadID)
        #expect(recreated.gmailThreadID != nil && recreated.gmailThreadID != oldThread)

        let later = try h.store.send(id, undoWindow: .zero, origin: .app)
        let carried = try h.store.sendProgress(later.sendOperationID)
        #expect(carried.looksForSentElsewhere && carried.elsewhereThreadIDs == [oldThread.rawValue])
        h.advancePast(later)
        try await drain(h, drainer, until: later.sendOperationID)
        let code = try h.store.operation(later.sendOperationID)?.lastErrorCode
        #expect(code == "sent_elsewhere")
        let held = try h.draft(id)
        #expect(held.state == .failed && held.lastError == MailStore.mayHaveBeenSentElsewhereError)
        #expect(await h.gmail.callCount(.sendDraft) == 0)

        // An edit after the warning asks again
        var rewritten = edited
        rewritten.bodyHTML = "<p>Edited again</p>"
        _ = try h.store.updateDraft(id, content: rewritten, expectedVersion: nil)
        try await h.upload(id, drainer: drainer)
        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        let asked = try h.store.sendProgress(again.sendOperationID)
        #expect(asked.looksForSentElsewhere && !asked.sentElsewhereConfirmed)
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID)
        let againCode = try h.store.operation(again.sendOperationID)?.lastErrorCode
        #expect(againCode == "sent_elsewhere")
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        let sentBefore = try await h.sentOnGmail()
        #expect(sentBefore == [copy])

        // Sending right after the warning sends it, once
        let confirmed = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(confirmed)
        try await drain(h, drainer, until: confirmed.sendOperationID)
        let status = try h.store.operation(confirmed.sendOperationID)?.status
        #expect(status == .succeeded)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(await h.gmail.callCount(.createDraft) == 2)
        let sentAfter = try await h.sentOnGmail()
        #expect(sentAfter.count == 2)
        #expect(events.sent.map(\.0) == [id])
    }

    // The phone deleted the draft rather than sending it: the edit is created again quietly and sends at once
    @Test func anAutosaveAfterTheDraftWasDeletedElsewhereCreatesItAgainAndItSends() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let uploaded = try await h.upload(id, drainer: drainer)
        try await h.gmail.deleteDraft(id: try #require(uploaded.gmailDraftID).rawValue)

        _ = try h.store.updateDraft(id, content: edited, expectedVersion: nil)
        let recreated = try await h.upload(id, drainer: drainer)
        #expect(recreated.state == .editing && recreated.lastError == nil)
        #expect(events.sendFailures.isEmpty)

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        try await drain(h, drainer, until: receipt.sendOperationID)
        let status = try h.store.operation(receipt.sendOperationID)?.status
        #expect(status == .succeeded)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let sent = try await h.sentOnGmail()
        #expect(sent.count == 1)
    }

    // MARK: Matching

    private func sentMessage(id: String = "m-sent", labels: [String] = ["SENT"], subject: String,
                             to: String, cc: String? = nil, bcc: String? = nil, at date: Date?) -> GmailMessage {
        var headers = [GmailHeader(name: "Subject", value: subject), GmailHeader(name: "To", value: to)]
        if let cc { headers.append(GmailHeader(name: "Cc", value: cc)) }
        if let bcc { headers.append(GmailHeader(name: "Bcc", value: bcc)) }
        let millis = date.map { String(Int64($0.timeIntervalSince1970 * 1000)) }
        return GmailMessage(id: id, threadId: "t-1", labelIds: labels, internalDate: millis,
                            payload: GmailMessagePart(headers: headers))
    }

    private let seen = Date(timeIntervalSince1970: 1_790_000_000)

    private var content: DraftContent {
        DraftContent(to: [EmailAddress(email: "Bob@Example.com")], cc: [EmailAddress(email: "carol@example.com")],
                     bcc: [EmailAddress(email: "dan@example.com")], subject: "Re:  Quarterly  plan", bodyHTML: "",
                     attachments: [])
    }

    @Test func aCopyWithTheSameSubjectAndRecipientsSentAfterTheDraftWasSeenMatches() {
        let check = SentElsewhere(content: content, after: seen)
        let later = seen.addingTimeInterval(60)
        let all = sentMessage(subject: "RE: quarterly plan", to: "Bob <bob@example.com>", cc: "carol@example.com",
                              bcc: "dan@example.com", at: later)
        #expect(check.matches(all))
        let bccDropped = sentMessage(subject: "Quarterly plan", to: "bob@example.com", cc: "carol@example.com",
                                     at: later)
        #expect(check.matches(bccDropped), "a copy that does not show Bcc still matches")
        let undated = sentMessage(subject: "Quarterly plan", to: "bob@example.com", cc: "carol@example.com", at: nil)
        #expect(check.matches(undated), "a copy with no date counts")
        let skewed = sentMessage(subject: "Quarterly plan", to: "bob@example.com", cc: "carol@example.com",
                                 at: seen.addingTimeInterval(-60))
        #expect(check.matches(skewed), "a small clock difference still counts")
        let quickFollowUp = sentMessage(subject: "Quarterly plan", to: "bob@example.com", cc: "carol@example.com",
                                        at: seen.addingTimeInterval(-SentElsewhere.clockMargin - 60))
        #expect(!check.matches(quickFollowUp), "a reply sent a few minutes before the draft was saved is not its copy")
        let unbounded = SentElsewhere(content: content, after: nil)
        let old = sentMessage(subject: "Quarterly plan", to: "bob@example.com", cc: "carol@example.com",
                              at: Date(timeIntervalSince1970: 1_000_000_000))
        #expect(unbounded.matches(old), "with no time known, any such copy counts")
    }

    // A time from this Mac's clock gets 5 minutes in all, one Gmail gave gets 2
    @Test func aTimeFromThisMacsClockAllowsFiveMinutesAndOneFromGmailTwo() {
        let fourMinutesEarlier = sentMessage(subject: "Quarterly plan", to: "bob@example.com", cc: "carol@example.com",
                                             at: seen.addingTimeInterval(-240))
        let ninetySecondsEarlier = sentMessage(subject: "Quarterly plan", to: "bob@example.com",
                                               cc: "carol@example.com", at: seen.addingTimeInterval(-90))
        let sixMinutesEarlier = sentMessage(subject: "Quarterly plan", to: "bob@example.com", cc: "carol@example.com",
                                            at: seen.addingTimeInterval(-360))

        let byMac = SentElsewhere(content: content, after: MailStore.seenByLocalClock(seen))
        #expect(byMac.matches(fourMinutesEarlier), "this Mac's clock may be minutes fast")
        #expect(byMac.matches(ninetySecondsEarlier))
        #expect(!byMac.matches(sixMinutesEarlier))

        let byGmail = SentElsewhere(content: content, after: seen)
        #expect(byGmail.matches(ninetySecondsEarlier))
        #expect(!byGmail.matches(fourMinutesEarlier), "Gmail's own date needs only the small margin")

        let millis = Int64(seen.timeIntervalSince1970 * 1000)
        let stored = MailStore.seenByLocalClock(millis)
        #expect(stored == millis - 180_000)
        #expect(MailStore.seenByLocalClock(nil as Int64?) == nil)
    }

    @Test func otherMessagesInTheThreadDoNotMatch() {
        let check = SentElsewhere(content: content, after: seen, excluding: ["m-replied"])
        let later = seen.addingTimeInterval(60)
        let before = sentMessage(subject: "Quarterly plan", to: "bob@example.com", cc: "carol@example.com",
                                 at: seen.addingTimeInterval(-3_600))
        #expect(!check.matches(before), "sent before the draft was last seen")
        let otherSubject = sentMessage(subject: "Quarterly budget", to: "bob@example.com", cc: "carol@example.com",
                                       at: later)
        #expect(!check.matches(otherSubject))
        let fewer = sentMessage(subject: "Quarterly plan", to: "bob@example.com", at: later)
        #expect(!check.matches(fewer), "different recipients")
        let more = sentMessage(subject: "Quarterly plan", to: "bob@example.com", cc: "carol@example.com, eve@example.com",
                               at: later)
        #expect(!check.matches(more))
        let draft = sentMessage(labels: ["DRAFT"], subject: "Quarterly plan", to: "bob@example.com",
                                cc: "carol@example.com", at: later)
        #expect(!check.matches(draft), "a draft is not a sent copy")
        let received = sentMessage(labels: ["INBOX"], subject: "Quarterly plan", to: "bob@example.com",
                                   cc: "carol@example.com", at: later)
        #expect(!check.matches(received))
        let replied = sentMessage(id: "m-replied", subject: "Quarterly plan", to: "bob@example.com",
                                  cc: "carol@example.com", at: later)
        #expect(!check.matches(replied), "the message the draft replies to")
    }

    @Test func subjectsAreComparedWithoutCaseSpacingOrReplyPrefixes() {
        #expect(SentElsewhere.normalizedSubject("Re: Fwd:  Hello   World ") == "hello world")
        #expect(SentElsewhere.normalizedSubject("RE : Re[2]: hello world") == "hello world")
        #expect(SentElsewhere.normalizedSubject("Reply: hello") == "reply: hello", "only whole prefixes go")
        #expect(SentElsewhere.normalizedSubject("hello world") == "hello world")
        #expect(SentElsewhere.normalizedSubject(nil).isEmpty)
        #expect(SentElsewhere.normalizedSubject("Hello") != SentElsewhere.normalizedSubject("Hello again"))
    }
}
