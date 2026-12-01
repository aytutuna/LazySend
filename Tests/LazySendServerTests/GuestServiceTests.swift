import Foundation
import XCTest
@testable import LazySendKit
@testable import LazySendServer

private final class Events<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    func add(_ item: T) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    var all: [T] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

// The computer side of a guest on its own folders, as the Mac app builds it, talking to the real server.
private final class GuestFixture {
    let paths: SendPaths
    let secrets: MemorySecrets
    let hosts: PcStore
    let pending: PendingSends
    let settings: SendSettings
    let guest: GuestService
    let texts = Events<ReceivedItem>()
    let files = Events<ReceivedFile>()
    let failures = Events<String>()
    let forgotten = Events<String>()
    let changes = Events<Void>()
    let resumed = Events<ResumedSend>()

    var received: URL { paths.defaultReceiveRoot }

    init(root: URL, guestId: String, secrets: MemorySecrets = MemorySecrets()) {
        self.secrets = secrets
        paths = SendPaths(root: root.appendingPathComponent("guest-state"), defaultReceiveRoot: root.appendingPathComponent("guest-received"))
        hosts = PcStore(file: paths.root.appendingPathComponent("hosts.json"), secrets: secrets, phoneId: guestId)
        settings = SendSettings(paths: paths)
        pending = PendingSends(url: paths.root.appendingPathComponent("pending.json"))
        let quiet = Discovery(announced: { _ in [:] }, subnets: { [] }, probe: { _, _ in [] })
        guest = GuestService(hosts: hosts, connector: PcConnector(store: hosts, discovery: quiet), history: ReceivedHistory(url: paths.historyFile),
                             settings: settings, pending: pending, guestName: "Guest Mac", appVersion: "1.0", firstRetry: 0.2, lastRetry: 0.5)
        let texts = self.texts, files = self.files, failures = self.failures, forgotten = self.forgotten, changes = self.changes, resumed = self.resumed
        guest.onTextReceived = { texts.add($0) }
        guest.onFileReceived = { files.add($0) }
        guest.onFailed = { failures.add($0) }
        guest.onForgotten = { forgotten.add($0) }
        guest.onChange = { changes.add(()) }
        guest.onSendResumed = { resumed.add($0) }
    }
}

final class GuestServiceTests: XCTestCase {
    private var harness: Harness!
    private var fixture: GuestFixture!
    private let guestId = "guest-computer-0002"

    private var outbox: Outbox { harness.service.outbox }
    private var hostFolder: URL { fixture.received.appendingPathComponent("Test Mac", isDirectory: true) }

    override func setUp() async throws {
        harness = try await Harness()
        fixture = GuestFixture(root: harness.root, guestId: guestId)
    }

    override func tearDown() async throws {
        fixture.guest.stop()
        await harness.tearDown()
    }

    private func pairGuest() async throws -> PairedPc {
        let code = try harness.service.openPairing(addresses: ["127.0.0.1"])
        return try await fixture.guest.pair(try PairingCode.parse(code.uri))
    }

    private func queueFile(_ name: String, _ content: Data) throws -> OutboxItem {
        let folder = harness.root.appendingPathComponent("outgoing", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try content.write(to: url)
        return try XCTUnwrap(outbox.queueFiles(guestId, [(url: url, bookmark: nil, mime: nil)]).first)
    }

    private func quarantined(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0) > 0
    }

    func testPairingListsTheHostAndTellsTheApp() async throws {
        let pc = try await pairGuest()
        XCTAssertEqual(fixture.hosts.pcs, [pc])
        XCTAssertEqual(pc.name, "Test Mac")
        XCTAssertFalse(fixture.changes.all.isEmpty)
        XCTAssertEqual(harness.service.devices.devices.first?.id, guestId)
    }

    func testTextAndLinksGoToTheHostLikeThoseOfAPhone() async throws {
        let pc = try await pairGuest()
        try await fixture.guest.send(try ItemRequest.note("hello there"), to: pc.id)
        try await fixture.guest.send(try ItemRequest.note("https://example.com/page"), to: pc.id)
        let items = harness.service.receivedItems
        XCTAssertEqual(items.map(\.kind), ["link", "text"])
        XCTAssertEqual(items[0].url, "https://example.com/page")
        XCTAssertEqual(items[1].text, "hello there")
        XCTAssertEqual(items[1].deviceId, guestId)
        XCTAssertEqual(items[1].deviceName, "Guest Mac")
    }

