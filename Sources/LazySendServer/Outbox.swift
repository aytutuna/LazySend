import Foundation
import LazyLinkFfi
import LazySendKit

/// Something this device wants a guest to have. A file stays where it is and is read when the guest downloads it.
public struct OutboxItem: Equatable, Identifiable, Sendable {
    public var id = ""
    public var deviceId = ""
    public var kind = ""
    public var text: String?
    public var url: String?
    public var path: String?
    public var name: String?
    public var size: Int64?
    public var mime: String?
    public var sourceId: String?
    public var taken: Date?
    public var clip: Bool?
    public var queued = Date()

    init() {}

    init(_ item: SendOutboxItem) {
        id = item.id
        deviceId = item.deviceId
        kind = item.kind
        text = item.text
        url = item.url
        path = item.path
        name = item.name
        size = item.size
        mime = item.mime
        sourceId = item.sourceId
        taken = item.takenMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        clip = item.clip ? true : nil
        queued = Date(timeIntervalSince1970: Double(item.queuedMs) / 1000)
    }
}

public enum OutboxError: Error, Equatable {
    case badText
    case badLink
    case tooMany
}

/// What waits for each guest to pick it up, kept by the Rust link core, which also serves it. An item stays until the guest
/// acknowledges it. The core does not say when that happens, so `poll` finds the items that left the queue; the link service
/// polls while the server runs. Safe to use from any thread.
public final class Outbox: @unchecked Sendable {
    var host: SendHost!
    let scopes: FileScopes
    private let lock = NSLock()
    // The items queued here that no guest has acknowledged, as far as `poll` has seen. An item a guest has taken but `poll` has not found yet
    // still counts as waiting.
    private var known: [String: OutboxItem] = [:]

    public var onChange: (() -> Void)?
    /// An item a guest acknowledged, after it left the queue.
    public var onAcknowledged: ((OutboxItem) -> Void)?

    init(scopes: FileScopes) {
        self.scopes = scopes
    }

    /// The core is open: what it still holds from an earlier run is known, and the files of the Mac's queued items can be read again.
    func attach(_ opened: SendHost) {
        host = opened
        let items = all
        lock.lock()
        for item in items { known[item.id] = item }
        lock.unlock()
        // A queued file that cannot be opened again (it moved, or its bookmark no longer resolves) is taken back out: the guest would
        // be told of a file that cannot be read.
        for id in scopes.reopen(items) {
            guard let item = items.first(where: { $0.id == id }) else { continue }
            _ = opened.withdraw(deviceId: item.deviceId, id: id)
            scopes.release(id)
            lock.lock()
            known[id] = nil
            lock.unlock()
        }
    }

    public var all: [OutboxItem] {
        host.devices().flatMap { host.pending(deviceId: $0.id).map(OutboxItem.init) }
    }

    public func pending(_ deviceId: String) -> [OutboxItem] {
        host.pending(deviceId: deviceId).map(OutboxItem.init)
    }

    public func find(_ deviceId: String, _ id: String) -> OutboxItem? {
        host.findPending(deviceId: deviceId, id: id).map(OutboxItem.init)
    }

    @discardableResult
    public func queueText(_ deviceId: String, _ text: String, clip: Bool? = nil) throws -> OutboxItem {
        try queued(deviceId, kind: "text", error: .badText) { try host.queueText(deviceId: deviceId, text: text, clip: clip == true) }
    }

    @discardableResult
    public func queueLink(_ deviceId: String, _ link: String, clip: Bool? = nil) throws -> OutboxItem {
        try queued(deviceId, kind: "link", error: .badLink) { try host.queueLink(deviceId: deviceId, url: link, clip: clip == true) }
    }

    /// Queues the files that can be, and returns those; the rest did not fit or are not there. `bookmark` opens a file again after a restart,
    /// where the sandbox has forgotten its path.
    @discardableResult
    public func queueFiles(_ deviceId: String, _ files: [(url: URL, bookmark: Data?, mime: String?)], clip: Bool? = nil) -> [OutboxItem] {
        var queued: [OutboxItem] = []
        for file in files {
            guard Outbox.isFile(file.url) else { continue }
            scopes.open(file.url)
            // The bookmark is kept before the file is queued, so a stop between the two leaves one the next start can find by the path.
            scopes.stage(file.url, bookmark: file.bookmark)
            guard let item = try? self.queued(deviceId, kind: "file", error: .badLink, { try host.queueFile(deviceId: deviceId, path: file.url.path, mime: file.mime, sourceId: nil, takenMs: nil, clip: clip == true) }) else {
                scopes.close(file.url)
                scopes.unstage(file.url)
                break
            }
            scopes.hold(item.id, url: file.url, bookmark: file.bookmark)
            queued.append(item)
        }
        return queued
    }

