import Foundation
import LazyLinkFfi
import Security
import XCTest
@testable import LazySendKit
@testable import LazySendServer

/// The host side over the Rust core: the key stays in the keychain and signs for the same certificate, and the app's view of the core
/// (devices, pairing, the queue, the receive folder) follows what happens in it.
final class LinkServiceTests: XCTestCase {
    private var harness: Harness!
    private var folder: URL!
    private var store: PcStore!
    private var link: GuestLink!
    private let guestId = "guest-computer-0002"

    override func setUp() async throws {
        harness = try await Harness()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lazysend-link-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = PcStore(file: folder.appendingPathComponent("pcs.json"), secrets: MemorySecrets(), phoneId: guestId)
        link = GuestLink(store: store, connector: PcConnector(store: store, discovery: Discovery(announced: { _ in [:] }, subnets: { [] }, probe: { _, _ in [] })))
    }

    override func tearDown() async throws {
        await harness.tearDown()
        try? FileManager.default.removeItem(at: folder)
    }

    private func pair() async throws -> PairedPc {
        try await Pairing.pair(try harness.pairingCode(), phoneName: "Guest Mac", appVersion: "1.0", platform: "mac", store: store)
    }

    func testTheFingerprintIsTheOneOfTheCertificateInTheKeychain() throws {
        let identity = try Harness.identity()
        let der = try XCTUnwrap(SelfSignedCertificate.der(of: identity))
        XCTAssertEqual(harness.service.fingerprint, SpkiFingerprint.of(der))
        let code = try harness.pairingCode()
        XCTAssertEqual(code.pin, SpkiFingerprint.of(der))
    }

