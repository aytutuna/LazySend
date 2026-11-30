#if os(iOS)
import Foundation
import LazyLinkFfi
import LazySendKit

/// Another phone as a guest of the phone under test, through the link core as the apps are: it pairs, sends, and takes what waits for it.
final class Guest: @unchecked Sendable {
    let id: String
    let hostId: String
    private let record: SendHostRecord

    private init(id: String, record: SendHostRecord) {
        self.id = id
        hostId = record.id
        self.record = record
    }

    /// Pairs by a link; the host's person is asked, and a no throws what the host said (`declined`).
    static func pair(link: String, id: String, name: String, platform: String = "android") async throws -> Guest {
        do {
            let record = try await sendPairWithLink(guest: SendGuestInfo(id: id, name: name, platform: platform, appVersion: "1.0"), link: link)
            return Guest(id: id, record: record)
        } catch let failure as SendFailure {
            throw failure.linkError
        }
    }

    func postNote(_ note: ItemRequest) async throws {
        let session = try SendSession(host: record, guestId: id)
        if note.kind == "link", let url = note.url {
            _ = try await session.sendLink(url: url, clip: note.clip == true)
        } else {
            _ = try await session.sendText(text: note.text ?? "", clip: note.clip == true)
        }
    }

    func postFile(name: String, content: Data, sourceId: String? = nil, modified: Date? = nil, clip: Bool = false) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lazysend-guest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(name)
        try content.write(to: file)
        let options = SendFileOptions(sourceId: sourceId, modifiedMs: modified.map { Int64($0.timeIntervalSince1970 * 1000) }, sendId: nil, clip: clip, mime: nil)
        _ = try await SendSession(host: record, guestId: id).sendFile(path: file.path, options: options, progress: nil)
    }

    func galleryMissing(_ ids: [String]) async throws -> [String] {
        try await SendSession(host: record, guestId: id).galleryMissing(ids: ids)
    }

    /// Takes everything that waits for this guest, downloading each file under `root`, and acknowledges it.
    func collect(into root: URL) async throws -> [SendCollectedItem] {
        let sink = Taken()
        let index = root.appendingPathComponent("index", isDirectory: true)
        let collector = try SendCollector(host: record, guestId: id, root: root.appendingPathComponent("files", isDirectory: true).path,
                                          indexDir: index.path, platform: LinkPlatform())
        while try await collector.collect(waitSeconds: 0, sink: sink) {}
        return sink.items
    }
}

private final class Taken: SendCollectSink, @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [SendCollectedItem] = []

    var items: [SendCollectedItem] {
        lock.lock()
        defer { lock.unlock() }
        return taken
    }

    func item(item: SendCollectedItem) {
        lock.lock()
        taken.append(item)
        lock.unlock()
    }

    func failed(id: String, reason: String) {}
}
#endif
