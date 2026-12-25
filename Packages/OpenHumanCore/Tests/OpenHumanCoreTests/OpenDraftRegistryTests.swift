import Foundation
import Testing
@testable import OpenHumanCore

@Suite struct OpenDraftRegistryTests {
    @Test func aDraftStaysOpenUntilEveryComposerLetsGo() {
        let registry = OpenDraftRegistry()
        let draft = DraftID("draft-a")
        #expect(!registry.isOpen(draft))
        registry.opened(draft)
        registry.opened(draft)
        #expect(registry.isOpen(draft) && registry.openDrafts == [draft])
        registry.closed(draft)
        #expect(registry.isOpen(draft), "a second composer still has it")
        registry.closed(draft)
        #expect(!registry.isOpen(draft) && registry.openDrafts.isEmpty)
        registry.closed(draft)
        #expect(!registry.isOpen(draft), "an extra close changes nothing")
    }

    @Test func watchersHearOnceTheLastComposerCloses() async {
        let registry = OpenDraftRegistry()
        let a = DraftID("draft-a")
        let b = DraftID("draft-b")
        let closes = registry.closes()
        registry.opened(a)
        registry.opened(a)
        registry.opened(b)
        registry.closed(a)
        registry.closed(b)
        registry.closed(a)
        var heard: [DraftID] = []
        for await draft in closes {
            heard.append(draft)
            if heard.count == 2 { break }
        }
        #expect(heard == [b, a])
    }
}
