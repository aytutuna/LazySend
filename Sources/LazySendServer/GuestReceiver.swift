import Foundation
import LazyLinkFfi
import LazySendKit

/// Hears what one host has queued for this computer. The link core has put a file in `<receive folder>/<host name>/` (a gallery file in
/// `Gallery/YYYY-MM/` under it) before it tells of it, and acknowledges it after, so a receive folder that cannot be used leaves the item
/// queued on the host. Texts and links go into the received history under the item's own id, so a repeat is noticed.
final class GuestReceiver: SendCollectSink, @unchecked Sendable {
    static let staleAfter: TimeInterval = 24 * 3600

    private weak var guest: GuestService?
    private let hostId: String
    private let lock = NSLock()
    private var galleryItems = 0

    init(hostId: String, guest: GuestService) {
        self.hostId = hostId
        self.guest = guest
    }

    private var host: PairedPc? { guest?.hosts.get(hostId) }

    /// Whether a gallery file arrived in the ask that is running or ran last.
    var isReceivingGallery: Bool {
        lock.lock()
        defer { lock.unlock() }
        return galleryItems > 0
    }

    func startedAsking() {
        lock.lock()
        galleryItems = 0
        lock.unlock()
    }

    func item(item: SendCollectedItem) {
        guard let guest = guest, let host = host else { return }
        switch item.kind {
        case "text", "link":
            guard !guest.history.items.contains(where: { $0.id == item.id }) else { return }
            let link = item.kind == "link"
            let stored = guest.history.add(deviceId: host.id, deviceName: host.name, kind: item.kind, text: link ? nil : item.text,
                                           url: link ? item.url : nil, id: item.id, now: Date(), clip: item.clip ? true : nil)
            guest.onTextReceived?(stored)
        case "file":
            guard let path = item.path else { return }
            if item.sourceId != nil {
                lock.lock()
                galleryItems += 1
                lock.unlock()
            }
            LinkService.markAsDownloaded(URL(fileURLWithPath: path))
            guest.onFileReceived?(ReceivedFile(deviceId: host.id, deviceName: host.name, url: URL(fileURLWithPath: path),
                                               size: Int64(clamping: item.size), sourceId: item.sourceId, clip: item.clip))
        default:
            break
        }
    }

    func failed(id: String, reason: String) {
        guard let guest = guest, let host = host else { return }
        guest.onFailed?("An item from \(host.name) could not be received: \(reason)")
    }

    private func directory(named name: String?) -> URL? {
        guard let guest = guest, let name = name ?? host?.name else { return nil }
        return guest.settings.receiveRoot.appendingPathComponent(FileNames.clean(name, fallback: "Computer"), isDirectory: true)
    }

    private func partFiles(of name: String? = nil) -> [URL] {
        guard let directory = directory(named: name) else { return [] }
        // Gallery files are partly written under Gallery/YYYY-MM, so the walk goes down.
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "part" && isValidId($0.deletingPathExtension().lastPathComponent) }
    }

    /// The host was removed, so what it had begun is of no use. Another host, or a phone this computer hosts for, with the same name (the
    /// file system takes upper and lower case as one) files into the same folder and part files carry only the item's id, so while there is one
    /// the parts are left to the age sweep.
    func discardParts(of name: String, otherHosts: [PairedPc], hostedNames: [String] = []) {
        func folder(_ name: String) -> String { FileNames.clean(name, fallback: "Computer").lowercased() }
        let mine = folder(name)
        let shared = otherHosts.contains { $0.id != hostId && folder($0.name) == mine } || hostedNames.contains { folder($0) == mine }
        if shared { return }
        partFiles(of: name).forEach { try? FileManager.default.removeItem(at: $0) }
    }

    /// Parts nothing has touched for a day: the item they were for is gone from the host's queue.
    func removeStaleParts(now: Date = Date()) {
        for url in partFiles() {
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > GuestReceiver.staleAfter else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
