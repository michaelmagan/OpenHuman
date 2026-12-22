import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

@MainActor
@Suite struct FailedOperationNoticesTests {
    let key = ThreadKey(account: AccountID(1), rowID: 1, gmailThreadID: GmailThreadID("t1"))
    let other = ThreadKey(account: AccountID(1), rowID: 2, gmailThreadID: GmailThreadID("t2"))

    func info(_ kind: String, _ threads: [ThreadKey], id: Int64 = 1) -> FailedOperationInfo {
        FailedOperationInfo(id: id, account: AccountID(1), kind: kind, threads: threads, errorCode: "server_503",
                            failedAt: fixedNow)
    }

    func failures(_ store: FakeMailStore) async -> [FailedOperationInfo] {
        do {
            for try await list in store.failedOperations(nil) { return list }
        } catch {}
        return []
    }

    @Test func onlyTriageChangesCanBeRetriedAndTheWordsCarryNoContent() {
        #expect(FailedOperationNotices.command(for: info("markDone", [key])) == .markDone([key]))
        #expect(FailedOperationNotices.command(for: info("moveToInbox", [key])) == .moveToInbox([key]))
        #expect(FailedOperationNotices.command(for: info("trash", [key, other])) == .trash([key, other]))
        #expect(FailedOperationNotices.command(for: info("markSpam", [key])) == .markSpam([key]))
        #expect(FailedOperationNotices.command(for: info("star", [key])) == .star([key]))
        #expect(FailedOperationNotices.command(for: info("modifyLabels", [key])) == nil, "label ids are not kept")
        #expect(FailedOperationNotices.command(for: info("sendDraft", [])) == nil)
        #expect(FailedOperationNotices.command(for: info("markDone", [])) == nil, "nothing to run it on")
        #expect(FailedOperationNotices.message(for: info("markDone", [key])) == "Couldn't mark 1 conversation done")
        #expect(FailedOperationNotices.message(for: info("trash", [key, other])) == "Couldn't move 2 conversations to Trash")
        #expect(FailedOperationNotices.message(for: info("sendDraft", [])) == "Gmail didn't send a message. It's still in Drafts.")
        #expect(FailedOperationNotices.message(for: info("modifyLabels", [key, other])) == "Couldn't change labels on 2 conversations")
        #expect(FailedOperationNotices.message(for: info("createLabel", [])) == "Couldn't create a label in Gmail")
    }

    @Test func aFailureIsSaidOnceAndALabelEditOffersDismissOnly() {
        let env = AppEnvironment.fake(corpus: .make(threadCount: 3, now: fixedNow))
        let notices = FailedOperationNotices(environment: env)
        notices.present([info("modifyLabels", [key])])
        notices.present([info("modifyLabels", [key])])
        let said = env.notices.toasts.filter { $0.message == "Couldn't change labels on 1 conversation" }
        #expect(said.count == 1, "the same failure is said once")
        #expect(said.first?.style == .error && said.first?.expiresAt == nil, "an error that stays until answered")
        #expect(said.first?.actionTitle == "Dismiss" && said.first?.secondaryActionTitle == nil)
    }

    @Test func retryRunsTheCommandAgainAndClearsTheRefusedOne() async throws {
        let f = ActionFixture(options: .init(remoteAck: .manual))
        await f.loaded()
        let target = try #require(f.router.list?.cursor)
        #expect(await f.run(.markDone))
        f.store.failRemote(code: "server_503")
        let refused = await failures(f.store)
        #expect(refused.map(\.kind) == ["markDone"] && refused.first?.threads == [target])

        let notices = FailedOperationNotices(environment: f.env)
        let follow = Task { await notices.run() }
        defer { follow.cancel() }
        let message = "Couldn't mark 1 conversation done"
        await eventually { f.env.notices.toasts.contains { $0.message == message } }
        let toast = try #require(f.env.notices.toasts.first { $0.message == message })
        #expect(toast.style == .error && toast.expiresAt == nil)
        #expect(toast.actionTitle == "Retry" && toast.secondaryActionTitle == "Dismiss")

        await f.env.notices.activate(toast.id)
        await eventuallyAsync { await failures(f.store).isEmpty }
        f.store.acknowledgeRemote()
        await eventually { f.rows.first { $0.id == target } == nil }
        #expect(!f.env.notices.toasts.contains { $0.message == message })
    }

