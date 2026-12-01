#if os(iOS)
@testable import LazySendKit
import Security
import XCTest
@testable import LazySendIOS
@testable import LazySendServer

/// The phone as a host, with guests that talk to it over loopback through the LazySendKit client. Its certificate is
/// the test-only PKCS#12 in Fixtures (password "test").
@MainActor
final class HostFixture {
    let env: AppEnvironment
    let model: AppModel
    var host: HostModel { model.host }

    init(photos: PhotoSource = .none, savedAssets: [String] = []) throws {
        var env = AppEnvironment.temporary()
        env.photos = photos
        let saved = SavedAssets(file: env.support.appendingPathComponent("saved-assets.json"))
        for id in savedAssets { saved.insert(id) }
        let identity = try HostFixture.identity()
        env.identity = { identity }
        env.addresses = { ["127.0.0.1"] }
        self.env = env
        model = AppModel(env: env)
    }

    static func identity() throws -> SecIdentity {
        guard let url = Bundle.module.url(forResource: "test-server", withExtension: "p12", subdirectory: "Fixtures") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let options: [String: Any] = [kSecImportExportPassphrase as String: "test", kSecImportToMemoryOnly as String: true]
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: url) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let identity = first[kSecImportItemIdentity as String] else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return identity as! SecIdentity
    }

    func startReceiving() async {
        host.sceneChanged(active: true)
        host.beginReceiving()
        await host.settle()
    }

    /// Pairs a guest phone through the open pairing code and the approval prompt.
    func pair(_ name: String = "Pixel", id: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
              allow: Bool = true) async throws -> Guest {
        let link = try XCTUnwrap(host.pairing).link
        let answer = Task { try await Guest.pair(link: link, id: id, name: name) }
        let asked = await until { self.host.approval != nil }
        XCTAssertTrue(asked)
        host.answerApproval(allow)
        return try await answer.value
    }

    /// What waits for the guest on this phone, as the guest would be told.
    func pending(_ guest: Guest) -> [Pending] {
        (host.service?.outbox.pending(guest.id) ?? []).map {
            Pending(kind: $0.kind, text: $0.text, url: $0.url, name: $0.name, size: $0.size, clip: $0.clip, sourceId: $0.sourceId,
                    taken: $0.taken.map { ISO8601DateFormatter().string(from: $0) })
        }
    }

    var guestFolder: URL {
        env.support.appendingPathComponent("guest-side", isDirectory: true)
    }

    func until(timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    var outgoing: URL {
        env.folder.appendingPathComponent("Host/Outgoing", isDirectory: true)
    }

    func staged() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: outgoing.path)) ?? []
    }

    func tearDown() async {
        host.sceneChanged(active: false)
        host.endReceiving()
        await host.settle()
    }
}

struct Pending {
    var kind: String
    var text: String?
    var url: String?
    var name: String?
    var size: Int64?
    var clip: Bool?
    var sourceId: String?
    var taken: String?
}

@MainActor
final class HostModelTests: XCTestCase {
    private var fixture: HostFixture!
    private var model: AppModel { fixture.model }
    private var host: HostModel { fixture.host }

    override func setUp() async throws {
        fixture = try HostFixture()
    }

    override func tearDown() async throws {
        await fixture.tearDown()
    }

    func testListensOnlyWhileTheAppIsInFrontAndTheScreenIsOpen() async throws {
        host.sceneChanged(active: true)
        await host.settle()
        XCTAssertFalse(host.listening)
        host.beginReceiving()
        await host.settle()
        XCTAssertTrue(host.listening)
        XCTAssertNotNil(host.pairing)
        host.sceneChanged(active: false)
        await host.settle()
        XCTAssertFalse(host.listening)
        XCTAssertNil(host.pairing)
        host.sceneChanged(active: true)
        await host.settle()
        XCTAssertTrue(host.listening)
        XCTAssertNotNil(host.pairing)
        host.endReceiving()
        await host.settle()
        XCTAssertFalse(host.listening)
    }

