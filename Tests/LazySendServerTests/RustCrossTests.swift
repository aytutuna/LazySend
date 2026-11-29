#if os(macOS)
import CryptoKit
import Foundation
import XCTest
@testable import LazySendKit
@testable import LazySendServer

// The Swift link code against the Rust core, in both directions, with the Rust `cross` example as a child process: the Rust
// guest against the Swift host (LinkService), and the Swift phone client (LazySendKit) and the Mac's GuestService against the
// Rust host, whose certificate is served through a signer. LAZY_CROSS_CLI names the example (cargo build -p lazy-send-link
// --example cross in LazyKit/rust); without it these tests do nothing, and with LAZY_CROSS_REQUIRED=1 they fail instead.
// CI sets it and counts the tests that ran, so a run with none fails. Child processes need macOS, so the iOS build leaves this file out.

private let taken = ISO8601DateFormatter().date(from: "2026-03-15T10:20:30Z")!
private let takenText = "2026-03-15T10:20:30Z"

private func crossCli() throws -> String? {
    if let path = ProcessInfo.processInfo.environment["LAZY_CROSS_CLI"], !path.isEmpty { return path }
    if ProcessInfo.processInfo.environment["LAZY_CROSS_REQUIRED"] == "1" {
        throw NSError(domain: "RustCross", code: 1, userInfo: [NSLocalizedDescriptionKey: "LAZY_CROSS_CLI is not set."])
    }
    return nil
}

private func digits(_ text: String) -> String {
    text.filter { $0 != " " }
}