    // Retry runs the refused change on the messages it held; a reply that arrived since stays in the Inbox, unread
    @Test func retryLeavesAReplyThatArrivedSinceAlone() async throws {
        let f = ActionFixture(options: .init(remoteAck: .manual))
        await f.loaded()
        let target = try #require(f.router.list?.cursor)
        #expect(await f.run(.markDone))
        f.store.failRemote(code: "server_503")
        #expect(await failures(f.store).count == 1)
        let reply = f.store.deliverMessage(account: target.account, to: target,
                                           from: EmailAddress(name: "Sender", email: "sender@example.com"))

        let notices = FailedOperationNotices(environment: f.env)
        let follow = Task { await notices.run() }
        defer { follow.cancel() }
        await eventually { f.env.notices.toasts.contains { $0.actionTitle == "Retry" } }
        let toast = try #require(f.env.notices.toasts.first { $0.actionTitle == "Retry" })
        await f.env.notices.activate(toast.id)
        await eventuallyAsync { await failures(f.store).isEmpty }
        f.store.acknowledgeRemote()
        await eventually { f.rows.contains { $0.id == target } }
        let labels = f.store.serverLabels(of: reply)
        #expect(labels.isSuperset(of: [GmailLabelID("INBOX"), GmailLabelID("UNREAD")]), "the reply is not archived")
        #expect(f.rows.contains { $0.id == target }, "the conversation stays in the Inbox for its reply")
    }

    // A failure already retried or dismissed elsewhere, or taken in by the retry of another, is gone. A Retry that
    // still reaches it says nothing: there is no failure left to report
    @Test func aRetryOfAFailureClearedElsewhereSaysNothing() async throws {
        let f = ActionFixture(options: .init(remoteAck: .manual))
        await f.loaded()
        #expect(await f.run(.markDone))
        f.store.failRemote(code: "server_503")
        let failure = try #require(await failures(f.store).first)
        let command = try #require(FailedOperationNotices.command(for: failure))
        try await f.store.dismissFailedOperation(failure.id)

        await f.env.actions.threadActions?.retry(failure, as: command)
        #expect(!f.env.notices.toasts.contains { $0.message == Titles.failure(command) })
    }

    // The retry of an untrash takes in the failed Inbox step; that step's notice closes instead of offering a Retry
    @Test func aNoticeClosesWhenItsFailureIsGone() {
        let env = AppEnvironment.fake(corpus: .make(threadCount: 3, now: fixedNow))
        let notices = FailedOperationNotices(environment: env)
        let errors = { env.notices.toasts.filter { $0.style == .error } }
        notices.present([info("untrash", [key], id: 1), info("moveToInbox", [key], id: 2)])
        #expect(errors().count == 2)

        notices.present([info("untrash", [key], id: 1)])
        #expect(errors().count == 1, "the notice whose failure is gone closes")
        #expect(errors().first?.message == Titles.failure(.untrash([key])))
        notices.present([info("untrash", [key], id: 1)])
        #expect(errors().count == 1)
        notices.present([])
        #expect(errors().isEmpty)
    }

    @Test func aRetryWithNothingLeftToChangeSaysSo() async throws {
        let f = ActionFixture(options: .init(remoteAck: .manual))
        await f.loaded()
        #expect(await f.run(.markDone))
        f.store.failRemote(code: "server_503")
        let failure = try #require(await failures(f.store).first)
        let command = try #require(FailedOperationNotices.command(for: failure))
        f.store.removeThreads(Set(failure.threads))

        await f.env.actions.threadActions?.retry(failure, as: command)
        #expect(f.env.notices.toasts.contains { $0.message == "Nothing left to change" })
        #expect(await failures(f.store).isEmpty)
    }

    @Test func dismissRemovesItFromTheList() async throws {
        let f = ActionFixture(options: .init(remoteAck: .manual))
        await f.loaded()
        #expect(await f.run(.toggleStar))
        f.store.failRemote(code: "server_503")
        #expect(await failures(f.store).count == 1)
        let notices = FailedOperationNotices(environment: f.env)
        let follow = Task { await notices.run() }
        defer { follow.cancel() }
        await eventually { f.env.notices.toasts.contains { $0.secondaryActionTitle == "Dismiss" } }
        let toast = try #require(f.env.notices.toasts.first { $0.secondaryActionTitle == "Dismiss" })
        await f.env.notices.activateSecondary(toast.id)
        await eventuallyAsync { await failures(f.store).isEmpty }
    }
}
