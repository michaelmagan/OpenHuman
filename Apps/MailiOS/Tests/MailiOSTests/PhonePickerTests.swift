import Foundation
import MailFeatures
import MailModel
import Testing
@testable import OpenHumanMail

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PhonePickerTests {
    @Test func aTimeRequestIsIdentifiedByItselfNotItsPayload() {
        let first = PhoneTimePickRequest(purpose: .snooze, threads: [])
        let second = PhoneTimePickRequest(purpose: .snooze, threads: [])
        #expect(first == first)
        #expect(first != second)
        #expect(Set([first, first, second]).count == 2)
    }

    @Test func aTimeRequestKeepsItsCallbackAndDefaults() {
        var chosen: [TimeChoice] = []
        let request = PhoneTimePickRequest(purpose: .sendLater, threads: []) { chosen.append($0) }
        #expect(request.onlyIfNoReply == nil)
        #expect(request.model == nil)
        request.onChoose?(.clearReminder)
        #expect(chosen == [.clearReminder])
    }

    @Test func purposesMapToThePickerKinds() {
        for kind in TimePickerKind.allCases {
            #expect(PhoneTimePurpose(kind).kind == kind)
        }
    }

    @Test func theTimePickerPresentsAsASheetAndTheReviewQueueFullScreen() async {
        let phone = await loadedPhone()
        phone.present(.timePicker(PhoneTimePickRequest(purpose: .remind, threads: [])))
        #expect(phone.isShowing(.timePicker))
        #expect(phone.sheet?.style == .sheet)
        phone.present(.reviewQueue)
        phone.sheetDidDismiss()
        #expect(phone.sheet?.style == .fullScreen)
    }
}