    func testAFileGoesUpInChunksAndLandsInTheHostsFolderForThisComputer() async throws {
        let pc = try await pairGuest()
        let content = bytes(9_500_000)
        let url = harness.root.appendingPathComponent("payload.bin")
        try content.write(to: url)
        let progress = Events<Int64>()
        try await fixture.guest.sendFile(at: url, to: pc.id, onProgress: { progress.add($0) })
        let landed = harness.received.appendingPathComponent("Guest Mac/payload.bin")
        XCTAssertEqual(try Data(contentsOf: landed), content)
        XCTAssertEqual(progress.all.last, Int64(content.count))
        XCTAssertGreaterThanOrEqual(progress.all.count, 3)
    }

    func testAnEmptyFileIsSentToo() async throws {
        let pc = try await pairGuest()
        let url = harness.root.appendingPathComponent("empty.txt")
        try Data().write(to: url)
        try await fixture.guest.sendFile(at: url, to: pc.id)
        let landed = harness.received.appendingPathComponent("Guest Mac/empty.txt")
        XCTAssertEqual(try Data(contentsOf: landed).count, 0)
    }

    func testTextAndLinksFromTheHostGoIntoTheHistoryUnderTheirOwnIds() async throws {
        let pc = try await pairGuest()
        fixture.guest.start()
        let text = try outbox.queueText(guestId, "from the host")
        let link = try outbox.queueLink(guestId, "https://example.com/x")
        let arrived = await waitUntil { fixture.texts.all.count == 2 }
        XCTAssertTrue(arrived)
        let received = fixture.texts.all
        XCTAssertEqual(Set(received.map(\.id)), [text.id, link.id])
        XCTAssertEqual(received.first { $0.id == text.id }?.text, "from the host")
        XCTAssertEqual(received.first { $0.id == link.id }?.url, "https://example.com/x")
        XCTAssertEqual(received.first?.deviceName, "Test Mac")
        XCTAssertEqual(received.first?.deviceId, pc.id)
        let acknowledged = await waitUntil { outbox.pending(guestId).isEmpty }
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(Set(fixture.guestHistory.map(\.id)), [text.id, link.id])
        let reachable = await waitUntil { fixture.guest.isReachable(pc.id) }
        XCTAssertTrue(reachable)
    }

    func testClipOfWhatTheHostQueuesIsCarriedIntoTheGuestsEvents() async throws {
        _ = try await pairGuest()
        try outbox.queueText(guestId, "plain")
        try outbox.queueText(guestId, "copy me", clip: true)
        let url = harness.root.appendingPathComponent("clip.bin")
        try bytes(2000).write(to: url)
        outbox.queueFiles(guestId, [(url: url, bookmark: nil, mime: nil)], clip: true)
        fixture.guest.start()
        let arrived = await waitUntil { fixture.texts.all.count == 2 && fixture.files.all.count == 1 }
        XCTAssertTrue(arrived)
        XCTAssertEqual(fixture.texts.all.first { $0.text == "plain" }?.clip, nil)
        XCTAssertEqual(fixture.texts.all.first { $0.text == "copy me" }?.clip, true)
        XCTAssertEqual(fixture.files.all.first?.clip, true)
    }

    func testAFileFromTheHostIsMarkedAsDownloadedAndNamedAfterTheHost() async throws {
        _ = try await pairGuest()
        let content = bytes(700_000)
        _ = try queueFile("report.pdf", content)
        fixture.guest.start()
        let arrived = await waitUntil { !fixture.files.all.isEmpty }
        XCTAssertTrue(arrived)
        let file = try XCTUnwrap(fixture.files.all.first)
        XCTAssertEqual(file.url, hostFolder.appendingPathComponent("report.pdf"))
        XCTAssertEqual(file.deviceName, "Test Mac")
        XCTAssertEqual(file.size, Int64(content.count))
        XCTAssertEqual(try Data(contentsOf: file.url), content)
#if os(macOS)
        XCTAssertTrue(quarantined(file.url))
#endif
        let acknowledged = await waitUntil { outbox.pending(guestId).isEmpty }
        XCTAssertTrue(acknowledged)
        let names = try FileManager.default.contentsOfDirectory(atPath: hostFolder.path)
        XCTAssertEqual(names, ["report.pdf"])
    }