    @discardableResult
    public func queueGalleryFile(_ deviceId: String, url: URL, mime: String?, sourceId: String, taken: Date?) throws -> OutboxItem? {
        guard GalleryIndex.isValidSourceId(sourceId), Outbox.isFile(url) else { return nil }
        let ms = taken.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        var known = OutboxItem()
        known.path = url.path
        known.name = url.lastPathComponent
        known.mime = mime
        known.sourceId = sourceId
        known.taken = taken
        return try queued(deviceId, kind: "file", error: .badLink, known: known) {
            try host.queueFile(deviceId: deviceId, path: url.path, mime: mime, sourceId: sourceId, takenMs: ms, clip: false)
        }
    }

    /// Takes an item back out of the queue; whether it was still there.
    @discardableResult
    public func acknowledge(_ deviceId: String, _ id: String) -> Bool {
        let removed = host.withdraw(deviceId: deviceId, id: id)
        guard removed else { return false }
        forget(id)
        onChange?()
        return true
    }

    /// Takes the gallery items back out for the guest, without acknowledging them.
    @discardableResult
    public func removeGalleryItems(_ deviceId: String) -> [OutboxItem] {
        let gone = pending(deviceId).filter { $0.sourceId != nil && host.withdraw(deviceId: deviceId, id: $0.id) }
        gone.forEach { forget($0.id) }
        if !gone.isEmpty { onChange?() }
        return gone
    }

    /// Drops everything waiting for the guest (it was removed).
    public func clear(_ deviceId: String) {
        let gone = pending(deviceId).filter { host.withdraw(deviceId: deviceId, id: $0.id) }
        gone.forEach { forget($0.id) }
        if !gone.isEmpty { onChange?() }
    }

    /// Whether items of the gallery for this guest are still counted as waiting by the last look, though the core may have let them go:
    /// their copies are removed when `poll` finds them gone, so a feed is not finished before that.
    public func hasUnsettledGalleryItems(_ deviceId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return known.values.contains { $0.deviceId == deviceId && $0.sourceId != nil }
    }

    /// Finds the items a guest has acknowledged since the last look: they are gone from the queue.
    public func poll() {
        let now = all
        let ids = Set(now.map(\.id))
        lock.lock()
        let gone = known.values.filter { !ids.contains($0.id) }
        for item in gone { known[item.id] = nil }
        for item in now where known[item.id] == nil { known[item.id] = item }
        lock.unlock()
        guard !gone.isEmpty else { return }
        for item in gone {
            scopes.release(item.id)
            onAcknowledged?(item)
        }
        scopes.keep(ids)
        onChange?()
    }

    private func forget(_ id: String) {
        lock.lock()
        known[id] = nil
        lock.unlock()
        scopes.release(id)
    }

    // `known` is what the app knows of the item already: a guest quick enough to take it before it is looked up leaves nothing else to go by.
    private func queued(_ deviceId: String, kind: String, error: OutboxError, known fallback: OutboxItem = OutboxItem(), _ make: () throws -> String) throws -> OutboxItem {
        let id: String
        do {
            id = try make()
        } catch SendFailure.Invalid(let reason) {
            throw reason == "Full" ? OutboxError.tooMany : error
        }
        // A guest that is quick may have taken it already; it was queued all the same, and the next poll finds it gone.
        var item = find(deviceId, id) ?? fallback
        if item.id.isEmpty {
            item.id = id
            item.deviceId = deviceId
            item.kind = kind
        }
        lock.lock()
        known[id] = item
        lock.unlock()
        onChange?()
        return item
    }

    private static func isFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// The container of an app can move between launches, so the copies of files that wait in the queue are found again by their last two
    /// path components under `copies`; an item whose copy is not there is left as it is.
    static func relocate(in rust: URL, copies: URL) {
        let file = rust.appendingPathComponent("outbox.json")
        guard let data = try? Data(contentsOf: file), var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var items = root["items"] as? [[String: Any]] else { return }
        var changed = false
        for index in items.indices {
            guard let path = items[index]["path"] as? String else { continue }
            let url = URL(fileURLWithPath: path)
            let moved = copies.appendingPathComponent(url.deletingLastPathComponent().lastPathComponent, isDirectory: true)
                .appendingPathComponent(url.lastPathComponent)
            if moved.path != path, FileManager.default.fileExists(atPath: moved.path), !FileManager.default.fileExists(atPath: path) {
                items[index]["path"] = moved.path
                changed = true
            }
        }
        guard changed else { return }
        root["items"] = items
        guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return }
        let temp = rust.appendingPathComponent("outbox.json.tmp")
        try? out.write(to: temp)
        _ = try? FileManager.default.replaceItemAt(file, withItemAt: temp)
    }
}