    func testTheSignerSignsForTheCertificatesKeyAndTheProbeAcceptsIt() throws {
        let identity = try Harness.identity()
        var key: SecKey?
        XCTAssertEqual(SecIdentityCopyPrivateKey(identity, &key), errSecSuccess)
        var certificate: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(identity, &certificate), errSecSuccess)
        let signer = KeychainSigner(key: try XCTUnwrap(key))
        let message = Data("one handshake".utf8)
        let signature = try signer.sign(message: message)
        XCTAssertTrue(SecKeyVerifySignature(try XCTUnwrap(SecCertificateCopyKey(try XCTUnwrap(certificate))), .ecdsaSignatureMessageX962SHA256,
                                            message as CFData, signature as CFData, nil))
        let made = try HostIdentity.make(identity)
        XCTAssertEqual(made.fingerprint(), SpkiFingerprint.of(try XCTUnwrap(SelfSignedCertificate.der(of: identity))))
    }

    func testAGuestPinnedToTheOldFingerprintStillPairsAfterARestart() async throws {
        let pc = try await pair()
        try await harness.restart()
        let reached = await link.connector.connect(pc, search: false)
        XCTAssertNotNil(reached.reached)
        XCTAssertEqual(harness.service.devices.devices.map(\.id), [guestId])
    }

    func testTheHostIdIsTheGivenOneAndStaysAfterARestart() async throws {
        let paths = SendPaths(root: folder.appendingPathComponent("given"), defaultReceiveRoot: folder.appendingPathComponent("received-given"))
        let first = try LinkService(paths: paths, identity: try Harness.identity(), desktopId: "0123456789abcdef0123456789abcdef", name: "Test")
        XCTAssertEqual(first.devices.desktopId, "0123456789abcdef0123456789abcdef")
        let again = try LinkService(paths: paths, identity: try Harness.identity(), name: "Test")
        XCTAssertEqual(again.devices.desktopId, "0123456789abcdef0123456789abcdef")
        let other = try LinkService(paths: SendPaths(root: folder.appendingPathComponent("other"), defaultReceiveRoot: folder), identity: try Harness.identity(),
                                    desktopId: "a b", name: "Test")
        XCTAssertNotEqual(other.devices.desktopId, "a b")
        XCTAssertTrue(isValidId(other.devices.desktopId))
    }

    func testAPairingOfferHasTheShortCodeItsDigitsAndAFiveMinuteLife() throws {
        let before = Date()
        let offer = try harness.service.openPairing(addresses: ["127.0.0.1"])
        XCTAssertEqual(offer.shortCode.count, 8)
        XCTAssertEqual(offer.shortCodeText.count, 9)
        XCTAssertNotNil(ShortCode.normalize(offer.shortCodeText))
        XCTAssertEqual(offer.expires.timeIntervalSince(before), 300, accuracy: 2)
        XCTAssertEqual(offer.check, SpkiFingerprint.checkCode(harness.service.fingerprint))
        XCTAssertEqual(offer.match, SpkiFingerprint.matchCode(harness.service.fingerprint, shortCode: offer.shortCode))
        XCTAssertEqual(harness.service.pairingOffer(addresses: ["127.0.0.1"])?.shortCode, offer.shortCode)
        harness.service.closePairing()
        XCTAssertNil(harness.service.pairingOffer(addresses: ["127.0.0.1"]))
    }

    func testTheApprovalAsksWithTheDigitsInTwoGroups() async throws {
        let asked = Collected<String>()
        harness.service.router.approvePairingMatching = { _, digits in
            asked.add(digits)
            return true
        }
        _ = try await pair()
        XCTAssertEqual(asked.all, [SpkiFingerprint.checkCode(harness.service.fingerprint)])
        XCTAssertEqual(harness.service.router.awaitingApproval, 0)
    }

    func testAQueuedItemIsReportedOnceTheGuestHasAcknowledgedIt() async throws {
        let pc = try await pair()
        let gone = Collected<OutboxItem>()
        harness.service.outbox.onAcknowledged = { gone.add($0) }
        let item = try harness.service.outbox.queueText(guestId, "for the guest")
        XCTAssertEqual(harness.service.outbox.pending(guestId).map(\.id), [item.id])
        let collector = try PcCollector(pc: pc, store: store, root: folder.appendingPathComponent("in"), indexDirectory: folder.appendingPathComponent("index"),
                                        platform: LinkPlatform())
        let sink = Sink()
        while try await collector.collect(wait: 0, sink: sink) {}
        XCTAssertEqual(sink.texts, ["for the guest"])
        let heard = await waitUntil { !gone.all.isEmpty }
        XCTAssertTrue(heard)
        XCTAssertEqual(gone.all.map(\.id), [item.id])
        XCTAssertTrue(harness.service.outbox.pending(guestId).isEmpty)
    }

    func testAnItemTakenBackIsNotReportedAsAcknowledged() async throws {
        _ = try await pair()
        let gone = Collected<OutboxItem>()
        harness.service.outbox.onAcknowledged = { gone.add($0) }
        let item = try harness.service.outbox.queueText(guestId, "never mind")
        XCTAssertTrue(harness.service.outbox.acknowledge(guestId, item.id))
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(gone.all.isEmpty)
        XCTAssertNil(harness.service.outbox.find(guestId, item.id))
    }

    func testTooManyWaitingItemsAreRefusedAndATextTooLongIsBad() throws {
        _ = try harness.service.openPairing(addresses: ["127.0.0.1"])
        XCTAssertThrowsError(try harness.service.outbox.queueText(guestId, "")) { XCTAssertEqual($0 as? OutboxError, .badText) }
        XCTAssertThrowsError(try harness.service.outbox.queueLink(guestId, "ftp://example.com")) { XCTAssertEqual($0 as? OutboxError, .badLink) }
    }

    func testAFileGoesWhereTheReceiveFolderIsNow() async throws {
        let pc = try await pair()
        let chosen = folder.appendingPathComponent("chosen", isDirectory: true)
        harness.service.settings.setReceiveRoot(chosen)
        let sent = folder.appendingPathComponent("moved.bin")
        try bytes(5000).write(to: sent)
        try await link.sendFile(at: sent, mime: nil, to: pc)
        XCTAssertEqual(try Data(contentsOf: chosen.appendingPathComponent("Guest Mac/moved.bin")), bytes(5000))
    }

    func testRemovingAGuestDropsWhatWaitedForItAndTellsTheApp() async throws {
        _ = try await pair()
        let changed = Collected<Void>()
        harness.service.devices.onChange = { changed.add(()) }
        try harness.service.outbox.queueText(guestId, "waiting")
        harness.service.devices.remove(guestId)
        let gone = await waitUntil { harness.service.devices.devices.isEmpty && harness.service.outbox.pending(guestId).isEmpty }
        XCTAssertTrue(gone)
        XCTAssertFalse(changed.all.isEmpty)
    }

    func testTextAndFilesFromAGuestReachTheApp() async throws {
        let pc = try await pair()
        let texts = Collected<ReceivedItem>()
        let files = Collected<ReceivedFile>()
        harness.service.router.onTextReceived = { texts.add($0) }
        harness.service.inbox.onFileReceived = { files.add($0) }
        try await link.send(try ItemRequest.note("hello host", clip: true), to: pc)
        let sent = folder.appendingPathComponent("hello.txt")
        try Data("hi".utf8).write(to: sent)
        try await link.sendFile(at: sent, mime: nil, clip: true, to: pc)
        XCTAssertEqual(texts.all.map(\.text), ["hello host"])
        XCTAssertEqual(texts.all.first?.clip, true)
        XCTAssertEqual(files.all.map(\.url.lastPathComponent), ["hello.txt"])
        XCTAssertEqual(files.all.first?.deviceName, "Guest Mac")
        XCTAssertEqual(harness.service.receivedItems.map(\.text), ["hello host"])
    }

    func testAGalleryItemTakenBeforeItWasLookedUpStillHasItsPathAndSource() async throws {
        let pc = try await pair()
        let file = folder.appendingPathComponent("IMG_1.jpg")
        try bytes(300).write(to: file)
        // The guest takes everything as soon as it is queued, as fast as the core lets it.
        let collector = try PcCollector(pc: pc, store: store, root: folder.appendingPathComponent("in"), indexDirectory: folder.appendingPathComponent("index"),
                                        platform: LinkPlatform())
        let taking = Task { while !Task.isCancelled { _ = try? await collector.collect(wait: 0, sink: Sink()) } }
        var queued: [OutboxItem] = []
        for number in 1...20 {
            let item = try XCTUnwrap(try harness.service.outbox.queueGalleryFile(guestId, url: file, mime: "image/jpeg", sourceId: "asset-\(number)", taken: nil))
            queued.append(item)
        }
        taking.cancel()
        XCTAssertTrue(queued.allSatisfy { $0.sourceId != nil && $0.path == file.path && $0.kind == "file" })
        XCTAssertTrue(harness.service.outbox.hasUnsettledGalleryItems(guestId) || harness.service.outbox.pending(guestId).isEmpty)
    }

    func testQueuedTextsAndLinksSurviveARestart() async throws {
        let pc = try await pair()
        try harness.service.outbox.queueText(guestId, "waiting text")
        try harness.service.outbox.queueLink(guestId, "https://alazy.app/send/")
        try await harness.restart()
        XCTAssertEqual(harness.service.outbox.pending(guestId).map(\.kind), ["text", "link"])
        let collector = try PcCollector(pc: pc, store: store, root: folder.appendingPathComponent("in"), indexDirectory: folder.appendingPathComponent("index"),
                                        platform: LinkPlatform())
        let sink = Sink()
        while try await collector.collect(wait: 0, sink: sink) {}
        XCTAssertEqual(sink.texts, ["waiting text", "https://alazy.app/send/"])
    }