    func testAnEmptyFileFromTheHostArrives() async throws {
        _ = try await pairGuest()
        _ = try queueFile("nothing.txt", Data())
        fixture.guest.start()
        let arrived = await waitUntil { !fixture.files.all.isEmpty }
        XCTAssertTrue(arrived)
        let file = try XCTUnwrap(fixture.files.all.first)
        XCTAssertEqual(file.size, 0)
        XCTAssertEqual(try Data(contentsOf: file.url).count, 0)
    }

    func testAHostThatDroppedThisComputerIsForgottenHere() async throws {
        let pc = try await pairGuest()
        harness.service.devices.remove(guestId)
        fixture.guest.start()
        let dropped = await waitUntil { fixture.hosts.pcs.isEmpty }
        XCTAssertTrue(dropped)
        let told = await waitUntil { !fixture.forgotten.all.isEmpty }
        XCTAssertTrue(told)
        XCTAssertEqual(fixture.forgotten.all, [pc.name])
        XCTAssertNil(fixture.hosts.secret(for: pc.id))
    }

    func testSendingToAHostThatDroppedThisComputerForgetsItAndSaysSo() async throws {
        let pc = try await pairGuest()
        harness.service.devices.remove(guestId)
        do {
            try await fixture.guest.send(try ItemRequest.note("anyone there"), to: pc.id)
            XCTFail("Expected a refusal")
        } catch {
            XCTAssertEqual((error as? LinkError)?.status, 401)
        }
        XCTAssertTrue(fixture.hosts.pcs.isEmpty)
        XCTAssertEqual(fixture.forgotten.all, [pc.name])
    }

    func testASecretThatCannotBeReadDoesNotForgetTheHost() async throws {
        let pc = try await pairGuest()
        try fixture.secrets.delete(for: pc.id)
        fixture.guest.start()
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(fixture.hosts.pcs.count, 1)
        XCTAssertFalse(fixture.guest.isReachable(pc.id))
        XCTAssertTrue(fixture.forgotten.all.isEmpty)
        do {
            try await fixture.guest.send(try ItemRequest.note("hello"), to: pc.id)
            XCTFail("Expected the key to be unreadable")
        } catch {
            XCTAssertTrue(error is HostKeyUnreadable)
        }
        XCTAssertEqual(fixture.hosts.pcs.count, 1)
    }

    func testPairingAgainKeepsWatchingWithTheNewSecret() async throws {
        let first = try await pairGuest()
        fixture.guest.start()
        let reachable = await waitUntil { fixture.guest.isReachable(first.id) }
        XCTAssertTrue(reachable)
        let before = fixture.hosts.secret(for: first.id)
        let second = try await pairGuest()
        XCTAssertNotEqual(fixture.hosts.secret(for: second.id), before)
        _ = try outbox.queueText(guestId, "after the second pairing")
        let arrived = await waitUntil { !fixture.texts.all.isEmpty }
        XCTAssertTrue(arrived)
        // A watcher still polling with the old secret would be refused by now and would drop the new entry.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(fixture.hosts.pcs.count, 1)
        XCTAssertTrue(fixture.forgotten.all.isEmpty)
        XCTAssertNotNil(fixture.hosts.secret(for: second.id))
    }

    func testPairingAgainOneHundredTimesNeverDropsTheHost() async throws {
        let first = try await pairGuest()
        fixture.guest.start()
        let reachable = await waitUntil { fixture.guest.isReachable(first.id) }
        XCTAssertTrue(reachable)
        for round in 1...100 {
            let again = try await pairGuest()
            XCTAssertEqual(fixture.hosts.pcs.count, 1, "round \(round)")
            XCTAssertNotNil(fixture.hosts.secret(for: again.id), "round \(round)")
            XCTAssertTrue(fixture.forgotten.all.isEmpty, "round \(round)")
        }
        let watching = await waitUntil { fixture.guest.isReachable(first.id) }
        XCTAssertTrue(watching)
    }