/// The Rust example as a child process whose stdout lines are JSON events.
final class RustProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [[String: Any]] = []
    private var errors = ""
    private var pending = Data()
    private let process = Process()
    private let input = Pipe()

    init(_ cli: String, _ mode: String, _ arguments: [String]) throws {
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = [mode] + arguments
        let output = Pipe()
        let failure = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = failure
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if !data.isEmpty { self?.take(data) }
        }
        failure.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8) { self?.noteError(text) }
        }
        try process.run()
    }

    private func take(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        while let newline = pending.firstIndex(of: 10) {
            let line = pending[pending.startIndex..<newline]
            pending.removeSubrange(pending.startIndex...newline)
            if let event = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] { events.append(event) }
        }
    }

    private func noteError(_ text: String) {
        lock.lock()
        errors += text
        lock.unlock()
    }

    var errorText: String {
        lock.lock()
        defer { lock.unlock() }
        return errors
    }

    func send(_ line: String) {
        try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    func all(_ name: String) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return events.filter { $0["event"] as? String == name }
    }

    func wait(_ name: String, seconds: TimeInterval = 120, where match: ([String: Any]) -> Bool = { _ in true }) async throws -> [String: Any] {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let found = all(name).first(where: match) { return found }
            if !process.isRunning && process.terminationStatus != 0 {
                throw NSError(domain: "RustCross", code: 2, userInfo: [NSLocalizedDescriptionKey: "The Rust process exited with \(process.terminationStatus). \(errorText)"])
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw NSError(domain: "RustCross", code: 3, userInfo: [NSLocalizedDescriptionKey: "No '\(name)' event from Rust. \(errorText)"])
    }

    func finish() async throws -> [String: Any] {
        let done = try await wait("result", seconds: 180)
        return done["result"] as? [String: Any] ?? [:]
    }

    func close() {
        if process.isRunning {
            send("quit")
            let end = Date().addingTimeInterval(5)
            while process.isRunning && Date() < end { Thread.sleep(forTimeInterval: 0.05) }
            if process.isRunning { process.terminate() }
        }
        (process.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        (process.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
    }
}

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

/// The Mac app's guest on its own folders, as GuestService is built there.
private final class CrossGuest {
    let paths: SendPaths
    let hosts: PcStore
    let guest: GuestService
    let texts = Events<ReceivedItem>()
    let files = Events<ReceivedFile>()

    init(root: URL, guestId: String) {
        paths = SendPaths(root: root.appendingPathComponent("guest-state"), defaultReceiveRoot: root.appendingPathComponent("guest-received"))
        hosts = PcStore(file: paths.root.appendingPathComponent("hosts.json"), secrets: MemorySecrets(), phoneId: guestId)
        let quiet = Discovery(announced: { _ in [:] }, subnets: { [] }, probe: { _, _ in [] })
        guest = GuestService(hosts: hosts, connector: PcConnector(store: hosts, discovery: quiet), history: ReceivedHistory(url: paths.historyFile),
                             settings: SendSettings(paths: paths), pending: PendingSends(url: paths.root.appendingPathComponent("pending.json")),
                             guestName: "Cross Mac", appVersion: "1.0", firstRetry: 0.2, lastRetry: 0.5)
        let texts = self.texts, files = self.files
        guest.onTextReceived = { texts.add($0) }
        guest.onFileReceived = { files.add($0) }
    }

    var received: URL { paths.defaultReceiveRoot }
}

final class RustCrossTests: XCTestCase {
    private var harness: Harness!
    private var work: URL!
    private var processes: [RustProcess] = []

    override func setUp() async throws {
        harness = try await Harness()
        work = harness.root.appendingPathComponent("cross", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        processes.forEach { $0.close() }
        processes = []
        await harness.tearDown()
    }

    private func start(_ cli: String, _ mode: String, _ arguments: [String]) throws -> RustProcess {
        let process = try RustProcess(cli, mode, arguments)
        processes.append(process)
        return process
    }

    private func sha(of url: URL) throws -> String {
        sha256(try Data(contentsOf: url))
    }

    private func modified(_ url: URL) throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }

    func testARustGuestPairsByLinkAndSendsEverythingToTheSwiftHost() async throws {
        guard let cli = try crossCli() else { return }
        let guestId = "rust-guest-0001"
        let big = work.appendingPathComponent("big.bin")
        try bytes(50 * 1024 * 1024).write(to: big)
        let gallery = work.appendingPathComponent("gallery", isDirectory: true)
        try FileManager.default.createDirectory(at: gallery, withIntermediateDirectories: true)
        for i in 0..<3 { try bytes(5000 + i, seed: UInt8(i)).write(to: gallery.appendingPathComponent("IMG_\(i).jpg")) }

        // What waits on the Swift host for the Rust guest: a text, a link, a file and a gallery file.
        let hostFile = bytes(300_000)
        let hostPhoto = bytes(40_000, seed: 9)
        let hostFileURL = work.appendingPathComponent("from-host.bin")
        let hostPhotoURL = work.appendingPathComponent("HOST_1.jpg")
        try hostFile.write(to: hostFileURL)
        try hostPhoto.write(to: hostPhotoURL)
        let outbox = harness.service.outbox
        _ = try outbox.queueText(guestId, "from the Swift host", clip: true)
        _ = try outbox.queueLink(guestId, "https://example.com/from-host")
        _ = outbox.queueFiles(guestId, [(url: hostFileURL, bookmark: nil, mime: nil)])
        _ = try outbox.queueGalleryFile(guestId, url: hostPhotoURL, mime: "image/jpeg", sourceId: "host-asset-1", taken: taken)

        let asked = Events<PairRequest>()
        harness.service.router.approvePairing = { request in
            asked.add(request)
            return true
        }
        let code = harness.service.openPairing(addresses: ["127.0.0.1"])
        let rust = try start(cli, "guest", ["uri=\(code.uri)", "port=\(harness.port)", "id=\(guestId)", "name=Rust Guest", "dir=\(work.appendingPathComponent("guest").path)",
                                            "text=hello from rust", "clip=1", "file=\(big.path)", "cut=20000000", "repeatfile=1", "gallery=\(gallery.path)",
                                            "taken=\(takenText)", "collect=1"])
        let result = try await rust.finish()

        // Pairing: the host asked its user and knows the guest by id and name, and the guest pinned the host's key.
        XCTAssertEqual(asked.all.first?.phoneName, "Rust Guest")
        XCTAssertEqual(harness.service.devices.devices.map(\.id), [guestId])
        XCTAssertEqual(harness.service.devices.devices.first?.name, "Rust Guest")
        XCTAssertEqual(result["hostId"] as? String, code.desktopId)
        XCTAssertEqual(result["fingerprint"] as? String, Base64Url.encode(harness.service.fingerprint))

        // Text, a link and a clip flag; the same send id twice is one item.
        let items = harness.service.history.items
        XCTAssertTrue(items.contains { $0.kind == "text" && $0.text == "hello from rust" && $0.clip == true })
        XCTAssertTrue(items.contains { $0.kind == "link" && $0.url == "https://example.com/rust" })
        XCTAssertEqual(items.filter { $0.text == "sent twice" }.count, 1)
        XCTAssertEqual((result["repeat"] as? [String: Any])?["sameId"] as? Bool, true)

        // The 50 MB file: the connection was cut part of the way and the upload went on from the host's offset.
        XCTAssertEqual(result["cut"] as? Bool, true)
        XCTAssertEqual((result["file"] as? [String: Any])?["done"] as? Bool, true)
        let proxied = (result["proxyBytes"] as? NSNumber)?.int64Value ?? 0
        XCTAssertTrue((52_428_800...56_000_000).contains(proxied), "\(proxied) bytes crossed the wire")
        let landed = harness.received.appendingPathComponent("Rust Guest/big.bin")
        XCTAssertEqual(try sha(of: landed), try sha(of: big))
        XCTAssertEqual((result["repeatFile"] as? [String: Any])?["sameId"] as? Bool, true)
        let names = try FileManager.default.contentsOfDirectory(atPath: harness.received.appendingPathComponent("Rust Guest").path)
        XCTAssertEqual(names.filter { $0.hasPrefix("small") }.count, 1)

        // The gallery: filed by month, dated from taken, and a second run sends nothing.
        let month = harness.received.appendingPathComponent("Rust Guest/Gallery/2026-03")
        let filed = try FileManager.default.contentsOfDirectory(atPath: month.path)
        XCTAssertEqual(filed.count, 3)
        XCTAssertEqual(try modified(month.appendingPathComponent("IMG_0.jpg")).timeIntervalSince1970, taken.timeIntervalSince1970, accuracy: 1)
        let g = try XCTUnwrap(result["gallery"] as? [String: Any])
        XCTAssertEqual([g["sent"], g["again"], g["sentAgain"]].map { ($0 as? NSNumber)?.intValue }, [3, 3, 0])
        XCTAssertTrue(harness.service.gallery.contains(guestId, "g-IMG_1.jpg"))

        // The outbox: everything arrived, the gallery file in its month with its time, and the host's queue is empty.
        let got = try XCTUnwrap(result["collected"] as? [[String: Any]])
        XCTAssertEqual(got.count, 4)
        XCTAssertTrue(got.contains { $0["kind"] as? String == "text" && $0["text"] as? String == "from the Swift host" && $0["clip"] as? Bool == true })
        let photo = try XCTUnwrap(got.first { ($0["sourceId"] as? String) != nil })
        let photoURL = URL(fileURLWithPath: try XCTUnwrap(photo["path"] as? String))
        XCTAssertTrue(photoURL.path.contains("Gallery") && photoURL.path.contains("2026-03"), photoURL.path)
        XCTAssertEqual(try Data(contentsOf: photoURL), hostPhoto)
        XCTAssertEqual(try modified(photoURL).timeIntervalSince1970, taken.timeIntervalSince1970, accuracy: 1)
        let fileEntry = try XCTUnwrap(got.first { $0["kind"] as? String == "file" && ($0["sourceId"] as? String) == nil })
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(fileEntry["path"] as? String))), hostFile)
        XCTAssertTrue(outbox.pending(guestId).isEmpty)
    }

    func testARustGuestPairsByShortCodeAndBothScreensShowTheSameDigits() async throws {
        guard let cli = try crossCli() else { return }
        _ = harness.service.openPairing(addresses: ["127.0.0.1"])
        let session = try XCTUnwrap(harness.service.pairing)
        let rust = try start(cli, "guest", ["code=\(session.shortCodeText.lowercased())", "port=\(harness.port)", "name=Rust Phone",
                                            "dir=\(work.appendingPathComponent("guest").path)", "text=by code"])
        _ = try await rust.finish()
        let matchEvent = try await rust.wait("match")
        let guestSaw = try XCTUnwrap(matchEvent["match"] as? String)

        XCTAssertEqual(digits(guestSaw), digits(SpkiFingerprint.matchCode(harness.service.fingerprint, shortCode: session.shortCode)))
        XCTAssertTrue(harness.service.history.items.contains { $0.text == "by code" })
    }

    func testASwiftComputerAndPhonePairWithARustHostThroughItsSignerCertificateAndSendEverything() async throws {
        guard let cli = try crossCli() else { return }
        let rust = try start(cli, "host", ["dir=\(work.appendingPathComponent("host").path)", "name=Rust PC", "cut=20000000", "signer=1"])
        let ready = try await rust.wait("ready")
        let proxy = try XCTUnwrap((ready["proxyPort"] as? NSNumber)?.intValue)
        let receiveRoot = URL(fileURLWithPath: try XCTUnwrap(ready["receiveRoot"] as? String))
        var code = try PairingCode.parse(try XCTUnwrap(ready["uri"] as? String))
        code.port = proxy
        XCTAssertEqual(code.fingerprint, ready["fingerprint"] as? String)
        let guestId = "swift-guest-0001"
        let mac = CrossGuest(root: work, guestId: guestId)
        defer { mac.guest.stop() }

        // The Mac's guest pins the key from the code; the certificate behind it is served through a signer.
        let pc = try await mac.guest.pair(code)
        let approval = try await rust.wait("approval")
        XCTAssertEqual(digits(code.checkCode), approval["match"] as? String)
        XCTAssertEqual(pc.id, ready["desktopId"] as? String)
        XCTAssertEqual(pc.name, "Rust PC")
        XCTAssertEqual(pc.fingerprint, ready["fingerprint"] as? String)
        _ = try await rust.wait("paired") { $0["id"] as? String == guestId }

        try await mac.guest.send(try ItemRequest.note("hello from swift", clip: true), to: pc.id)
        try await mac.guest.send(try ItemRequest.note("https://example.com/swift"), to: pc.id)
        let text = try await rust.wait("text") { $0["text"] as? String == "hello from swift" }
        XCTAssertEqual(text["clip"] as? Bool, true)
        XCTAssertEqual((text["sendId"] as? String)?.count, 22)
        _ = try await rust.wait("text") { $0["url"] as? String == "https://example.com/swift" }

        // A send id repeated by the same guest is one item on the host.
        let secret = try XCTUnwrap(mac.hosts.secret(for: pc.id))
        let client = LinkClient(endpoint: Endpoint(host: "127.0.0.1", port: proxy), pin: code.pin, credentials: Credentials(deviceId: guestId, secret: secret))
        var twice = try ItemRequest.note("sent twice")
        twice.sendId = "swift-cross-send-id-1"
        let first = try await client.postItem(twice)
        let again = try await client.postItem(twice)
        XCTAssertEqual(first.id, again.id)
        XCTAssertTrue(again.done)
        XCTAssertEqual(rust.all("text").filter { $0["text"] as? String == "sent twice" }.count, 1)

        // 50 MB through a proxy that cuts the connection part of the way; the send goes on from the host's offset.
        let big = work.appendingPathComponent("big.bin")
        try bytes(50 * 1024 * 1024).write(to: big)
        try await mac.guest.sendFile(at: big, to: pc.id)
        let landed = try await rust.wait("file") { ($0["path"] as? String)?.hasSuffix("big.bin") == true }
        let landedURL = URL(fileURLWithPath: try XCTUnwrap(landed["path"] as? String))
        XCTAssertEqual(try sha(of: landedURL), try sha(of: big))
        XCTAssertEqual(landedURL.deletingLastPathComponent().lastPathComponent, "Cross Mac")

        // A gallery: the check, the upload with a source id, the check again.
        let ids = (0..<3).map { "swift-asset-\($0)" }
        let missing = try await client.galleryMissing(ids)
        XCTAssertEqual(missing, ids)
        for id in ids {
            let photo = bytes(4000 + id.count, seed: 3)
            let request = ItemRequest(kind: "file", name: id + ".jpg", size: Int64(photo.count), modified: takenText, sourceId: id, sha256: sha256(photo), sendId: newSendId())
            let state = try await client.postItem(request)
            XCTAssertFalse(state.done)
            let answer = try await client.putChunk(id: state.id, offset: 0, data: photo, onBytes: { _ in })
            XCTAssertTrue(answer.done)
        }
        let stillMissing = try await client.galleryMissing(ids)
        XCTAssertTrue(stillMissing.isEmpty)
        let month = receiveRoot.appendingPathComponent("Cross Mac/Gallery/2026-03")
        let filed = try FileManager.default.contentsOfDirectory(atPath: month.path)
        XCTAssertEqual(filed.count, 3)
        XCTAssertEqual(try modified(month.appendingPathComponent(filed[0])).timeIntervalSince1970, taken.timeIntervalSince1970, accuracy: 1)
        let duplicate = try await client.postItem(ItemRequest(kind: "file", name: "again.jpg", size: 10, sourceId: ids[0]))
        XCTAssertEqual(duplicate.duplicate, true)

        // The host's outbox, collected by the Mac's guest: text, a link, a file and a gallery file with its taken time.
        let hostFile = work.appendingPathComponent("from-rust.bin")
        try bytes(250_000).write(to: hostFile)
        let hostPhoto = work.appendingPathComponent("RUST_1.jpg")
        try bytes(30_000, seed: 5).write(to: hostPhoto)
        mac.guest.start()
        rust.send("cliptext \(guestId) from the rust host")
        rust.send("link \(guestId) https://example.com/from-rust")
        rust.send("file \(guestId) \(hostFile.path)")
        rust.send("gallery \(guestId) \(hostPhoto.path) rust-asset-1 \(takenText)")
        let arrived = await waitUntil(timeout: 60) { mac.texts.all.count == 2 && mac.files.all.count == 2 }
        XCTAssertTrue(arrived)
        XCTAssertTrue(mac.texts.all.contains { $0.text == "from the rust host" && $0.clip == true })
        XCTAssertTrue(mac.texts.all.contains { $0.url == "https://example.com/from-rust" })
        let plain = try XCTUnwrap(mac.files.all.first { $0.sourceId == nil })
        XCTAssertEqual(try Data(contentsOf: plain.url), try Data(contentsOf: hostFile))
        let library = try XCTUnwrap(mac.files.all.first { $0.sourceId == "rust-asset-1" })
        XCTAssertTrue(library.url.path.contains("Gallery") && library.url.path.contains("2026-03"), library.url.path)
        XCTAssertEqual(try Data(contentsOf: library.url), try Data(contentsOf: hostPhoto))
        XCTAssertEqual(try modified(library.url).timeIntervalSince1970, taken.timeIntervalSince1970, accuracy: 1)
        let acknowledged = try await client.outbox(wait: 0)
        XCTAssertTrue(acknowledged.items.isEmpty)

        // The proxy cut a connection during the file and the whole send still crossed the wire only once.
        rust.send("quit")
        let cut = try await rust.wait("cut")
        XCTAssertEqual(cut["cut"] as? Bool, true)
        let bytesSeen = (cut["bytes"] as? NSNumber)?.int64Value ?? 0
        XCTAssertTrue((52_428_800...56_000_000).contains(bytesSeen), "\(bytesSeen) bytes crossed the wire")
    }

    func testASwiftComputerPairsWithARustHostByShortCodeAndAWrongKeyIsRefused() async throws {
        guard let cli = try crossCli() else { return }
        let rust = try start(cli, "host", ["dir=\(work.appendingPathComponent("host").path)", "name=Rust PC", "signer=1"])
        let ready = try await rust.wait("ready")
        let port = try XCTUnwrap((ready["port"] as? NSNumber)?.intValue)
        let mac = CrossGuest(root: work, guestId: "swift-guest-0002")
        defer { mac.guest.stop() }
        let nearby = NearbyHost(id: try XCTUnwrap(ready["desktopId"] as? String), name: "Rust PC", addresses: ["127.0.0.1"], port: port)
        let shown = Events<String>()

        let pc = try await mac.guest.pair(host: nearby, code: try XCTUnwrap(ready["shortCode"] as? String).lowercased(), confirm: { match in
            shown.add(match)
            return true
        })

        XCTAssertEqual(digits(shown.all.first ?? ""), ready["matchCode"] as? String)
        let approval = try await rust.wait("approval")
        XCTAssertEqual(approval["match"] as? String, ready["matchCode"] as? String)
        XCTAssertEqual(pc.fingerprint, ready["fingerprint"] as? String)

        // A wrong key is refused: a phone pinned to another key never gets as far as sending.
        let wrong = LinkClient(endpoint: Endpoint(host: "127.0.0.1", port: port), pin: Data(count: 32))
        do {
            _ = try await wrong.health()
            XCTFail("A client pinned to another key reached the host.")
        } catch {
        }
    }
}
#endif