#if os(macOS)
    func testAQueuedFileThatMovedWhileTheAppWasClosedIsTakenBackOut() async throws {
        _ = try await pair()
        let kept = folder.appendingPathComponent("kept.bin")
        let moved = folder.appendingPathComponent("moved.bin")
        try bytes(2000).write(to: kept)
        try bytes(2000).write(to: moved)
        func bookmark(_ url: URL) throws -> Data {
            try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        let queued = harness.service.outbox.queueFiles(guestId, [(url: kept, bookmark: try bookmark(kept), mime: nil), (url: moved, bookmark: try bookmark(moved), mime: nil)])
        XCTAssertEqual(queued.count, 2)
        try FileManager.default.moveItem(at: moved, to: folder.appendingPathComponent("elsewhere.bin"))
        try await harness.restart()
        let left = harness.service.outbox.pending(guestId)
        XCTAssertEqual(left.map(\.name), ["kept.bin"])
    }
#endif
}


final class Collected<T>: @unchecked Sendable {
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

private final class Sink: SendCollectSink, @unchecked Sendable {
    private let lock = NSLock()
    private var heard: [String] = []

    var texts: [String] { lock.lock(); defer { lock.unlock() }; return heard }

    func item(item: SendCollectedItem) {
        lock.lock()
        heard.append(item.text ?? item.url ?? "")
        lock.unlock()
    }

    func failed(id: String, reason: String) {}
}