    func testForgettingAHostTellsItAndDropsItHere() async throws {
        let pc = try await pairGuest()
        await fixture.guest.forget(pc.id)
        XCTAssertTrue(fixture.hosts.pcs.isEmpty)
        XCTAssertTrue(harness.service.devices.devices.isEmpty)
    }

    // What an earlier run of the app leaves: the host has the first `sent` bytes and the guest has the entry.
    private func leaveUnfinished(_ pc: PairedPc, _ name: String, _ content: Data, sent: Int) async throws -> PendingSend {
        let url = harness.root.appendingPathComponent(name)
        try content.write(to: url)
        let modified = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        let sendId = newSendId()
        let send = PendingSend(hostId: pc.id, sendId: sendId, path: url.path, size: Int64(content.count),
                               modified: PendingSend.seconds(modified), sha256: sha256(content))
        fixture.pending.add(send)
        return send
    }

    // The app closed and opened again on the same folders.
    private func restartGuest() {
        fixture.guest.stop()
        fixture = GuestFixture(root: harness.root, guestId: guestId, secrets: fixture.secrets)
    }

    func testAFinishedSendLeavesNoEntryAndAFailedOneNeither() async throws {
        let pc = try await pairGuest()
        let url = harness.root.appendingPathComponent("done.bin")
        try bytes(5000).write(to: url)
        try await fixture.guest.sendFile(at: url, to: pc.id)
        XCTAssertTrue(fixture.pending.sends.isEmpty)
        harness.service.devices.remove(guestId)
        do {
            try await fixture.guest.sendFile(at: url, to: pc.id)
            XCTFail("Expected a refusal")
        } catch {
            XCTAssertEqual((error as? LinkError)?.status, 401)
        }
        XCTAssertTrue(fixture.pending.sends.isEmpty)
    }

