import Foundation
import LazyLinkFfi
import XCTest
@testable import LazySendKit

/// The guest side of the link over the Rust core, against a host of the core in this process.
final class GuestLinkTests: XCTestCase {
    private var host: RustHost!
    private var folder: URL!
    private var store: PcStore!

    override func setUp() async throws {
        host = try await RustHost()
        folder = try temporaryFolder()
        store = guestStore(folder)
    }

    override func tearDown() async throws {
        await host.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    private func pair() async throws -> PairedPc {
        let code = try LazySendKit.PairingCode.parse(try host.pairingLink())
        return try await Pairing.pair(code, phoneName: "Test phone", appVersion: "1.0", store: store)
    }

    func testPairingByLinkKeepsTheComputerAndItsSecret() async throws {
        let pc = try await pair()
        XCTAssertEqual(pc.name, "Studio Mac")
        XCTAssertEqual(pc.id, host.host.hostId())
        XCTAssertEqual(store.pcs, [pc])
        XCTAssertFalse(try XCTUnwrap(store.secret(for: pc.id)).isEmpty)
        XCTAssertEqual(host.host.devices().map(\.id), [store.phoneId])
        XCTAssertNotNil(store.hostRecord(pc.id))
    }

    func testPairingByCodeSendsTheCodeOnlyAfterTheDigitsAreConfirmed() async throws {
        let offer = try host.host.openPairing(addresses: ["127.0.0.1"])
        let nearby = NearbyHost(id: host.host.hostId(), name: "Studio Mac", addresses: ["127.0.0.1"], port: host.port)
        let shown = Recorded()
        do {
            _ = try await Pairing.pair(code: offer.shortCode, with: nearby, phoneName: "Test phone", appVersion: "1.0", platform: "mac",
                                       confirm: { digits in shown.add(digits); return false }, store: store)
            XCTFail("Expected the pairing to be cancelled")
        } catch {
            XCTAssertEqual(error as? PairingError, .notConfirmed)
        }
        XCTAssertEqual(shown.all, [offer.matchCode])
        XCTAssertTrue(host.events.digitsAsked.isEmpty)
        XCTAssertTrue(host.host.devices().isEmpty)
        XCTAssertTrue(store.pcs.isEmpty)
        let pc = try await Pairing.pair(code: offer.shortCode, with: nearby, phoneName: "Test phone", appVersion: "1.0", platform: "mac",
                                        confirm: { _ in true }, store: store)
        XCTAssertEqual(pc.name, "Studio Mac")
        XCTAssertEqual(host.events.digitsAsked, [offer.matchCode.replacingOccurrences(of: " ", with: "")])
    }

    func testADeclinedPairingIsRefusedWithTheHostsAnswer() async throws {
        host.events.approves = false
        do {
            _ = try await pair()
            XCTFail("Expected a refusal")
        } catch {
            guard case .refused? = error as? PairingError else { return XCTFail("Unexpected \(error)") }
        }
        XCTAssertTrue(store.pcs.isEmpty)
        XCTAssertTrue(host.host.devices().isEmpty)
    }

    func testAComputerThatIsNotThereIsUnreachable() async throws {
        let code = try LazySendKit.PairingCode.parse(try host.pairingLink().replacingOccurrences(of: "&p=\(host.port)&", with: "&p=9&"))
        do {
            _ = try await Pairing.pair(code, phoneName: "Test phone", appVersion: "1.0", store: store)
            XCTFail("Expected the computer to be out of reach")
        } catch {
            XCTAssertEqual(error as? PairingError, .unreachable)
        }
    }

    func testTextLinkAndFileGoToTheHost() async throws {
        let pc = try await pair()
        let link = GuestLink(store: store, connector: PcConnector(store: store, discovery: quiet))
        try await link.send(try ItemRequest.note("see you at five"), to: pc)
        try await link.send(try ItemRequest.note("https://alazy.app/send/", clip: true), to: pc)
        let sent = try randomFile(in: folder, bytes: 3_000_000, name: "payload.bin")
        let progress = Recorded()
        let duplicate = try await link.sendFile(at: sent.url, mime: nil, to: pc) { progress.add(String($0)) }
        XCTAssertFalse(duplicate)
        let texts = host.events.receivedTexts
        XCTAssertEqual(texts.map(\.kind).sorted(), ["link", "text"])
        XCTAssertEqual(texts.first { $0.kind == "link" }?.clip, true)
        let landed = host.received.appendingPathComponent("Test phone/payload.bin")
        XCTAssertEqual(try Data(contentsOf: landed), sent.data)
        XCTAssertEqual(progress.all.last, String(sent.data.count))
    }

    func testARepeatedSendIdIsOnlyAcknowledged() async throws {
        let pc = try await pair()
        let link = GuestLink(store: store, connector: PcConnector(store: store, discovery: quiet))
        let sent = try randomFile(in: folder, bytes: 1000, name: "once.bin")
        let id = newSendId()
        _ = try await link.sendFile(at: sent.url, mime: nil, sendId: id, to: pc)
        _ = try await link.sendFile(at: sent.url, mime: nil, sendId: id, to: pc)
        XCTAssertEqual(host.events.receivedFiles.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: host.received.appendingPathComponent("Test phone").path), ["once.bin"])
    }

    func testTheLibraryIdsTheHostLacksAreTold() async throws {
        let pc = try await pair()
        let link = GuestLink(store: store, connector: PcConnector(store: store, discovery: quiet))
        let sent = try randomFile(in: folder, bytes: 100, name: "IMG_1.jpg")
        _ = try await link.sendFile(at: sent.url, mime: "image/jpeg", sourceId: "asset-1", to: pc)
        let missing = try await link.galleryMissing(["asset-1", "asset-2"], for: pc)
        XCTAssertEqual(missing, ["asset-2"])
    }

