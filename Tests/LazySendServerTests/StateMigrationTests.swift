import Foundation
import XCTest
@testable import LazySendKit
@testable import LazySendServer

/// The state the Swift link kept goes into the Rust core's folder once: times become milliseconds, the marker is written last.
final class StateMigrationTests: XCTestCase {
    private var root: URL!
    private var paths: SendPaths!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lazysend-migrate-" + UUID().uuidString, isDirectory: true)
        paths = SendPaths(root: root.appendingPathComponent("Host"), defaultReceiveRoot: root.appendingPathComponent("received"))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private let guestId = "guest-phone-0001"

    private func write(_ json: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    // 2021-03-15T12:00:00Z
    private let noon = Int64(1_615_809_600_000)

    private func oldState() throws {
        try write("""
        {"desktopId": "0123456789abcdef0123456789abcdef", "devices": [{"id": "\(guestId)", "name": "Pixel", "platform": "android",
         "appVersion": "1.2", "secretHash": "abc123", "paired": "2021-03-15T12:00:00Z", "lastSeen": "2021-03-15T12:01:00Z"}]}
        """, to: paths.devicesFile)
        try write("""
        {"items": [{"id": "note-0001", "deviceId": "\(guestId)", "deviceName": "Pixel", "kind": "text", "text": "hello", "received": "2021-03-15T12:00:00Z",
         "sendId": "send-id-0001-abcdef", "clip": true}]}
        """, to: paths.historyFile)
        try write("""
        {"items": [{"id": "out-0001", "deviceId": "\(guestId)", "kind": "file", "path": "/tmp/a.bin", "bookmark": "Ym9va21hcms=", "name": "a.bin", "size": 3,
         "taken": "2021-03-15T12:00:00Z", "queued": "2021-03-15T12:00:00Z", "clip": true}]}
        """, to: paths.outboxFile)
        try write("""
        {"id": "item-0001", "deviceId": "\(guestId)", "deviceName": "Pixel", "name": "big.bin", "size": 9, "directory": "/tmp/x",
         "started": "2021-03-15T12:00:00Z", "done": false, "modified": "2021-03-15T12:00:00Z"}
        """, to: paths.incomingDirectory.appendingPathComponent("item-0001.json"))
        try write("asset-1\nasset-2\n", to: paths.indexDirectory.appendingPathComponent("\(guestId).txt"))
    }

    func testTheTimesBecomeMillisecondsAndTheFieldsStay() throws {
        try oldState()
        try StateMigration.toRust(from: paths, to: paths.rustDirectory)
        let rust = paths.rustDirectory
        let devices = try read(rust.appendingPathComponent("devices.json"))
        XCTAssertEqual(devices["desktopId"] as? String, "0123456789abcdef0123456789abcdef")
        let device = try XCTUnwrap((devices["devices"] as? [[String: Any]])?.first)
        XCTAssertEqual(device["secretHash"] as? String, "abc123")
        XCTAssertEqual((device["paired"] as? NSNumber)?.int64Value, noon)
        XCTAssertEqual((device["lastSeen"] as? NSNumber)?.int64Value, noon + 60_000)
        let history = try XCTUnwrap((try read(rust.appendingPathComponent("history.json"))["items"] as? [[String: Any]])?.first)
        XCTAssertEqual((history["received"] as? NSNumber)?.int64Value, noon)
        XCTAssertEqual(history["clip"] as? Bool, true)
        let outbox = try XCTUnwrap((try read(rust.appendingPathComponent("outbox.json"))["items"] as? [[String: Any]])?.first)
        XCTAssertEqual((outbox["queued"] as? NSNumber)?.int64Value, noon)
        XCTAssertEqual((outbox["taken"] as? NSNumber)?.int64Value, noon)
        XCTAssertNil(outbox["bookmark"])
        XCTAssertEqual(try read(rust.appendingPathComponent("bookmarks.json"))["out-0001"] as? String, "Ym9va21hcms=")
        let incoming = try read(rust.appendingPathComponent("incoming/item-0001.json"))
        XCTAssertEqual((incoming["started"] as? NSNumber)?.int64Value, noon)
        XCTAssertEqual(incoming["directory"] as? String, "/tmp/x")
        XCTAssertEqual(try String(contentsOf: rust.appendingPathComponent("index/\(guestId).txt")), "asset-1\nasset-2\n")
        XCTAssertTrue(StateMigration.isDone(rust))
    }

    func testTheSwiftFilesStayWhereTheyAre() throws {
        try oldState()
        try StateMigration.toRust(from: paths, to: paths.rustDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.devicesFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.outboxFile.path))
        XCTAssertTrue(try String(contentsOf: paths.devicesFile).contains("2021-03-15T12:00:00Z"))
    }

    func testASecondRunChangesNothing() throws {
        try oldState()
        try StateMigration.toRust(from: paths, to: paths.rustDirectory)
        let file = paths.rustDirectory.appendingPathComponent("devices.json")
        try Data("{\"desktopId\":\"changed-after-the-move\",\"devices\":[]}".utf8).write(to: file)
        try write("{\"items\": []}", to: paths.historyFile)
        try StateMigration.toRust(from: paths, to: paths.rustDirectory)
        XCTAssertEqual(try read(file)["desktopId"] as? String, "changed-after-the-move")
        let history = try XCTUnwrap(try read(paths.rustDirectory.appendingPathComponent("history.json"))["items"] as? [[String: Any]])
        XCTAssertEqual(history.count, 1)
    }

