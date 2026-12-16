import MailModel
import Testing
@testable import MailFeatures

@MainActor
struct DeviceWordingSettingsTests {
    @Test func settingsNotesNameTheRunningDevice() {
        let texts = [
            SpotlightSettingsModel.subjectsNote,
            AppIntentsSettingsModel.unconfirmedNote,
            FeaturesSettingsModel.info(.smartSearch).detail,
        ]
        for text in texts {
            #expect(text.contains(DeviceWording.thisDevice))
            #if os(macOS)
            #expect(text.contains("this Mac"))
            #else
            #expect(text.contains("this iPhone"))
            #expect(!text.contains("Mac"))
            #endif
        }
    }
}