    func testTheCodeShowsTheShortCodeAndItsMatchDigits() async throws {
        await fixture.startReceiving()
        let pairing = try XCTUnwrap(host.pairing)
        XCTAssertTrue(pairing.link.hasPrefix("lazysend://pair?"))
        XCTAssertNotNil(ShortCode.normalize(pairing.shortCode))
        XCTAssertEqual(pairing.match, SpkiFingerprint.matchCode(host.fingerprint, shortCode: try XCTUnwrap(ShortCode.normalize(pairing.shortCode))))
        XCTAssertEqual(pairing.check, SpkiFingerprint.checkCode(host.fingerprint))
        let code = try PairingCode.parse(pairing.link)
        XCTAssertEqual(code.port, host.port)
        XCTAssertEqual(code.desktopId, model.store.phoneId)
    }

    func testAnApprovedPhoneIsPairedAndListed() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        XCTAssertEqual(guest.hostId, model.store.phoneId)
        XCTAssertEqual(host.devices.map(\.name), ["Pixel"])
        XCTAssertEqual(model.phones.map(\.id), [guest.id])
        XCTAssertEqual(host.pairing?.pairedName, "Pixel")
        XCTAssertNil(host.approval)
        XCTAssertTrue(model.targets.contains { $0.id == HostedPhones.target(guest.id) && $0.phone })
    }

    func testTheApprovalShowsTheMatchDigitsOfTheWayItCameIn() async throws {
        await fixture.startReceiving()
        let code = try PairingCode.parse(try XCTUnwrap(host.pairing).link)
        let answer = Task { try await Guest.pair(link: code.uri, id: "phone-0001", name: "Pixel") }
        let asked = await fixture.until { host.approval != nil }
        XCTAssertTrue(asked)
        XCTAssertEqual(host.approval?.name, "Pixel")
        XCTAssertEqual(host.approval?.match, code.checkCode)
        host.answerApproval(false)
        _ = try? await answer.value
    }

    func testAMadeUpPlatformIsNotShownInTheApproval() async throws {
        await fixture.startReceiving()
        let code = try PairingCode.parse(try XCTUnwrap(host.pairing).link)
        let long = String(repeating: "x", count: 8000)
        let answer = Task { try await Guest.pair(link: code.uri, id: "phone-0002", name: "Pixel", platform: long) }
        let asked = await fixture.until { host.approval != nil }
        XCTAssertTrue(asked)
        XCTAssertEqual(host.approval?.platform, "")
        host.answerApproval(false)
        _ = try? await answer.value
    }

    func testADeclinedPhoneIsNotPaired() async throws {
        await fixture.startReceiving()
        do {
            _ = try await fixture.pair("Pixel", allow: false)
            XCTFail("The pairing should have been declined")
        } catch let error as LinkError {
            XCTAssertEqual(error.code, "declined")
        }
        XCTAssertTrue(host.devices.isEmpty)
        XCTAssertTrue(model.phones.isEmpty)
    }

    func testAPairingWithoutAnAnswerIsDeclined() async throws {
        await fixture.startReceiving()
        let code = try PairingCode.parse(try XCTUnwrap(host.pairing).link)
        let answer = Task { try await Guest.pair(link: code.uri, id: "phone-0002", name: "Pixel") }
        let asked = await fixture.until { host.approval != nil }
        XCTAssertTrue(asked)
        // Leaving the screen is the same as not answering.
        host.endReceiving()
        do {
            _ = try await answer.value
            XCTFail("The pairing should have been declined")
        } catch let error as LinkError {
            XCTAssertEqual(error.code, "declined")
        }
        XCTAssertNil(host.approval)
        XCTAssertTrue(host.devices.isEmpty)
    }

    func testTextAndLinksGoIntoTheTimeline() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        try await guest.postNote(try ItemRequest.note("see you at five"))
        try await guest.postNote(try ItemRequest.note("https://alazy.app/send/"))
        let arrived = await fixture.until { model.timeline.entries.filter { $0.direction == .received }.count == 2 }
        XCTAssertTrue(arrived)
        let text = try XCTUnwrap(model.timeline.entries.first { $0.kind == .text })
        let link = try XCTUnwrap(model.timeline.entries.first { $0.kind == .link })
        XCTAssertEqual(text.title, "see you at five")
        XCTAssertEqual(text.pcName, "Pixel")
        XCTAssertEqual(link.title, "https://alazy.app/send/")
        XCTAssertEqual(text.state, .done)
    }

    func testAClipNoteFromAGuestIsMarkedAndShowsTheBanner() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        try await guest.postNote(try ItemRequest.note("see you at five"))
        try await guest.postNote(try ItemRequest.note("the door code is 4821", clip: true))
        let arrived = await fixture.until { model.timeline.entries.filter { $0.direction == .received }.count == 2 }
        XCTAssertTrue(arrived)
        XCTAssertEqual(model.timeline.entries.first { $0.title == "see you at five" }?.clip, nil)
        XCTAssertEqual(model.timeline.entries.first { $0.title == "the door code is 4821" }?.clip, true)
        let shown = await fixture.until { model.copied == "Copied from Pixel" }
        XCTAssertTrue(shown)
    }

    func testAClipNoteAndAPhotoForAGuestPhoneCarryTheFlag() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let target = try XCTUnwrap(model.targets.first { $0.phone })
        try model.sendNote("the door code is 4821", to: target, clip: true)
        try model.sendNote("not for the clipboard", to: target)
        _ = try await model.sendCameraPhoto(Data([0xFF, 0xD8, 0xFF, 0xD9]), to: target)
        let queued = await fixture.until { model.timeline.entries.filter { $0.direction == .sent }.count == 3 }
        XCTAssertTrue(queued)
        let items = fixture.pending(guest)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items.first { $0.text == "the door code is 4821" }?.clip, true)
        XCTAssertNil(items.first { $0.text == "not for the clipboard" }?.clip)
        let photo = try XCTUnwrap(items.first { $0.kind == "file" })
        XCTAssertEqual(photo.clip, true)
        XCTAssertTrue(try XCTUnwrap(photo.name).hasPrefix("Photo "))
        XCTAssertTrue(try XCTUnwrap(photo.name).hasSuffix(".jpg"))
        XCTAssertEqual(model.timeline.entries.filter { $0.clip == true }.count, 2)
    }

    func testAResumedSendDoesNotAskForTheClipboardButAFreshOneDoes() async throws {
        await fixture.startReceiving()
        let code = try PairingCode.parse(try XCTUnwrap(host.pairing).link)
        let guest = AppModel(env: .temporary())
        let pairing = Task { try await guest.pair(code) }
        let asked = await fixture.until { self.host.approval != nil }
        XCTAssertTrue(asked)
        host.answerApproval(true)
        let pc = try await pairing.value

        let folder = guest.env.support.appendingPathComponent("picked-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fresh = folder.appendingPathComponent("fresh.txt")
        try Data("fresh".utf8).write(to: fresh)
        guest.sendFiles([fresh], to: pc, clip: true)
        await guest.waitForSends()

        let kept = guest.env.support.appendingPathComponent("Outgoing/out-kept", isDirectory: true)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: kept.appendingPathComponent("kept.txt"))
        guest.timeline.add(TimelineEntry(id: "out-kept", direction: .sent, kind: .file, pcName: pc.name, title: "kept.txt", state: .paused,
                                         pcId: pc.id, localFile: "out-kept/kept.txt", sendId: newSendId(), clip: true))
        guest.resumeSend("out-kept")
        await guest.waitForSends()

        let arrived = await fixture.until { model.timeline.entries.filter { $0.kind == .file && $0.direction == .received }.count == 2 }
        XCTAssertTrue(arrived)
        XCTAssertEqual(model.timeline.entries.first { $0.title == "fresh.txt" }?.clip, true)
        XCTAssertNil(model.timeline.entries.first { $0.title == "kept.txt" }?.clip)
    }

    func testAClipSentMoreThanFiveMinutesAfterTheShotGoesWithoutClip() async throws {
        await fixture.startReceiving()
        let code = try PairingCode.parse(try XCTUnwrap(host.pairing).link)
        let guest = AppModel(env: .temporary())
        let pairing = Task { try await guest.pair(code) }
        let asked = await fixture.until { self.host.approval != nil }
        XCTAssertTrue(asked)
        host.answerApproval(true)
        let pc = try await pairing.value

        let late = Date().addingTimeInterval(-LinkProtocol.clipMaxAge - 1)
        try guest.sendNote("late paste", to: pc, clip: true, at: late)
        try guest.sendNote("quick paste", to: pc, clip: true)
        await guest.waitForSends()

        let arrived = await fixture.until { model.timeline.entries.filter { $0.direction == .received }.count == 2 }
        XCTAssertTrue(arrived)
        XCTAssertNil(model.timeline.entries.first { $0.title == "late paste" }?.clip)
        XCTAssertEqual(model.timeline.entries.first { $0.title == "quick paste" }?.clip, true)
        XCTAssertNil(guest.timeline.entries.first { $0.title == "late paste" }?.clip)
    }

    func testAFileLandsInTheDocumentsFolderOfThePhoneThatSentIt() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let content = Data((0..<5000).map { UInt8(truncatingIfNeeded: $0) })
        try await guest.postFile(name: "report.pdf", content: content)
        let arrived = await fixture.until { model.timeline.entries.contains { $0.kind == .file && $0.direction == .received } }
        XCTAssertTrue(arrived)
        let url = fixture.env.documents.appendingPathComponent("Pixel/report.pdf")
        XCTAssertEqual(try Data(contentsOf: url), content)
        let entry = try XCTUnwrap(model.timeline.entries.first { $0.kind == .file })
        XCTAssertEqual(entry.fileName, "Pixel/report.pdf")
        XCTAssertEqual(model.documentURL(try XCTUnwrap(entry.fileName)).resolvingSymlinksInPath(), url.resolvingSymlinksInPath())
    }

    func testGalleryFilesGoUnderTheGalleryFolderAndAreIndexedPerPhone() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let content = Data(repeating: 9, count: 2000)
        for index in 1...2 {
            try await guest.postFile(name: "IMG_\(index).jpg", content: content, sourceId: "asset-\(index)", modified: Date(timeIntervalSince1970: 1_741_953_600))
        }
        let arrived = await fixture.until { model.timeline.get("in-gallery-" + guest.id)?.count == 2 }
        XCTAssertTrue(arrived)
        let entry = try XCTUnwrap(model.timeline.get("in-gallery-" + guest.id))
        XCTAssertEqual(entry.kind, .gallery)
        XCTAssertEqual(entry.pcName, "Pixel")
        let folder = fixture.env.documents.appendingPathComponent("Pixel/Gallery", isDirectory: true)
        let months = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(months.count, 1)
        let missing = try await guest.galleryMissing(["asset-1", "asset-2", "asset-3"])
        XCTAssertEqual(missing, ["asset-3"])
    }

    func testANoteForAGuestPhoneWaitsInTheOutboxUntilItIsAcknowledged() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let target = try XCTUnwrap(model.targets.first { $0.phone })
        try model.sendNote("https://alazy.app/send/", to: target)
        try model.sendNote("the door code is 4821", to: target)
        let waiting = model.timeline.entries.filter { $0.direction == .sent }
        XCTAssertEqual(waiting.count, 2)
        XCTAssertTrue(waiting.allSatisfy { $0.state == .active && $0.pcName == "Pixel" })
        let reply = fixture.pending(guest)
        XCTAssertEqual(reply.map(\.kind), ["link", "text"])
        XCTAssertEqual(reply.map { $0.url ?? $0.text }, ["https://alazy.app/send/", "the door code is 4821"])
        _ = try await guest.collect(into: fixture.guestFolder)
        let delivered = await fixture.until { model.timeline.entries.filter { $0.direction == .sent }.allSatisfy { $0.state == .done } }
        XCTAssertTrue(delivered)
    }

    func testAnEmptyNoteIsRefused() async throws {
        await fixture.startReceiving()
        _ = try await fixture.pair("Pixel")
        let target = try XCTUnwrap(model.targets.first { $0.phone })
        XCTAssertThrowsError(try model.sendNote("  \n", to: target)) { XCTAssertEqual($0 as? NoteError, .empty) }
    }

    func testAFileForAGuestPhoneIsCopiedAndTheCopyGoesWhenItIsAcknowledged() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let source = fixture.env.documents.appendingPathComponent("holiday.mp4")
        let content = Data((0..<8000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try content.write(to: source)
        let queued = try await host.sendFiles([source], to: guest.id, scoped: true)
        XCTAssertEqual(queued, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(fixture.staged().count, 1)
        let pending = fixture.pending(guest)
        let item = try XCTUnwrap(pending.first)
        XCTAssertEqual(item.name, "holiday.mp4")
        XCTAssertEqual(item.size, Int64(content.count))
        let taken = try await guest.collect(into: fixture.guestFolder)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(taken.first?.path))), content)
        let cleaned = await fixture.until { fixture.staged().isEmpty }
        XCTAssertTrue(cleaned)
        let done = await fixture.until { model.timeline.entries.first { $0.kind == .file }?.state == .done }
        XCTAssertTrue(done)
    }

    func testAPickedFileIsMovedNotCopied() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let folder = fixture.env.documents.appendingPathComponent("picked-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("picked.jpg")
        try Data(repeating: 1, count: 100).write(to: source)
        try await host.sendFiles([source], to: guest.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(fixture.staged().count, 1)
    }

    func testRemovingAGuestDropsWhatWaitsForItAndTheCopies() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let source = fixture.env.documents.appendingPathComponent("big.bin")
        try Data(repeating: 3, count: 100).write(to: source)
        try await host.sendFiles([source], to: guest.id, scoped: true)
        try model.sendNote("hello", to: try XCTUnwrap(model.targets.first { $0.phone }))
        XCTAssertEqual(fixture.staged().count, 1)
        model.remove(phone: try XCTUnwrap(model.phones.first))
        let gone = await fixture.until { model.phones.isEmpty && fixture.staged().isEmpty }
        XCTAssertTrue(gone)
        XCTAssertTrue(host.devices.isEmpty)
        XCTAssertTrue(model.timeline.entries.filter { $0.direction == .sent }.allSatisfy { $0.state == .failed })
    }

    /// The Receive screen opens and closes many times (the core opens on the main actor's awaits) while a computer pushes a gallery that the
    /// sink places from the core's threads: neither may wait for the other.
    func testTheReceiveScreenOpenedFiftyTimesWhileAGalleryArrivesDoesNotStall() async throws {
        let pcRoot = fixture.env.support.appendingPathComponent("pc", isDirectory: true)
        let pc = try LinkService(paths: SendPaths(root: pcRoot.appendingPathComponent("state"), defaultReceiveRoot: pcRoot.appendingPathComponent("received")),
                                 identity: try HostFixture.identity(), name: "Studio PC", platform: LinkPlatform(addresses: { ["127.0.0.1"] }))
        pc.router.approvePairingMatching = { _, _ in true }
        _ = try await pc.start(port: 0)
        let paired = try await model.pair(try PairingCode.parse(try pc.openPairing(addresses: ["127.0.0.1"]).uri))
        model.start()
        let files = pcRoot.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        for number in 1...40 {
            let url = files.appendingPathComponent("IMG_\(number).jpg")
            try Data(repeating: UInt8(number), count: 4000).write(to: url)
            _ = try pc.outbox.queueGalleryFile(model.store.phoneId, url: url, mime: "image/jpeg", sourceId: "asset-\(number)", taken: Date(timeIntervalSince1970: 1_615_809_600))
        }
        for _ in 1...50 {
            host.sceneChanged(active: true)
            host.beginReceiving()
            await host.settle()
            host.endReceiving()
            await host.settle()
        }
        let arrived = await fixture.until(timeout: 60) { model.timeline.get("in-gallery-" + paired.id)?.count == 40 }
        XCTAssertTrue(arrived)
        model.stopWatching()
        await pc.stop()
    }

    private func library(count: Int, access: @escaping @Sendable () -> PhotoAccess = { .allowed }) -> PhotoSource {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lazysend-library-" + UUID().uuidString, isDirectory: true)
        return PhotoSource(access: { access() }, items: { skipping in
            (1...count).map { "asset-\($0)#photo" }.filter { !skipping.contains(String($0.split(separator: "#")[0])) }.map { id in
                GalleryItem(sourceId: id, name: "IMG.jpg", mime: "image/jpeg", modified: Date(timeIntervalSince1970: 1_615_809_600), sizeHint: 3) {
                    let temp = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                    try Data([1, 2, 3]).write(to: temp.appendingPathComponent("original"))
                    return ExportedFile(url: temp.appendingPathComponent("original"), size: 3, cleanup: { try? FileManager.default.removeItem(at: temp) })
                }
            }
        })
    }

    func testTheLibraryIsFedToAGuestPhoneTwentyFilesAtATime() async throws {
        fixture = try HostFixture(photos: library(count: 30))
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let target = try XCTUnwrap(model.targets.first { $0.phone })
        model.startGalleryFeed(for: target)
        let queued = await fixture.until { self.host.feeds[guest.id]?.total == 30 && self.fixture.staged().count == 20 && self.fixture.pending(guest).count == 20 }
        XCTAssertTrue(queued)
        let items = fixture.pending(guest)
        XCTAssertEqual(items.count, 20)
        XCTAssertEqual(items[0].sourceId, "asset-1#photo")
        XCTAssertEqual(items[0].taken, "2021-03-15T12:00:00Z")
        _ = try await guest.collect(into: fixture.guestFolder)
        let finished = await fixture.until(timeout: 30) { self.host.feeds[guest.id]?.sent == 20 && self.fixture.staged().count == 10 }
        XCTAssertTrue(finished)
        _ = try await guest.collect(into: fixture.guestFolder)
        let done = await fixture.until(timeout: 30) { self.host.feeds[guest.id] == GalleryFeedProgress(sent: 30, total: 30, done: true) }
        XCTAssertTrue(done)
        XCTAssertTrue(fixture.staged().isEmpty)
    }

    func testThePhotosThisAppSavedAreNotFed() async throws {
        fixture = try HostFixture(photos: library(count: 5), savedAssets: ["asset-2", "asset-4"])
        await fixture.startReceiving()
        _ = try await fixture.pair("Pixel")
        model.startGalleryFeed(for: try XCTUnwrap(model.targets.first { $0.phone }))
        let queued = await fixture.until { self.fixture.staged().count == 3 }
        XCTAssertTrue(queued)
        let ids = host.feeds.values.first
        XCTAssertEqual(ids?.total, 3)
    }

    func testAFeedIsNotStartedWithoutPhotoAccess() async throws {
        fixture = try HostFixture(photos: library(count: 5, access: { .denied }))
        await fixture.startReceiving()
        _ = try await fixture.pair("Pixel")
        model.startGalleryFeed(for: try XCTUnwrap(model.targets.first { $0.phone }))
        let noticed = await fixture.until { self.model.photoNotice == .denied }
        XCTAssertTrue(noticed)
        XCTAssertTrue(host.feeds.isEmpty)
        XCTAssertTrue(fixture.staged().isEmpty)
    }

    func testARunningFeedShowsAsPausedWhenPhotoAccessIsTakenAway() async throws {
        final class Access: @unchecked Sendable {
            var value = PhotoAccess.allowed
        }
        let access = Access()
        fixture = try HostFixture(photos: library(count: 30, access: { access.value }))
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        model.startGalleryFeed(for: try XCTUnwrap(model.targets.first { $0.phone }))
        let queued = await fixture.until { self.fixture.staged().count == 20 }
        XCTAssertTrue(queued)
        access.value = .denied
        host.sceneChanged(active: false)
        host.sceneChanged(active: true)
        let paused = await fixture.until { self.host.feeds[guest.id]?.wait == .photos && self.model.photoNotice == .denied }
        XCTAssertTrue(paused)
    }

    func testStoppingTheFeedTakesBackWhatWasQueued() async throws {
        fixture = try HostFixture(photos: library(count: 30))
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let target = try XCTUnwrap(model.targets.first { $0.phone })
        model.startGalleryFeed(for: target)
        let queued = await fixture.until { self.fixture.staged().count == 20 }
        XCTAssertTrue(queued)
        model.stopGalleryFeed(for: target)
        let stopped = await fixture.until { self.fixture.staged().isEmpty && self.host.feeds.isEmpty }
        XCTAssertTrue(stopped)
        let left = fixture.pending(guest)
        XCTAssertTrue(left.isEmpty)
    }

    func testRemovingAGuestPhoneEndsItsFeed() async throws {
        fixture = try HostFixture(photos: library(count: 30))
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        model.startGalleryFeed(for: try XCTUnwrap(model.targets.first { $0.phone }))
        let queued = await fixture.until { self.fixture.staged().count == 20 }
        XCTAssertTrue(queued)
        model.remove(phone: try XCTUnwrap(model.phones.first))
        let gone = await fixture.until { self.fixture.staged().isEmpty && self.host.feeds[guest.id] == nil }
        XCTAssertTrue(gone)
    }

    func testAPeerThatIsHostAndGuestHasTwoRows() async throws {
        let peer = "peer00000000000000000000000000001"
        try model.store.put(PairedPc(id: peer, name: "Pixel", fingerprint: Base64Url.encode(Data(repeating: 3, count: 32)),
                                     addresses: [], port: 52734), secret: "secret")
        model.refreshPcs()
        await fixture.startReceiving()
        _ = try await fixture.pair("Pixel", id: peer)
        XCTAssertEqual(model.pcs.map(\.id), [peer])
        XCTAssertEqual(model.phones.map(\.id), [peer])
        XCTAssertEqual(model.targets.map(\.id), [peer, HostedPhones.target(peer)])
        XCTAssertEqual(model.targets.map(\.phone), [false, true])
        model.select(HostedPhones.target(peer))
        XCTAssertEqual(model.selectedTarget?.phone, true)
        XCTAssertNil(model.selected)
    }

    func testTheShareSheetQueueReachesAGuestPhoneAsTextAndAsAFile() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        let target = HostedPhones.target(guest.id)
        try model.queue.add(QueuedItem(id: "share-0001", pcId: target, kind: "text", text: "from the share sheet"))
        let file = fixture.env.documents.appendingPathComponent("data")
        try Data(repeating: 5, count: 300).write(to: file)
        try model.queue.add(QueuedItem(id: "share-0002", pcId: target, kind: "file", name: "photo.jpg", mime: "image/jpeg"), file: file, move: true)
        model.drainShareQueue()
        let queued = await fixture.until { model.queue.items().isEmpty }
        XCTAssertTrue(queued)
        let items = fixture.pending(guest)
        XCTAssertEqual(Set(items.map(\.kind)), ["text", "file"])
        XCTAssertEqual(items.first { $0.kind == "file" }?.name, "photo.jpg")
        XCTAssertEqual(items.first { $0.kind == "text" }?.text, "from the share sheet")
    }

    func testAShareForAPhoneThatWasRemovedIsDropped() async throws {
        try model.queue.add(QueuedItem(id: "share-0003", pcId: HostedPhones.target("gone00000000"), kind: "text", text: "late"))
        model.drainShareQueue()
        XCTAssertTrue(model.queue.items().isEmpty)
    }

    func testThePairingsOutliveARestart() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        await fixture.tearDown()
        let again = AppModel(env: fixture.env)
        await again.host.settle()
        XCTAssertEqual(again.phones.map(\.id), [guest.id])
        XCTAssertEqual(again.host.devices.map(\.name), ["Pixel"])
    }

    private func queuedShare(_ model: AppModel, target: String, name: String = "photo.jpg") throws {
        let file = fixture.env.documents.appendingPathComponent("data-" + UUID().uuidString)
        try Data(repeating: 5, count: 300).write(to: file)
        try model.queue.add(QueuedItem(id: "share-" + UUID().uuidString.prefix(8).lowercased(), pcId: target, kind: "file", name: name,
                                       mime: "image/jpeg"), file: file, move: true)
    }

    func testAShareStaysQueuedWhileTheHostIsNotReady() async throws {
        var env = AppEnvironment.temporary()
        env.identity = { throw SelfSignedCertificateError("No certificate here.") }
        let hostFolder = env.folder.appendingPathComponent("Host", isDirectory: true)
        try FileManager.default.createDirectory(at: hostFolder, withIntermediateDirectories: true)
        let saved = #"{"desktopId":"abc12345","devices":[{"id":"phone-0001","name":"Pixel"}]}"#
        try Data(saved.utf8).write(to: hostFolder.appendingPathComponent("devices.json"))
        let model = AppModel(env: env)
        await model.host.settle()
        XCTAssertNotNil(model.host.problem)
        try model.queue.add(QueuedItem(id: "share-0010", pcId: HostedPhones.target("phone-0001"), kind: "text", text: "wait for me"))
        model.drainShareQueue()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.queue.items().map(\.id), ["share-0010"])
    }

    func testAShareStaysQueuedWhenItsCopyFails() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        // A file where the folder for the copies should be makes every copy fail.
        try FileManager.default.createDirectory(at: fixture.outgoing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: fixture.outgoing)
        try queuedShare(model, target: HostedPhones.target(guest.id))
        model.drainShareQueue()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.queue.items().count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.queue.dataURL(try XCTUnwrap(model.queue.items().first).id).path))
        let pending = fixture.pending(guest)
        XCTAssertTrue(pending.isEmpty)
    }

    func testTheNameOfAFileFromTheShareSheetIsMadeSafe() async throws {
        await fixture.startReceiving()
        let guest = try await fixture.pair("Pixel")
        try queuedShare(model, target: HostedPhones.target(guest.id), name: "../evil:name.jpg")
        model.drainShareQueue()
        let queued = await fixture.until { model.queue.items().isEmpty }
        XCTAssertTrue(queued)
        let pending = fixture.pending(guest)
        XCTAssertEqual(pending.first?.name, "_evil_name.jpg")
        XCTAssertEqual(fixture.staged().count, 1)
    }

    func testAKeyThatChangedDropsTheHostedPairingsAndTheirQueue() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lazysend-host-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = root.appendingPathComponent("Outgoing/one", isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: copy.appendingPathComponent("a.bin"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("devices.json"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("outbox.json"))
        try Data("old".utf8).write(to: root.appendingPathComponent("fingerprint.txt"))
        XCTAssertFalse(HostModel.forgetPairingsIfKeyChanged(in: root, fingerprint: "old"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("devices.json").path))
        XCTAssertTrue(HostModel.forgetPairingsIfKeyChanged(in: root, fingerprint: "new"))
        for name in ["devices.json", "outbox.json", "Outgoing"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path), name)
        }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("fingerprint.txt"), encoding: .utf8), "new")
    }

    func testPairingsFromAnotherKeyAreNotKeptAtLaunch() async throws {
        await fixture.startReceiving()
        _ = try await fixture.pair("Pixel")
        await fixture.tearDown()
        try Data("another-key".utf8).write(to: fixture.env.folder.appendingPathComponent("Host/fingerprint.txt"))
        let again = AppModel(env: fixture.env)
        await again.host.settle()
        XCTAssertTrue(again.phones.isEmpty)
        XCTAssertTrue(again.host.devices.isEmpty)
    }
}
#endif
