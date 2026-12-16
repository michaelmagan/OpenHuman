import Foundation
import OpenHumanLinks
import Testing
@testable import OpenHumanMail

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("ShareHandoffTests-\(UUID().uuidString)", isDirectory: true)
}

private func makeFile(_ name: String, in folder: URL, bytes: Int = 16) throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    try Data(repeating: 7, count: bytes).write(to: url)
    return url
}

@MainActor
private final class FakeOpener: ShareDraftOpening {
    var canOpenDraft = true
    var accepts = true
    var opened: [(prefill: ComposePrefill, files: [URL])] = []

    func openDraft(_ prefill: ComposePrefill, files: [URL]) -> Bool {
        guard accepts else { return false }
        opened.append((prefill, files))
        return true
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SharePayloadParsingTests {
    private let id = "0F6E3C1A-5B2D-4C7E-9A11-2B3C4D5E6F70"

    @Test func theShareLinkRoundTripsItsId() throws {
        let url = try #require(ShareLink.url(for: id))
        #expect(url.absoluteString == "openhuman://compose?share=\(id)")
        #expect(ShareLink.shareID(from: url) == id)
        #expect(ShareLink.carriesShare(url))
    }

    @Test func aMalformedOrForeignLinkIsNotAShare() throws {
        #expect(ShareLink.shareID(from: try #require(URL(string: "openhuman://compose?share=../../etc"))) == nil)
        #expect(ShareLink.carriesShare(try #require(URL(string: "openhuman://compose?share=../../etc"))), "taken, never routed")
        #expect(ShareLink.shareID(from: try #require(URL(string: "openhuman://compose?to=a@example.test"))) == nil)
        #expect(!ShareLink.carriesShare(try #require(URL(string: "openhuman://compose?to=a@example.test"))))
        #expect(ShareLink.shareID(from: try #require(URL(string: "https://compose?share=\(id)"))) == nil)
        #expect(ShareLink.shareID(from: try #require(URL(string: "openhuman://search?share=\(id)"))) == nil)
    }

    @Test func theSubjectComesFromTheTitleThenTheTextThenTheLink() throws {
        let link = try #require(URL(string: "https://example.test/page"))
        let titled = ShareDraft.subjectAndBody(pieces: [.link(link), .text("https://example.test/page")], title: "A page")
        #expect(titled.subject == "A page")
        #expect(titled.body == "https://example.test/page", "a text that repeats the link is dropped")
        let texted = ShareDraft.subjectAndBody(pieces: [.text("First line\nSecond"), .link(link)], title: nil)
        #expect(texted.subject == "First line")
        #expect(texted.body == "First line\nSecond\n\nhttps://example.test/page")
        #expect(ShareDraft.subjectAndBody(pieces: [.link(link)], title: nil).subject == "example.test")
    }

    @Test func filesNameTheSubjectWhenThereIsNothingElse() throws {
        let one = ShareDraft.subjectAndBody(pieces: [.file(URL(fileURLWithPath: "/x/Plan.pdf"), name: "Plan.pdf")], title: nil)
        #expect(one.subject == "Plan.pdf" && one.body == nil)
        let two = ShareDraft.subjectAndBody(pieces: [.file(URL(fileURLWithPath: "/x/a"), name: "a"),
                                                     .file(URL(fileURLWithPath: "/x/b"), name: "b")], title: nil)
        #expect(two.subject == "2 files")
    }

    @Test func aLongBodyIsCutToTheLinkLimit() {
        let text = String(repeating: "x", count: SharePayloadStore.maxBodyBytes + 500)
        #expect(ShareDraft.subjectAndBody(pieces: [.text(text)], title: nil).body?.utf8.count == SharePayloadStore.maxBodyBytes)
    }

    @Test func recipientsAreSplitDedupedAndMustLookLikeAddresses() {
        #expect(ShareDraft.recipients(from: "a@example.test, B@example.test; a@example.test  nobody @x")
                == ["a@example.test", "B@example.test"])
        #expect(ShareDraft.recipients(from: "").isEmpty)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SharePayloadStoreTests {
    @Test func aPayloadAndItsFilesRoundTrip() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharePayloadStore(root: root.appendingPathComponent("shares"))
        let id = SharePayloadStore.makeID()
        try store.begin(id: id)
        let source = try makeFile("Report.pdf", in: root.appendingPathComponent("src"), bytes: 100)
        let staged = try store.stage(source, in: id, existing: [])
        #expect(staged == SharePayload.File(name: "Report.pdf", size: 100))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = SharePayload(id: id, createdAt: now, to: ["a@example.test"], subject: "Hi", body: "Body", files: [staged])
        try store.write(payload)
        let loaded = try #require(store.load(id, now: now.addingTimeInterval(60)))
        #expect(loaded.payload == payload)
        #expect(loaded.files.map(\.lastPathComponent) == ["Report.pdf"])
        #expect(try Data(contentsOf: loaded.files[0]).count == 100)
        store.delete(id)
        #expect(store.load(id, now: now) == nil)
    }

    @Test func namesAreMadeSafeAndUnique() {
        #expect(SharePayloadStore.safeName("../../etc/passwd") == "passwd")
        #expect(SharePayloadStore.safeName(".hidden") == "hidden")
        #expect(SharePayloadStore.safeName("a:b\\c.txt") == "abc.txt")
        #expect(SharePayloadStore.safeName("   ") == "attachment")
        #expect(SharePayloadStore.safeName(String(repeating: "n", count: 300) + ".pdf").count <= 120)
        #expect(SharePayloadStore.uniqueName("a.pdf", among: ["A.pdf", "a 2.pdf"]) == "a 3.pdf")
        #expect(SharePayloadStore.uniqueName("b", among: ["a"]) == "b")
    }

    @Test func twoFilesWithOneNameKeepBoth() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharePayloadStore(root: root.appendingPathComponent("shares"))
        let id = SharePayloadStore.makeID()
        try store.begin(id: id)
        let first = try makeFile("photo.jpg", in: root.appendingPathComponent("a"))
        let second = try makeFile("photo.jpg", in: root.appendingPathComponent("b"))
        let one = try store.stage(first, in: id, existing: [])
        let two = try store.stage(second, in: id, existing: [one])
        #expect(one.name == "photo.jpg" && two.name == "photo 2.jpg")
    }