    func testARunThatStoppedBeforeTheMarkerStartsAgainFromTheSwiftFiles() throws {
        try oldState()
        let rust = paths.rustDirectory
        try write("{\"desktopId\":\"half\",\"devices\":[]}", to: rust.appendingPathComponent("devices.json"))
        try write("not json at all", to: rust.appendingPathComponent("outbox.json"))
        XCTAssertFalse(StateMigration.isDone(rust))
        try StateMigration.toRust(from: paths, to: rust)
        XCTAssertEqual(try read(rust.appendingPathComponent("devices.json"))["desktopId"] as? String, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual((try read(rust.appendingPathComponent("outbox.json"))["items"] as? [Any])?.count, 1)
        XCTAssertTrue(StateMigration.isDone(rust))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rust.path).filter { $0.hasSuffix(".tmp") }, [])
    }

    func testAFreshInstallHasNothingToMoveAndStillWritesTheMarker() throws {
        try StateMigration.toRust(from: paths, to: paths.rustDirectory)
        XCTAssertTrue(StateMigration.isDone(paths.rustDirectory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.rustDirectory.appendingPathComponent("devices.json").path))
    }

    func testGalleryIdsAreAUnionWithoutRepeats() throws {
        try write("asset-2\nasset-3\n", to: paths.indexDirectory.appendingPathComponent("\(guestId).txt"))
        try write("asset-0\nasset-2", to: paths.rustDirectory.appendingPathComponent("index/\(guestId).txt"))
        try StateMigration.toRust(from: paths, to: paths.rustDirectory)
        let ids = try String(contentsOf: paths.rustDirectory.appendingPathComponent("index/\(guestId).txt")).split(separator: "\n").map(String.init)
        XCTAssertEqual(ids, ["asset-0", "asset-2", "asset-3"])
    }

    func testTheLinkCoreOpensOnWhatWasMoved() async throws {
        try oldState()
        // The queued file is where the old state says it is; one that is gone is taken back out when the core opens.
        try Data("abc".utf8).write(to: URL(fileURLWithPath: "/tmp/a.bin"))
        let service = try LinkService(paths: paths, identity: try Harness.identity(), name: "Test Mac")
        XCTAssertEqual(service.devices.desktopId, "0123456789abcdef0123456789abcdef")
        let device = try XCTUnwrap(service.devices.devices.first)
        XCTAssertEqual(device.name, "Pixel")
        XCTAssertEqual(device.paired, Date(timeIntervalSince1970: 1_615_809_600))
        XCTAssertEqual(service.receivedItems.map(\.text), ["hello"])
        XCTAssertEqual(service.receivedItems.first?.clip, true)
        let waiting = try XCTUnwrap(service.outbox.pending(guestId).first)
        XCTAssertEqual(waiting.id, "out-0001")
        XCTAssertEqual(waiting.queued, Date(timeIntervalSince1970: 1_615_809_600))
        XCTAssertEqual(HostedPhones.read(in: paths.root).map(\.id), [guestId])
    }

    func testTheCopiesOfQueuedFilesAreFoundAgainWhereTheContainerMoved() throws {
        let copies = root.appendingPathComponent("Outgoing", isDirectory: true)
        let copy = copies.appendingPathComponent("folder-0001/a.bin")
        try write("data", to: copy)
        try write("""
        {"items": [{"id": "out-0001", "deviceId": "\(guestId)", "kind": "file", "path": "/var/mobile/Containers/OLD-UUID/Host/Outgoing/folder-0001/a.bin",
         "name": "a.bin", "size": 4, "queued": 1615809600000}]}
        """, to: paths.rustDirectory.appendingPathComponent("outbox.json"))
        Outbox.relocate(in: paths.rustDirectory, copies: copies)
        let item = try XCTUnwrap((try read(paths.rustDirectory.appendingPathComponent("outbox.json"))["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["path"] as? String, copy.path)
    }

    func testFilesStillComingInFollowTheContainerOrAreDropped() throws {
        let documents = root.appendingPathComponent("NEW/Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents.appendingPathComponent("Pixel"), withIntermediateDirectories: true)
        let incoming = paths.rustDirectory.appendingPathComponent("incoming")
        try write("""
        {"id": "item-0001", "directory": "/var/mobile/Containers/Data/OLD/Documents/Pixel", "done": false, "size": 5}
        """, to: incoming.appendingPathComponent("item-0001.json"))
        try write("""
        {"id": "item-0002", "directory": "/somewhere/else/Pixel", "done": false, "size": 5}
        """, to: incoming.appendingPathComponent("item-0002.json"))
        try write("""
        {"id": "item-0003", "directory": "/gone/Documents/Pixel", "done": true, "path": "/gone/Documents/Pixel/a.txt"}
        """, to: incoming.appendingPathComponent("item-0003.json"))
        StateMigration.relocateIncoming(in: paths.rustDirectory, receiveRoot: documents)
        XCTAssertEqual(try read(incoming.appendingPathComponent("item-0001.json"))["directory"] as? String, documents.appendingPathComponent("Pixel").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: incoming.appendingPathComponent("item-0002.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: incoming.appendingPathComponent("item-0003.json").path))
    }
}