/// Keeps the Mac's access to the files that wait in the queue, which stay where they are: one access per queued item, held until the item
/// leaves the queue, so a download that resumes does not open the file again. The bookmark of each is kept in `bookmarks.json` to open
/// the file again after a restart. Does nothing on the iPhone, whose queued files are copies in the app's own folder.
final class FileScopes: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    private var bookmarks: [String: String]
    private var held: [String: URL] = [:]
    private var opened: [String: Int] = [:]

    init(file: URL) {
        self.file = file
        bookmarks = ((try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }) ?? [:]
    }

    /// Starts access to a file picked just now, until `hold` takes it over or `close` gives it up.
    func open(_ url: URL) {
#if os(macOS)
        if url.startAccessingSecurityScopedResource() {
            lock.lock()
            opened[url.path, default: 0] += 1
            lock.unlock()
        }
#endif
    }

    func close(_ url: URL) {
#if os(macOS)
        lock.lock()
        let count = opened[url.path] ?? 0
        opened[url.path] = count > 1 ? count - 1 : nil
        lock.unlock()
        if count > 0 { url.stopAccessingSecurityScopedResource() }
#endif
    }

    func stage(_ url: URL, bookmark: Data?) {
#if os(macOS)
        guard let bookmark = bookmark else { return }
        lock.lock()
        bookmarks["path:" + url.path] = bookmark.base64EncodedString()
        let kept = bookmarks
        lock.unlock()
        save(kept)
#endif
    }

    func unstage(_ url: URL) {
#if os(macOS)
        lock.lock()
        let had = bookmarks.removeValue(forKey: "path:" + url.path) != nil
        let kept = bookmarks
        lock.unlock()
        if had { save(kept) }
#endif
    }

    func hold(_ id: String, url: URL, bookmark: Data?) {
#if os(macOS)
        lock.lock()
        let count = opened[url.path] ?? 0
        opened[url.path] = count > 1 ? count - 1 : nil
        if count > 0 { held[id] = url }
        if let staged = bookmarks.removeValue(forKey: "path:" + url.path) { bookmarks[id] = staged }
        let kept = bookmarks
        lock.unlock()
        save(kept)
#endif
    }

    /// The files of the items that are queued from an earlier run. Returns the items whose file cannot be read now: it moved, or the bookmark
    /// no longer resolves. A bookmark that went stale is made again from the file it found.
    func reopen(_ items: [OutboxItem]) -> [String] {
#if os(macOS)
        lock.lock()
        defer { lock.unlock() }
        var lost: [String] = []
        var changed = false
        // Only a file has anything to open again; a text or a link waits in the core's own state.
        for item in items where held[item.id] == nil && item.kind == "file" {
            if let path = item.path, FileManager.default.isReadableFile(atPath: path) { continue }
            let text = bookmarks[item.id] ?? item.path.flatMap { bookmarks["path:" + $0] }
            guard let text = text, let data = Data(base64Encoded: text) else {
                lost.append(item.id)
                continue
            }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale),
                  url.startAccessingSecurityScopedResource() else {
                lost.append(item.id)
                continue
            }
            // The core reads the path it was given, so a file that moved cannot be served.
            if let path = item.path, url.path != path, !FileManager.default.isReadableFile(atPath: path) {
                url.stopAccessingSecurityScopedResource()
                lost.append(item.id)
                continue
            }
            if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                bookmarks[item.id] = fresh.base64EncodedString()
                changed = true
            }
            held[item.id] = url
        }
        let kept = bookmarks
        if changed || !lost.isEmpty { save(kept) }
        return lost
#else
        return []
#endif
    }

    func release(_ id: String) {
#if os(macOS)
        lock.lock()
        let url = held.removeValue(forKey: id)
        let had = bookmarks.removeValue(forKey: id) != nil
        let kept = bookmarks
        lock.unlock()
        url?.stopAccessingSecurityScopedResource()
        if had { save(kept) }
#endif
    }

    /// Lets go of the files of items that are no longer queued.
    func keep(_ ids: Set<String>) {
#if os(macOS)
        lock.lock()
        let gone = held.keys.filter { !ids.contains($0) }
        lock.unlock()
        gone.forEach(release)
#endif
    }

    private func save(_ kept: [String: String]) {
        if kept.isEmpty {
            try? FileManager.default.removeItem(at: file)
        } else if let data = try? JSONEncoder().encode(kept) {
            try? data.write(to: file, options: .atomic)
        }
    }
}
