import Foundation
import Synchronization
import Testing
@testable import OpenHumanCloudSyncApple

@Suite("Cloud availability")
struct CloudAvailabilityTests {
    private let container = "iCloud.example.mail"

    private func gate(containers: [String], state: CloudAccountState = .available, preferred: String? = nil,
                      calls: Calls = Calls(), fail: Bool = false) -> CloudAvailabilityGate {
        CloudAvailabilityGate(preferredContainer: preferred,
                              entitlements: { CloudEntitlements(containerIdentifiers: containers) },
                              accountState: { id in
            calls.record(id)
            if fail { throw ProbeError.failed }
            return state
        })
    }

    @Test func noEntitlementIsUnavailableAndMakesNoCloudKitCall() async {
        let calls = Calls()
        let result = await gate(containers: [], calls: calls).check()
        #expect(result == .unavailable(.missingEntitlement))
        #expect(calls.ids.isEmpty)
    }

    @Test func aContainerThatIsNotGrantedIsUnavailableAndMakesNoCall() async {
        let calls = Calls()
        let result = await gate(containers: ["iCloud.other"], preferred: container, calls: calls).check()
        #expect(result == .unavailable(.missingEntitlement))
        #expect(calls.ids.isEmpty)
    }

    @Test func eachAccountStateThatIsNotAvailableIsUnavailableWithItsReason() async {
        let expected: [(CloudAccountState, CloudUnavailableReason)] = [
            (.noAccount, .noAccount), (.restricted, .restricted), (.couldNotDetermine, .accountUnknown),
            (.temporarilyUnavailable, .temporarilyUnavailable),
        ]
        for (state, reason) in expected {
            #expect(await gate(containers: [container], state: state).check() == .unavailable(reason))
        }
    }

    @Test func anAvailableAccountWithTheEntitlementIsAvailable() async {
        let calls = Calls()
        let result = await gate(containers: [container], preferred: container, calls: calls).check()
        #expect(result == .available(container: container))
        #expect(calls.ids == [container])
    }

    @Test func withoutAPreferredContainerTheFirstGrantedOneIsUsed() async {
        #expect(await gate(containers: [container, "iCloud.other"]).check() == .available(container: container))
    }

    @Test func aFailingAccountCheckIsUnavailable() async {
        let result = await gate(containers: [container], fail: true).check()
        #expect(!result.isAvailable)
    }

    @Test func everyReasonHasText() {
        let reasons: [CloudUnavailableReason] = [.missingEntitlement, .noAccount, .restricted, .accountUnknown,
                                                  .temporarilyUnavailable, .failed("x")]
        for reason in reasons { #expect(!reason.text.isEmpty) }
    }
}

private enum ProbeError: Error { case failed }

private final class Calls: Sendable {
    private let seen = Mutex<[String]>([])
    var ids: [String] { seen.withLock { $0 } }
    func record(_ id: String) { seen.withLock { $0.append(id) } }
}