    func testAnUnfinishedFileCarriesOnFromTheHostsOffsetAfterARestart() async throws {
        let pc = try await pairGuest()
        let content = bytes(300_000)
        _ = try await leaveUnfinished(pc, "resume.bin", content, sent: 100_000)
        restartGuest()
        fixture.guest.start()
        let resumed = try XCTUnwrap(fixture.resumed.all.first)
        XCTAssertEqual(resumed.send.path, harness.root.appendingPathComponent("resume.bin").path)
        let progress = Events<Int64>()
        try await resumed.run { progress.add($0) }
        XCTAssertEqual(progress.all.last, 300_000)
        let folder = harness.received.appendingPathComponent("Guest Mac")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["resume.bin"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("resume.bin")), content)
        XCTAssertTrue(fixture.pending.sends.isEmpty)
    }

    func testAFileThatChangedOrWentIsDroppedAndFailsTheSend() async throws {
        let pc = try await pairGuest()
        let changed = try await leaveUnfinished(pc, "changed.bin", bytes(10_000), sent: 1000)
        try bytes(10_001).write(to: URL(fileURLWithPath: changed.path))
        restartGuest()
        fixture.guest.start()
        let resumed = try XCTUnwrap(fixture.resumed.all.first)
        do {
            try await resumed.run { _ in }
            XCTFail("Expected the send to fail")
        } catch {
            XCTAssertTrue(error is ResumeError)
        }
        XCTAssertTrue(fixture.pending.sends.isEmpty)

        let gone = try await leaveUnfinished(pc, "gone.bin", bytes(10_000), sent: 1000)
        try FileManager.default.removeItem(atPath: gone.path)
        restartGuest()
        fixture.guest.start()
        let again = try XCTUnwrap(fixture.resumed.all.first)
        do {
            try await again.run { _ in }
            XCTFail("Expected the send to fail")
        } catch {
            XCTAssertTrue(error is ResumeError)
        }
        XCTAssertTrue(fixture.pending.sends.isEmpty)
    }

    func testAResumedSendWaitsForTheHostAndDropForgetsItsEntry() async throws {
        let pc = try await pairGuest()
        _ = try await leaveUnfinished(pc, "waiting.bin", bytes(10_000), sent: 1000)
        restartGuest()
        fixture.guest.start()
        let resumed = try XCTUnwrap(fixture.resumed.all.first)
        try await resumed.wait()
        XCTAssertTrue(fixture.guest.isReachable(pc.id))
        XCTAssertEqual(fixture.pending.sends.count, 1)
        resumed.drop()
        XCTAssertTrue(fixture.pending.sends.isEmpty)
    }

    func testAnEntryWithoutABookmarkStillDecodes() throws {
        let old = #"{"hostId":"h","sendId":"s","path":"/tmp/a","size":5,"modified":7,"sha256":"x"}"#
        let send = try JSONDecoder().decode(PendingSend.self, from: Data(old.utf8))
        XCTAssertEqual(send.path, "/tmp/a")
        XCTAssertNil(send.bookmark)
    }

    #if os(macOS)
    func testAResumedSendOpensTheFileByItsBookmarkWhenThePathIsGone() async throws {
        let pc = try await pairGuest()
        let content = bytes(50_000)
        let left = try await leaveUnfinished(pc, "moved.bin", content, sent: 10_000)
        var send = left
        send.bookmark = try URL(fileURLWithPath: left.path).bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        send.path = "/nonexistent/moved.bin"
        fixture.pending.add(send)
        restartGuest()
        fixture.guest.start()
        let resumed = try XCTUnwrap(fixture.resumed.all.first)
        try await resumed.run { _ in }
        let landed = harness.received.appendingPathComponent("Guest Mac/moved.bin")
        XCTAssertEqual(try Data(contentsOf: landed), content)
        XCTAssertTrue(fixture.pending.sends.isEmpty)
    }
    #endif

    func testForgettingAHostDropsItsPendingSends() async throws {
        let pc = try await pairGuest()
        _ = try await leaveUnfinished(pc, "left.bin", bytes(10_000), sent: 1000)
        XCTAssertEqual(fixture.pending.sends.count, 1)
        await fixture.guest.forget(pc.id)
        XCTAssertTrue(fixture.pending.sends.isEmpty)
    }

    func testAPendingSendOfAnUnknownHostIsDroppedAtStart() async throws {
        fixture.pending.add(PendingSend(hostId: "nobody-0001", sendId: newSendId(), path: "/tmp/none", size: 1, modified: 0, sha256: sha256(Data([1]))))
        fixture.guest.start()
        XCTAssertTrue(fixture.resumed.all.isEmpty)
        XCTAssertTrue(fixture.pending.sends.isEmpty)
    }


    func testARepeatedTextFromTheGuestIsStoredOnce() async throws {
        let pc = try await pairGuest()
        var note = try ItemRequest.note("said once")
        note.sendId = newSendId()
        try await fixture.guest.send(note, to: pc.id)
        try await fixture.guest.send(note, to: pc.id)
        XCTAssertEqual(harness.service.receivedItems.map(\.text), ["said once"])
    }

    func testRemovingAHostDeletesWhatItHadBegunUnlessAnotherSharesItsName() async throws {
        func host(_ id: String) -> PairedPc {
            PairedPc(id: id, name: "Studio", fingerprint: Base64Url.encode(Data(repeating: 4, count: 32)), addresses: [], port: 1)
        }
        let folder = fixture.received.appendingPathComponent("Studio", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let part = folder.appendingPathComponent("0123456789abcdef0123456789abcdef.part")
        try Data("half".utf8).write(to: part)
        try fixture.hosts.put(host("studio-one-0001"), secret: "a")
        try fixture.hosts.put(host("studio-two-0002"), secret: "b")
        await fixture.guest.forget("studio-one-0001")
        XCTAssertTrue(FileManager.default.fileExists(atPath: part.path), "the other Studio may be the one that began it")
        await fixture.guest.forget("studio-two-0002")
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
    }

    func testHostsWhoseNamesDifferOnlyInCaseShareTheirParts() async throws {
        func host(_ id: String, _ name: String) -> PairedPc {
            PairedPc(id: id, name: name, fingerprint: Base64Url.encode(Data(repeating: 4, count: 32)), addresses: [], port: 1)
        }
        let folder = fixture.received.appendingPathComponent("Studio", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let part = folder.appendingPathComponent("0123456789abcdef0123456789abcdef.part")
        try Data("half".utf8).write(to: part)
        try fixture.hosts.put(host("studio-one-0001", "Studio"), secret: "a")
        try fixture.hosts.put(host("studio-two-0002", "STUDIO"), secret: "b")
        await fixture.guest.forget("studio-one-0001")
        XCTAssertTrue(FileManager.default.fileExists(atPath: part.path))
    }

    func testAPhoneThisComputerHostsForWithTheSameNameKeepsTheParts() async throws {
        let one = PairedPc(id: "studio-one-0001", name: "Pixel", fingerprint: Base64Url.encode(Data(repeating: 4, count: 32)), addresses: [], port: 1)
        let folder = fixture.received.appendingPathComponent("Pixel", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let part = folder.appendingPathComponent("0123456789abcdef0123456789abcdef.part")
        try Data("half".utf8).write(to: part)
        try fixture.hosts.put(one, secret: "a")
        fixture.guest.hostedDeviceNames = { ["pixel"] }
        await fixture.guest.forget("studio-one-0001")
        XCTAssertTrue(FileManager.default.fileExists(atPath: part.path))
    }

    func testAReceivedFileCalledPartSurvivesTheSweepsAndARealStalePartDoesNot() async throws {
        let pc = try await pairGuest()
        try FileManager.default.createDirectory(at: hostFolder, withIntermediateDirectories: true)
        let named = hostFolder.appendingPathComponent("archive01.part")
        let real = hostFolder.appendingPathComponent("0123456789abcdef0123456789abcdef.part")
        for url in [named, real] {
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 24 * 3600)], ofItemAtPath: url.path)
        }
        let receiver = GuestReceiver(hostId: pc.id, guest: fixture.guest)
        receiver.removeStaleParts()
        XCTAssertTrue(FileManager.default.fileExists(atPath: named.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: real.path))
        await fixture.guest.forget(pc.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: named.path))
    }

    func testNoMoreThanSixteenComputersAreKept() async throws {
        for index in 0..<GuestService.maxHosts {
            let pc = PairedPc(id: String(format: "other-host-%04d", index), name: "Host \(index)",
                              fingerprint: Base64Url.encode(Data(repeating: 4, count: 32)), addresses: [], port: 1)
            try fixture.hosts.put(pc, secret: "secret")
        }
        let code = try harness.service.openPairing(addresses: ["127.0.0.1"])
        do {
            _ = try await fixture.guest.pair(try PairingCode.parse(code.uri))
            XCTFail("Expected a refusal")
        } catch {
            guard case .refused? = error as? PairingError else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertTrue(harness.service.devices.devices.isEmpty)
    }

    func testForgettingAHostDropsItsReceivedAssets() async throws {
        let pc = try await pairGuest()
        fixture.guest.gallery.add(pc.id, "asset-8#photo")
        await fixture.guest.forget(pc.id)
        XCTAssertFalse(fixture.guest.gallery.contains(pc.id, "asset-8#photo"))
    }

    @MainActor
    func testAGalleryItemFromARealHostIsFiledByMonthAndAcknowledged() async throws {
        _ = try await pairGuest()
        fixture.guest.start()
        let library = FakeLibrary(folder: harness.root, count: 3)
        let feed = GalleryFeed(outbox: outbox, indexDirectory: harness.root.appendingPathComponent("feed-index"),
                               stateURL: harness.root.appendingPathComponent("feeds.json"),
                               outgoing: harness.root.appendingPathComponent("feed-out"), library: { library.items() })
        await feed.start(guestId)
        let month = month(Date(timeIntervalSince1970: 1_615_809_601))
        let landed = await waitUntil { feed.progress(self.guestId)?.done == true }
        XCTAssertTrue(landed)
        for number in 1...3 {
            let placed = hostFolder.appendingPathComponent("Gallery/\(month)/IMG_\(number).jpg")
            XCTAssertEqual(try Data(contentsOf: placed), Data(repeating: 1, count: 3))
        }
        XCTAssertEqual(fixture.files.all.compactMap(\.sourceId).sorted(), ["asset-1#photo", "asset-2#photo", "asset-3#photo"])
        XCTAssertTrue(outbox.pending(guestId).isEmpty)
        XCTAssertEqual(feed.progress(guestId), GalleryFeedProgress(sent: 3, total: 3, done: true))
    }
}

private extension GuestFixture {
    var guestHistory: [ReceivedItem] { guest.history.items }
}