    @Test func theLimitsRefuseTooManyFilesAndTooManyBytes() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharePayloadStore(root: root.appendingPathComponent("shares"))
        let id = SharePayloadStore.makeID()
        try store.begin(id: id)
        let source = try makeFile("f.bin", in: root.appendingPathComponent("src"), bytes: 10)
        let many = (0..<SharePayloadStore.maxFiles).map { SharePayload.File(name: "f\($0)", size: 1) }
        #expect(throws: SharePayloadError.tooManyFiles) { try store.stage(source, in: id, existing: many) }
        let heavy = [SharePayload.File(name: "big", size: SharePayloadStore.maxTotalBytes)]
        #expect(throws: SharePayloadError.tooLarge) { try store.stage(source, in: id, existing: heavy) }
        #expect(throws: SharePayloadError.invalidID) { try store.begin(id: "../x") }
    }

    @Test func aStalePayloadIsGoneAndPendingIDsComeOldestFirst() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharePayloadStore(root: root.appendingPathComponent("shares"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func save(_ age: TimeInterval) throws -> String {
            let id = SharePayloadStore.makeID()
            try store.begin(id: id)
            try store.write(SharePayload(id: id, createdAt: now.addingTimeInterval(-age), subject: "s"))
            return id
        }
        let newer = try save(60)
        let older = try save(3_600)
        let stale = try save(SharePayloadStore.lifetime + 1)
        #expect(store.pendingIDs(now: now) == [older, newer])
        #expect(!FileManager.default.fileExists(atPath: store.directory(for: stale).path), "the stale folder is removed")
    }

    @Test func aPayloadFromAnotherVersionOrWithAPathInAFileNameIsNotTrusted() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharePayloadStore(root: root.appendingPathComponent("shares"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = SharePayloadStore.makeID()
        try store.begin(id: id)
        var payload = SharePayload(id: id, createdAt: now, files: [SharePayload.File(name: "../../escape", size: 1)])
        try store.write(payload)
        #expect(try #require(store.load(id, now: now)).files.isEmpty)
        payload.version = 99
        try store.write(payload)
        #expect(store.load(id, now: now) == nil)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SharePickupTests {
    private func saved(_ store: SharePayloadStore, root: URL, subject: String = "Hi", fileName: String? = nil, at now: Date) throws
        -> String {
        let id = SharePayloadStore.makeID()
        try store.begin(id: id)
        var files: [SharePayload.File] = []
        if let fileName {
            files = [try store.stage(try makeFile(fileName, in: root.appendingPathComponent("src-\(id)")), in: id, existing: [])]
        }
        try store.write(SharePayload(id: id, createdAt: now, to: ["a@example.test"], subject: subject, body: "Body", files: files))
        return id
    }

    @Test func aQueuedShareOpensADraftWithItsFilesAndIsDeleted() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharePayloadStore(root: root.appendingPathComponent("shares"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = try saved(store, root: root, fileName: "Plan.pdf", at: now)
        let pickup = SharePickup(store: { store })
        let opener = FakeOpener()
        pickup.enqueue(id.lowercased())
        #expect(pickup.drain(into: opener, now: now) == 1)
        #expect(opener.opened.count == 1)
        #expect(opener.opened[0].prefill == ComposePrefill(to: ["a@example.test"], subject: "Hi", body: "Body"))
        #expect(opener.opened[0].files.map(\.lastPathComponent) == ["Plan.pdf"])
        #expect(store.load(id, now: now) == nil, "deleted after the hand-off")
        #expect(pickup.queue.isEmpty)
        #expect(pickup.drain(into: opener, now: now) == 0, "a second look finds nothing")
    }

    @Test func nothingOpensUntilTheMailboxIsReadyAndNothingIsLost() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharePayloadStore(root: root.appendingPathComponent("shares"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = try saved(store, root: root, at: now)
        let pickup = SharePickup(store: { store })
        let opener = FakeOpener()
        opener.canOpenDraft = false
        pickup.enqueue(id)
        #expect(pickup.drain(into: opener, now: now) == 0 && pickup.drain(into: nil, now: now) == 0)
        #expect(store.load(id, now: now) != nil && pickup.queue == [id])
        opener.canOpenDraft = true
        opener.accepts = false
        #expect(pickup.drain(into: opener, now: now) == 0)
        #expect(store.load(id, now: now) != nil, "a refused draft keeps its payload")
        opener.accepts = true
        #expect(pickup.drain(into: opener, now: now) == 1)
    }

    @Test func aMissingPayloadIsDroppedAndTheNextOneStillOpens() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharePayloadStore(root: root.appendingPathComponent("shares"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let real = try saved(store, root: root, subject: "Real", at: now)
        let pickup = SharePickup(store: { store })
        let opener = FakeOpener()
        pickup.enqueue(SharePayloadStore.makeID())
        pickup.enqueue(real)
        #expect(pickup.drain(into: opener, now: now) == 1)
        #expect(opener.opened.map { $0.prefill.subject } == ["Real"])
    }

    @Test func waitingPayloadsAreQueuedWhenNoLinkArrived() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharePayloadStore(root: root.appendingPathComponent("shares"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try saved(store, root: root, subject: "One", at: now.addingTimeInterval(-10))
        let second = try saved(store, root: root, subject: "Two", at: now)
        let pickup = SharePickup(store: { store })
        pickup.enqueueWaiting(now: now)
        pickup.enqueue(first)
        #expect(pickup.queue == [first, second], "no duplicates, oldest first")
    }
}
