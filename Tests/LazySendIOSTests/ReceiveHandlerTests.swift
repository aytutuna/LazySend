#if os(iOS)
import LazyLinkFfi
import LazySendKit
import XCTest
@testable import LazySendIOS
@testable import LazySendServer

/// What a computer's items come to on this phone, as the link core hands them over: a file already written into the staging folder.
@MainActor
final class ReceiveHandlerTests: XCTestCase {
    private struct Rig {
        var handler: ReceiveHandler
        var timeline: Timeline
        var folder: URL
        var staging: URL
        var env: AppEnvironment
    }

    private func rig(onClip: (@Sendable (ClipContent) -> Void)? = nil) -> Rig {
        let env = AppEnvironment.temporary()
        let timeline = Timeline(file: env.support.appendingPathComponent("timeline.json"))
        let staging = env.support.appendingPathComponent("Incoming", isDirectory: true)
        let handler = ReceiveHandler(pcId: "office-pc-0001", pcName: "Office PC", timeline: timeline, folder: env.documents, staging: staging,
                                     notifier: .silent, defaults: env.defaults,
                                     saved: SavedAssets(file: env.support.appendingPathComponent("saved-assets.json")), onClip: onClip)
        return Rig(handler: handler, timeline: timeline, folder: env.documents, staging: staging, env: env)
    }

