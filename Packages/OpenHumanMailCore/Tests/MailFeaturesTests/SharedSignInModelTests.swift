import Foundation
import MailModel
import OpenHumanCore
import Synchronization
import Testing
@testable import MailFeatures

private final class SharedFake: AccountManaging {
    private let listed: [String]
    private let result: Result<AccountID, AccountSetupError>
    private let used = Mutex<[String]>([])

    init(listed: [String], result: Result<AccountID, AccountSetupError> = .success(AccountID(3))) {
        self.listed = listed
        self.result = result
    }

    var used_: [String] { used.withLock { $0 } }

    func oauthClientStatus() -> AsyncStream<OAuthClientStatus> {
        AsyncStream { $0.yield(.configured(source: .file)); $0.finish() }
    }
    func importOAuthClient(json: Data) async throws {}
    func addAccount(loginHint: String?) async throws -> AccountID { AccountID(1) }
    func sharedSignIns() async -> [String] { listed }
    func useSharedSignIn(email: String) async throws -> AccountID {
        used.withLock { $0.append(email) }
        return try result.get()
    }
}

@MainActor
private func readyModel(_ fake: SharedFake) async -> (SignInModel, Task<Void, Never>) {
    let model = SignInModel(accounts: fake)
    let runner = Task { await model.run() }
    await eventually { model.phase == .ready }
    return (model, runner)
}

@MainActor
@Test func sharedSignInsLoadWithTheClientStatus() async {
    let (model, runner) = await readyModel(SharedFake(listed: ["person@example.com"]))
    defer { runner.cancel() }
    #expect(model.sharedSignIns == ["person@example.com"])
    #expect(model.usingSharedSignIn == nil)
}

@MainActor
@Test func usingASharedSignInSignsIn() async {
    let fake = SharedFake(listed: ["person@example.com"])
    let (model, runner) = await readyModel(fake)
    defer { runner.cancel() }
    var signedIn: AccountID?
    model.onSignedIn = { signedIn = $0 }
    model.useSharedSignIn("person@example.com")
    #expect(model.phase == .signingIn)
    #expect(model.usingSharedSignIn == "person@example.com")
    await eventually { model.phase == .signedIn(AccountID(3)) }
    #expect(signedIn == AccountID(3))
    #expect(fake.used_ == ["person@example.com"])
    #expect(model.usingSharedSignIn == nil)
}

@MainActor
@Test func anAddressThatIsNotListedDoesNothing() async {
    let fake = SharedFake(listed: ["person@example.com"])
    let (model, runner) = await readyModel(fake)
    defer { runner.cancel() }
    model.useSharedSignIn("other@example.com")
    #expect(model.phase == .ready)
    #expect(model.usingSharedSignIn == nil)
    #expect(fake.used_.isEmpty)
}

@MainActor
@Test func aFailedSharedSignInReturnsToReadyWithTheMessage() async {
    let fake = SharedFake(listed: ["person@example.com"], result: .failure(AccountSetupError(.failed, "Try again.")))
    let (model, runner) = await readyModel(fake)
    defer { runner.cancel() }
    model.useSharedSignIn("person@example.com")
    await eventually { model.phase == .ready }
    #expect(model.errorMessage == "Try again.")
    #expect(model.usingSharedSignIn == nil)
}
