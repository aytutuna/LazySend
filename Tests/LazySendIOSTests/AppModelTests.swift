#if os(iOS)
import LazySendKit
import XCTest
@testable import LazySendIOS

@MainActor
final class AppModelTests: XCTestCase {
    private func pairedModel() throws -> (AppModel, PairedPc) {
        let model = AppModel(env: .temporary())
        let pc = PairedPc(id: "office-pc-1", name: "Office PC", fingerprint: Base64Url.encode(Data(repeating: 3, count: 32)),
                          addresses: [], port: 52734)
        try model.store.put(pc, secret: "secret")
        model.refreshPcs()
        return (model, pc)
    }

    func testRemovingAComputerPlacesWhatItAcknowledgedAndDropsItsStagingFolder() async throws {
        let (model, pc) = try pairedModel()
        let host = model.env.support.appendingPathComponent("Incoming/\(pc.id)/Office PC", isDirectory: true)
        try FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)
        try Data("whole".utf8).write(to: host.appendingPathComponent("whole.txt"))
        try Data("half".utf8).write(to: host.appendingPathComponent("0123456789abcdef.part"))
        await model.remove(pc)
        XCTAssertEqual(try Data(contentsOf: model.env.documents.appendingPathComponent("whole.txt")), Data("whole".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.env.support.appendingPathComponent("Incoming/\(pc.id)").path))
        XCTAssertTrue(model.pcs.isEmpty)
    }

    func testPartFilesOfTheSwiftLinkAreSweptOnceAndTheirRowsFail() throws {
        let env = AppEnvironment.temporary()
        let timelineFile = env.support.appendingPathComponent("timeline.json")
        let first = Timeline(file: timelineFile)
        first.add(TimelineEntry(id: "in-big", direction: .received, kind: .file, pcName: "Office PC", title: "big.bin", state: .paused, bytes: 5, totalBytes: 9,
                                fileName: "big.bin.part"))
        first.save()
        let top = env.documents.appendingPathComponent("big.bin.part")
        try Data("12345".utf8).write(to: top)
        let own = env.documents.appendingPathComponent("mine.part")
        try Data("not ours".utf8).write(to: own)
        let computer = env.documents.appendingPathComponent("Office PC", isDirectory: true)
        try FileManager.default.createDirectory(at: computer, withIntermediateDirectories: true)
        let gallery = computer.appendingPathComponent("0123456789abcdef.part")
        try Data("half".utf8).write(to: gallery)
        let model = AppModel(env: env)
        XCTAssertFalse(FileManager.default.fileExists(atPath: top.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gallery.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
        XCTAssertEqual(model.timeline.get("in-big")?.state, .failed)
        XCTAssertNil(model.timeline.get("in-big")?.fileName)
        // Once: a part written after the sweep (one the core never makes in Documents) is left alone.
        try Data("later".utf8).write(to: top)
        _ = AppModel(env: env)
        XCTAssertTrue(FileManager.default.fileExists(atPath: top.path))
    }

    func testNothingPairedShowsTheEmptyState() {
        let model = AppModel(env: .temporary())
        XCTAssertTrue(model.pcs.isEmpty)
        XCTAssertNil(model.selected)
        XCTAssertTrue(model.timeline.entries.isEmpty)
    }

    func testPairedPcIsSelected() throws {
        let (model, pc) = try pairedModel()
        XCTAssertEqual(model.selected?.id, pc.id)
    }

    func testDemoDataPairsAnOfficePcAndFillsTheTimeline() {
        let model = AppModel(env: .temporary(demo: true))
        XCTAssertEqual(model.selected?.name, "Office PC")
        XCTAssertEqual(Set(model.timeline.entries.map(\.kind)), [.text, .link, .file, .gallery])
        XCTAssertTrue(model.timeline.entries.contains { $0.state == .failed })
    }

    func testNotesAreSentAsLinkOrTextAndFailWhenThePcIsUnreachable() async throws {
        let (model, pc) = try pairedModel()
        try model.sendNote("https://alazy.app/send/", to: pc)
        try model.sendNote("see you at five", to: pc)
        await model.waitForSends()
        let link = try XCTUnwrap(model.timeline.entries.first { $0.kind == .link })
        let text = try XCTUnwrap(model.timeline.entries.first { $0.kind == .text })
        XCTAssertEqual(link.title, "https://alazy.app/send/")
        XCTAssertEqual(text.title, "see you at five")
        for entry in [link, text] {
            XCTAssertEqual(entry.direction, .sent)
            XCTAssertEqual(entry.state, .failed)
            XCTAssertEqual(entry.detail, "Office PC is not reachable")
        }
    }

    func testStopCancelsAClipSendRunningBesideTheQueue() async throws {
        let (model, _) = try pairedModel()
        var cancelled = false
        model.start("clip-1", clip: true) {
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { cancelled = true }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        model.stopSending()
        await model.waitForSends()
        XCTAssertTrue(cancelled)
    }

    func testAClipSendIsNotHeldUpByAStuckJob() async throws {
        let (model, pc) = try pairedModel()
        var release: CheckedContinuation<Void, Never>?
        model.enqueue("stuck") { await withCheckedContinuation { release = $0 } }
        try model.sendNote("held", to: pc)
        try model.sendNote("pasted", to: pc, clip: true)
        let pasted = try XCTUnwrap(model.timeline.entries.first { $0.title == "pasted" })
        var tries = 0
        while model.timeline.get(pasted.id)?.state == .active, tries < 500 {
            try await Task.sleep(nanoseconds: 20_000_000)
            tries += 1
        }
        XCTAssertEqual(model.timeline.get(pasted.id)?.state, .failed)
        let held = try XCTUnwrap(model.timeline.entries.first { $0.title == "held" })
        XCTAssertEqual(model.timeline.get(held.id)?.state, .active)
        release?.resume()
        await model.waitForSends()
        XCTAssertEqual(model.timeline.get(held.id)?.state, .failed)
    }

    func testAnEmptyNoteIsRefused() throws {
        let (model, pc) = try pairedModel()
        XCTAssertThrowsError(try model.sendNote("  \n", to: pc)) { XCTAssertEqual($0 as? NoteError, .empty) }
        XCTAssertTrue(model.timeline.entries.isEmpty)
    }

    func testACameraPhotoForADeviceThatIsGoneIsRefused() async throws {
        let model = AppModel(env: .temporary())
        do {
            _ = try await model.sendCameraPhoto(Data([0xFF, 0xD8]), to: AppModel.Target(id: "gone", name: "Gone", phone: false))
            XCTFail("the send should have been refused")
        } catch {
            XCTAssertEqual(error as? HostSendError, .notPaired)
        }
        XCTAssertTrue(model.timeline.entries.isEmpty)
    }

    func testSharedItemStaysQueuedWhileThePcIsUnreachable() async throws {
        let (model, pc) = try pairedModel()
        try model.queue.add(QueuedItem(id: "share-0001", pcId: pc.id, kind: "text", text: "from the share sheet"))
        model.drainShareQueue()
        await model.waitForSends()
        XCTAssertEqual(model.queue.items().map(\.id), ["share-0001"])
        XCTAssertEqual(model.timeline.get("share-share-0001")?.state, .failed)
    }

    private func pickedFile(_ model: AppModel, name: String = "a.txt") throws -> URL {
        let folder = model.env.support.appendingPathComponent("picked-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data("hello".utf8).write(to: url)
        return url
    }

    private func copy(_ model: AppModel, _ entry: TimelineEntry) -> URL? {
        entry.localFile.map { model.env.support.appendingPathComponent("Outgoing").appendingPathComponent($0) }
    }

    func testAFileNotDeliveredKeepsItsCopy() async throws {
        let (model, pc) = try pairedModel()
        let source = try pickedFile(model)
        model.sendFiles([source], to: pc)
        await model.waitForSends()
        let entry = try XCTUnwrap(model.timeline.entries.first)
        XCTAssertEqual(entry.state, .failed)
        XCTAssertEqual(entry.pcId, pc.id)
        let kept = try XCTUnwrap(copy(model, entry))
        XCTAssertEqual(try Data(contentsOf: kept), Data("hello".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testAFileTheComputerRefusedKeepsItsCopyForResume() async throws {
        let (model, pc) = try pairedModel()
        model.sendFiles([try pickedFile(model)], to: pc)
        await model.waitForSends()
        let id = try XCTUnwrap(model.timeline.entries.first).id
        let refusals: [(Int, String)] = [(507, "diskFull"), (422, "hashMismatch"), (500, "serverError"), (400, "badRequest")]
        for (status, code) in refusals {
            let error = LinkError.refused(status: status, code: code, message: "refused", offset: nil)
            let outcome = model.failed(error, pc: pc, entryId: id)
            model.settle(outcome, entryId: id)
            let entry = try XCTUnwrap(model.timeline.get(id))
            XCTAssertEqual(entry.state, .failed, code)
            let kept = try XCTUnwrap(copy(model, entry), code)
            XCTAssertEqual(try Data(contentsOf: kept), Data("hello".utf8), code)
        }
        model.settle(.done, entryId: id)
        XCTAssertNil(model.timeline.get(id)?.localFile)
    }

    func testAShotIsKeptWithItsRowBeforeAnythingIsQueued() async throws {
        let (model, pc) = try pairedModel()
        let target = AppModel.Target(id: pc.id, name: pc.name, phone: false)
        let name = try await model.sendCameraPhoto(Data([0xFF, 0xD8, 0xFF]), to: target)
        let entry = try XCTUnwrap(model.timeline.entries.first { $0.title == name })
        XCTAssertEqual(entry.pcId, pc.id)
        let kept = try XCTUnwrap(copy(model, entry))
        XCTAssertEqual(try Data(contentsOf: kept), Data([0xFF, 0xD8, 0xFF]))
        await model.waitForSends()
        let after = try XCTUnwrap(model.timeline.get(entry.id))
        XCTAssertEqual(after.state, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(copy(model, after)).path))
    }

    func testAFailedTextCanBeSentAgainWithTheSameId() async throws {
        let (model, pc) = try pairedModel()
        try model.sendNote("see you at five", to: pc)
        await model.waitForSends()
        let first = try XCTUnwrap(model.timeline.entries.first)
        XCTAssertEqual(first.state, .failed)
        XCTAssertEqual(first.pcId, pc.id)
        let sendId = try XCTUnwrap(first.sendId)

        model.resumeSend(first.id)

        XCTAssertEqual(model.timeline.get(first.id)?.state, .active)
        await model.waitForSends()
        let again = try XCTUnwrap(model.timeline.get(first.id))
        XCTAssertEqual(again.state, .failed)
        XCTAssertEqual(again.sendId, sendId)
        XCTAssertEqual(again.title, "see you at five")
    }

    func testStopActsOnItsOwnRowAndTheOthersGoOn() async throws {
        let (model, _) = try pairedModel()
        var firstStopped = false
        var secondRan = false
        model.enqueue("one") {
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { firstStopped = true }
        }
        model.enqueue("two") { secondRan = true }
        try await Task.sleep(nanoseconds: 50_000_000)

        model.stopSending("one")
        await model.waitForSends()

        XCTAssertTrue(firstStopped)
        XCTAssertTrue(secondRan)
    }

    func testStoppingAJobThatIsStillWaitingLeavesTheRunningOneAlone() async throws {
        let (model, _) = try pairedModel()
        var release: CheckedContinuation<Void, Never>?
        var finishedFirst = false
        var secondRan = false
        model.enqueue("one") {
            await withCheckedContinuation { release = $0 }
            finishedFirst = true
        }
        model.enqueue("two") { secondRan = true }
        try await Task.sleep(nanoseconds: 50_000_000)

        model.stopSending("two")
        release?.resume()
        await model.waitForSends()

        XCTAssertTrue(finishedFirst)
        XCTAssertFalse(secondRan)
    }

    func testResumeSendsTheKeptCopyAgain() async throws {
        let (model, pc) = try pairedModel()
        model.sendFiles([try pickedFile(model)], to: pc)
        await model.waitForSends()
        let id = try XCTUnwrap(model.timeline.entries.first).id
        model.resumeSend(id)
        XCTAssertEqual(model.timeline.get(id)?.state, .active)
        await model.waitForSends()
        let entry = try XCTUnwrap(model.timeline.get(id))
        XCTAssertEqual(entry.state, .failed)
        XCTAssertNotNil(copy(model, entry))
    }

    func testResumeWithoutTheCopyFailsTheEntry() throws {
        let (model, pc) = try pairedModel()
        model.timeline.add(TimelineEntry(id: "out-gone", direction: .sent, kind: .file, pcName: pc.name, title: "a.txt", state: .paused,
                                         pcId: pc.id, itemId: "item1", localFile: "out-gone/a.txt"))
        model.resumeSend("out-gone")
        let entry = try XCTUnwrap(model.timeline.get("out-gone"))
        XCTAssertEqual(entry.state, .failed)
        XCTAssertNil(entry.localFile)
        XCTAssertNil(entry.itemId)
    }

    func testCopiesWithoutAnEntryAreRemovedOnLaunch() throws {
        let env = AppEnvironment.temporary()
        let stray = env.support.appendingPathComponent("Outgoing/out-orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: stray.appendingPathComponent("a.txt"))
        _ = AppModel(env: env)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path))
    }

    func testAStoppedShareIsQueuedAgainByTheNextDrain() async throws {
        let (model, pc) = try pairedModel()
        try model.queue.add(QueuedItem(id: "share-0003", pcId: pc.id, kind: "text", text: "later"))
        model.drainShareQueue()
        model.stopSending()
        await model.waitForSends()
        XCTAssertEqual(model.timeline.get("share-share-0003")?.state, .paused)
        model.drainShareQueue()
        XCTAssertEqual(model.timeline.get("share-share-0003")?.state, .active)
        await model.waitForSends()
        XCTAssertEqual(model.queue.items().map(\.id), ["share-0003"])
    }

    func testSharedItemForAnUnknownPcIsDropped() throws {
        let (model, _) = try pairedModel()
        try model.queue.add(QueuedItem(id: "share-0002", pcId: "nobody", kind: "text", text: "lost"))
        model.drainShareQueue()
        XCTAssertTrue(model.queue.items().isEmpty)
    }

    func testGallerySyncWithoutPhotoAccessAddsNothingAndAsksForSettings() async throws {
        let (model, pc) = try pairedModel()
        model.startGallerySync(for: pc)
        await model.waitForGallery()
        XCTAssertEqual(model.photoNotice, .denied)
        XCTAssertNil(model.timeline.get("gallery-" + pc.id))
        XCTAssertFalse(model.galleryRunning)
        XCTAssertFalse(model.env.defaults.bool(forKey: Keys.galleryPending))
    }

    func testGallerySyncWithLimitedAccessStartsAndWaitsForTheUnreachablePc() async throws {
        var env = AppEnvironment.temporary()
        env.photos = PhotoSource(access: { .limited }, items: { _ in [] })
        let model = AppModel(env: env)
        let pc = PairedPc(id: "office-pc-1", name: "Office PC", fingerprint: Base64Url.encode(Data(repeating: 3, count: 32)),
                          addresses: [], port: 52734)
        try model.store.put(pc, secret: "secret")
        model.refreshPcs()
        model.startGallerySync(for: pc)
        await Task.yield()
        XCTAssertTrue(model.galleryRunning)
        model.stopGallery()
        await model.waitForGallery()
        XCTAssertEqual(model.photoNotice, .limited)
        XCTAssertEqual(model.timeline.get("gallery-" + pc.id)?.state, .paused)
        XCTAssertFalse(model.env.defaults.bool(forKey: Keys.galleryPending))
    }
}
#endif