    // The file as the core leaves it: `<staging>/<computer>/[Gallery/<month>/]<name>`.
    @discardableResult
    private func stage(_ rig: Rig, _ name: String, _ content: String, under sub: String = "") throws -> URL {
        var folder = rig.staging.appendingPathComponent("Office PC", isDirectory: true)
        if !sub.isEmpty { folder = folder.appendingPathComponent(sub, isDirectory: true) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        return url
    }

    private func item(_ id: String = "item-0001", kind: String = "file", text: String? = nil, url: String? = nil, path: URL? = nil, size: UInt64 = 0,
                      sourceId: String? = nil, clip: Bool = false) -> SendCollectedItem {
        SendCollectedItem(id: id, kind: kind, text: text, url: url, path: path?.path, size: size, sourceId: sourceId, clip: clip)
    }

    private func exists(_ folder: URL, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
    }

    func testTextAndLinksGoToTheTimeline() async {
        let rig = rig()
        rig.handler.item(item: item("note-0001", kind: "text", text: "hello"))
        rig.handler.item(item: item("note-0002", kind: "link", url: "https://alazy.app"))
        let arrived = await waitUntil { rig.timeline.get("in-note-0002") != nil }
        XCTAssertTrue(arrived)
        let text = rig.timeline.get("in-note-0001")
        XCTAssertEqual(text?.kind, .text)
        XCTAssertEqual(text?.title, "hello")
        XCTAssertEqual(text?.direction, .received)
        XCTAssertEqual(text?.pcName, "Office PC")
        XCTAssertEqual(text?.state, .done)
        XCTAssertEqual(rig.timeline.get("in-note-0002")?.kind, .link)
    }

    func testATextThatIsAlreadyInTheTimelineIsNotAddedAgain() async {
        let rig = rig()
        rig.handler.item(item: item("note-0001", kind: "text", text: "hello"))
        _ = await waitUntil { rig.timeline.get("in-note-0001") != nil }
        let count = rig.timeline.entries.count
        rig.handler.item(item: item("note-0001", kind: "text", text: "hello"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rig.timeline.entries.count, count)
    }

    func testAFileIsMovedOutOfStagingIntoDocumentsBeforeItIsReported() async throws {
        let rig = rig()
        let staged = try stage(rig, "report.txt", "hello")
        rig.handler.item(item: item(path: staged, size: 5))
        XCTAssertEqual(try Data(contentsOf: rig.folder.appendingPathComponent("report.txt")), Data("hello".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        _ = await waitUntil { rig.timeline.get("in-item-0001") != nil }
        let entry = rig.timeline.get("in-item-0001")
        XCTAssertEqual(entry?.state, .done)
        XCTAssertEqual(entry?.fileName, "report.txt")
        XCTAssertEqual(entry?.bytes, 5)
    }

    func testANameThatIsTakenGetsANumber() async throws {
        let rig = rig()
        rig.handler.item(item: item("item-0001", path: try stage(rig, "a.txt", "one"), size: 3))
        rig.handler.item(item: item("item-0002", path: try stage(rig, "a.txt", "two"), size: 3))
        XCTAssertEqual(try Data(contentsOf: rig.folder.appendingPathComponent("a.txt")), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: rig.folder.appendingPathComponent("a (2).txt")), Data("two".utf8))
    }

    func testAFileThatCannotBeMovedStaysInStagingAndGoesOnTheNextTry() async throws {
        let rig = rig()
        let missing = rig.staging.appendingPathComponent("Office PC/gone.txt")
        rig.handler.item(item: item(path: missing, size: 1))
        XCTAssertFalse(exists(rig.folder, "gone.txt"))
        let staged = try stage(rig, "late.txt", "late")
        rig.handler.removeStaleParts()
        XCTAssertEqual(try Data(contentsOf: rig.folder.appendingPathComponent("late.txt")), Data("late".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        let shown = await waitUntil { rig.timeline.entries.contains { $0.title == "late.txt" && $0.state == .done } }
        XCTAssertTrue(shown)
    }

    func testGalleryFilesKeepTheirMonthFolderAndShareOneRow() async throws {
        let rig = rig()
        let first = try stage(rig, "IMG_1.jpg", "one", under: "Gallery/2021-03")
        let taken = Date(timeIntervalSince1970: 1_615_809_600)
        try FileManager.default.setAttributes([.modificationDate: taken], ofItemAtPath: first.path)
        rig.handler.item(item: item("item-0001", path: first, size: 3, sourceId: "asset-1#photo"))
        rig.handler.item(item: item("item-0002", path: try stage(rig, "IMG_2.jpg", "two", under: "Gallery/2021-03"), size: 3, sourceId: "asset-2#photo"))
        let placed = rig.folder.appendingPathComponent("Office PC/Gallery/2021-03/IMG_1.jpg")
        XCTAssertEqual(try Data(contentsOf: placed), Data("one".utf8))
        XCTAssertTrue(exists(rig.folder, "Office PC/Gallery/2021-03/IMG_2.jpg"))
        let modified = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: placed.path)[.modificationDate] as? Date)
        XCTAssertEqual(modified.timeIntervalSince1970, taken.timeIntervalSince1970, accuracy: 1)
        _ = await waitUntil { rig.timeline.get("in-gallery-office-pc-0001")?.count == 2 }
        let row = rig.timeline.get("in-gallery-office-pc-0001")
        XCTAssertEqual(row?.kind, .gallery)
        XCTAssertEqual(row?.count, 2)
        XCTAssertNil(rig.timeline.get("in-item-0001"))
    }

    func testAnItemThatFailedMarksItsEntry() async {
        let rig = rig()
        rig.handler.failed(id: "item-0009", reason: "nope")
        _ = await waitUntil { rig.timeline.get("in-item-0009") != nil }
        XCTAssertEqual(rig.timeline.get("in-item-0009")?.state, .failed)
        XCTAssertEqual(rig.timeline.get("in-item-0009")?.detail, "nope")
    }

    func testAFileStrandedUnderAnOldNameOfTheComputerIsStillPlaced() throws {
        let rig = rig()
        let folder = rig.staging.appendingPathComponent("Old Name", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: folder.appendingPathComponent("stranded.txt"))
        rig.handler.removeStaleParts()
        XCTAssertEqual(try Data(contentsOf: rig.folder.appendingPathComponent("stranded.txt")), Data("kept".utf8))
    }

    func testOldPartsGoAndFreshOnesStay() throws {
        let rig = rig()
        let old = try stage(rig, "0123456789abcdef0123456789abcdef.part", "x")
        let fresh = try stage(rig, "fedcba9876543210fedcba9876543210.part", "y")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 24 * 3600)], ofItemAtPath: old.path)
        rig.handler.removeStaleParts()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        rig.handler.discardParts()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testAFinishedFileCalledPartIsPlacedNotDeleted() throws {
        let rig = rig()
        let named = try stage(rig, "archive01.part", "mine")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-9 * 24 * 3600)], ofItemAtPath: named.path)
        rig.handler.removeStaleParts()
        rig.handler.discardParts()
        XCTAssertEqual(try Data(contentsOf: rig.folder.appendingPathComponent("archive01.part")), Data("mine".utf8))
    }

    func testAFullDiskIsToldOnceUntilAFileGetsThrough() async throws {
        let rig = rig()
        rig.handler.storageProblem("no room")
        rig.handler.storageProblem("no room")
        _ = await waitUntil { rig.timeline.get("full-office-pc-0001") != nil }
        XCTAssertEqual(rig.timeline.entries.filter { $0.id == "full-office-pc-0001" }.count, 1)
    }

    func testNameHelpers() {
        XCTAssertEqual(ReceiveHandler.unique("a.txt") { $0 == "a.txt" || $0 == "a (2).txt" }, "a (3).txt")
        XCTAssertEqual(ReceiveHandler.unique("a") { $0 == "a" }, "a (2)")
    }
}

func waitUntil(timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return await condition()
}
#endif