    func testAComputerWithoutAReadableSecretIsNotAsked() async throws {
        let pc = try await pair()
        try MemorySecretsHolder.drop(store, pc.id)
        let link = GuestLink(store: store, connector: PcConnector(store: store, discovery: quiet))
        do {
            try await link.send(try ItemRequest.note("hello"), to: pc)
            XCTFail("Expected a refusal")
        } catch let error as LazySendKit.LinkError {
            XCTAssertEqual(error.code, "keyUnreadable")
        }
    }

    func testTheConnectorFindsTheComputerAndLearnsItsAddress() async throws {
        let pc = try await pair()
        let connector = PcConnector(store: store, discovery: quiet)
        let reach = await connector.connect(pc, search: false)
        XCTAssertEqual(reach.reached?.host, "127.0.0.1")
        XCTAssertEqual(store.get(pc.id)?.lastAddress, "127.0.0.1")
    }

    func testTheConnectorSaysUnreachableThenForgotten() async throws {
        let pc = try await pair()
        let connector = PcConnector(store: store, discovery: quiet, timeout: 3)
        await host.host.stop()
        var reach = await connector.connect(pc, search: false)
        guard case .unreachable = reach else { return XCTFail("Expected unreachable, got \(reach)") }
        _ = try await host.host.start(port: UInt16(host.port))
        _ = await host.host.removeDevice(id: store.phoneId)
        reach = await connector.connect(pc, search: false)
        guard case .forgotten = reach else { return XCTFail("Expected forgotten, got \(reach)") }
    }

    func testTheCollectorTakesWhatWaitsAndTheSinkHearsBeforeTheAcknowledgement() async throws {
        let pc = try await pair()
        let guest = store.phoneId
        _ = try host.host.queueText(deviceId: guest, text: "from the computer", clip: true)
        let file = try randomFile(in: host.root, bytes: 200_000, name: "from-host.bin")
        _ = try host.host.queueFile(deviceId: guest, path: file.url.path, mime: nil, sourceId: nil, takenMs: nil, clip: false)
        let collector = try PcCollector(pc: pc, store: store, root: folder.appendingPathComponent("in"), indexDirectory: folder.appendingPathComponent("index"),
                                        platform: LinkPlatform())
        let sink = Taken(host: host.host, guest: guest)
        while try await collector.collect(wait: 0, sink: sink) {}
        XCTAssertEqual(sink.items.map(\.kind), ["text", "file"])
        XCTAssertEqual(sink.items.first?.text, "from the computer")
        XCTAssertTrue(sink.items.first?.clip == true)
        let path = try XCTUnwrap(sink.items.last?.path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), file.data)
        // What the host still held when the sink heard of each item: the item itself, not yet acknowledged.
        XCTAssertEqual(sink.pendingWhenHeard, [2, 1])
        XCTAssertTrue(host.host.pending(deviceId: guest).isEmpty)
        XCTAssertTrue(collector.isCurrent)
    }

    func testTheGallerySendsWhatTheHostLacksOnceAndSkipsWhatIsUnreadable() async throws {
        let pc = try await pair()
        let link = GuestLink(store: store, connector: PcConnector(store: store, discovery: quiet))
        let items = (1...3).map { number in
            GalleryItem(sourceId: "asset-\(number)", name: "IMG_\(number).jpg", mime: "image/jpeg", modified: Date(timeIntervalSince1970: 1_615_809_600),
                        sizeHint: 3) {
                if number == 2 { throw CocoaError(.fileReadUnknown) }
                let temp = self.folder.appendingPathComponent("export-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                let file = temp.appendingPathComponent("original")
                try Data([1, 2, 3]).write(to: file)
                return ExportedFile(url: file, size: 3, cleanup: { try? FileManager.default.removeItem(at: temp) })
            }
        }
        let sync = GallerySync(items: items, link: link, pc: pc, awaitReachable: { true }, report: { _ in })
        let result = try await sync.run()
        XCTAssertEqual(result, .finished(sent: 2, failed: 1))
        XCTAssertEqual(host.events.receivedFiles.compactMap(\.sourceId).sorted(), ["asset-1", "asset-3"])
        let names = host.events.receivedFiles.map { URL(fileURLWithPath: $0.path).lastPathComponent }.sorted()
        XCTAssertEqual(names, ["IMG_1.jpg", "IMG_3.jpg"])
        let again = try await GallerySync(items: items, link: link, pc: pc, awaitReachable: { true }, report: { _ in }).run()
        XCTAssertEqual(again, .finished(sent: 0, failed: 1))
    }
}

private final class Recorded: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func add(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private final class Taken: SendCollectSink, @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [SendCollectedItem] = []
    private var counts: [Int] = []
    private let host: SendHost
    private let guest: String

    init(host: SendHost, guest: String) {
        self.host = host
        self.guest = guest
    }

    var items: [SendCollectedItem] { lock.lock(); defer { lock.unlock() }; return taken }
    var pendingWhenHeard: [Int] { lock.lock(); defer { lock.unlock() }; return counts }

    func item(item: SendCollectedItem) {
        let waiting = host.pending(deviceId: guest).count
        lock.lock()
        taken.append(item)
        counts.append(waiting)
        lock.unlock()
    }

    func failed(id: String, reason: String) {}
}

private enum MemorySecretsHolder {
    /// Takes a computer's secret out of the store's keychain stand-in, as a keychain that gives it up no more would.
    static func drop(_ store: PcStore, _ id: String) throws {
        let mirror = Mirror(reflecting: store)
        let secrets = mirror.children.first { $0.label == "secrets" }?.value as? SecretStore
        try secrets?.delete(for: id)
    }
}
