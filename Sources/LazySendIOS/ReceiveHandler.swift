#if os(iOS)
import Foundation
import LazyLinkFfi
import LazySendKit
import LazySendServer
import Photos
import UniformTypeIdentifiers

/// Hears what a computer sends and stores it in the app's Documents folder and the timeline. The link core writes a file into the staging
/// folder (`<staging>/<computer name>/`, a gallery file under `Gallery/YYYY-MM/`) and tells of it before it acknowledges it: the file is
/// moved to where the person finds it first, so what is acknowledged is saved. A file that cannot be moved stays in staging and is moved on
/// the next try. Files from the computer's photo library keep their `<computer name>/Gallery/YYYY-MM/` folders and show as one row for the
/// computer.
final class PlaceholderId: @unchecked Sendable {
    var id: String?
}

final class ReceiveHandler: SendCollectSink, @unchecked Sendable {
    private let pcId: String
    private let pcName: String
    private let timeline: Timeline
    private let folder: URL
    private let staging: URL
    private let notifier: Notifier
    private let defaults: UserDefaults
    private let saved: SavedAssets
    private let lock = NSLock()
    private var reportedFull = false
    private let onClip: (@Sendable (ClipContent) -> Void)?

    init(pcId: String, pcName: String, timeline: Timeline, folder: URL, staging: URL, notifier: Notifier, defaults: UserDefaults, saved: SavedAssets,
         onClip: (@Sendable (ClipContent) -> Void)? = nil) {
        self.pcId = pcId
        self.pcName = pcName
        self.timeline = timeline
        self.folder = folder
        self.staging = staging
        self.notifier = notifier
        self.defaults = defaults
        self.saved = saved
        self.onClip = onClip
    }

    private func entryId(_ id: String) -> String {
        "in-" + id
    }

    private var galleryRowId: String {
        "in-gallery-" + pcId
    }

    func item(item: SendCollectedItem) {
        switch item.kind {
        case "text", "link": receiveNote(item)
        case "file": receiveFile(item)
        default: break
        }
    }

    func failed(id: String, reason: String) {
        let entry = entryId(id)
        let name = pcName
        Task { @MainActor in
            if self.timeline.get(entry) == nil {
                self.timeline.add(TimelineEntry(id: entry, direction: .received, kind: .text, pcName: name, title: "", detail: reason, state: .failed))
            } else {
                self.timeline.update(entry) {
                    $0.state = .failed
                    $0.detail = reason
                }
            }
            self.timeline.save()
        }
    }

    // The core calls from its own threads and waits for the sink, so nothing here waits for the main thread: what needs the timeline is
    // handed to it, which also decides whether the item is new.
    private func receiveNote(_ item: SendCollectedItem) {
        let id = entryId(item.id)
        let link = item.kind == "link"
        let body = (link ? item.url : item.text) ?? ""
        guard !body.isEmpty else { return }
        let entry = TimelineEntry(id: id, direction: .received, kind: link ? .link : .text, pcName: pcName, title: body, state: .done,
                                  clip: item.clip ? true : nil)
        let name = pcName
        let notifier = self.notifier
        let onClip = self.onClip
        Task { @MainActor in
            guard self.timeline.get(id)?.state != .done else { return }
            self.timeline.add(entry)
            notifier.post(name, body)
            if item.clip, let content = ClipContent.of(kind: item.kind, text: item.text, url: item.url, file: nil) { onClip?(content) }
        }
    }

    private func receiveFile(_ item: SendCollectedItem) {
        guard let path = item.path else { return }
        guard let target = place(URL(fileURLWithPath: path), gallery: item.sourceId != nil) else { return }
        lock.lock()
        reportedFull = false
        lock.unlock()
        let mime = UTType(filenameExtension: target.pathExtension)?.preferredMIMEType
        if item.sourceId != nil {
            let taken = (try? target.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let row = galleryRowId
            let name = pcName
            let notifier = self.notifier
            Task { @MainActor in
                let first = self.timeline.get(row) == nil
                if first {
                    self.timeline.add(TimelineEntry(id: row, direction: .received, kind: .gallery, pcName: name,
                                                    title: String(localized: "Photos and videos"), state: .done))
                    notifier.post(name, String(localized: "Receiving photos and videos."))
                }
                self.timeline.update(row) {
                    $0.count += 1
                    $0.time = Date()
                }
                if (self.timeline.get(row)?.count ?? 0) % 20 == 0 { self.timeline.save() }
            }
            ReceiveHandler.saveToPhotos(target, mime: mime, taken: taken, defaults: defaults, saved: saved)
            return
        }
        let size = Int64(clamping: item.size)
        let entry = TimelineEntry(id: entryId(item.id), direction: .received, kind: .file, pcName: pcName, title: target.lastPathComponent, state: .done,
                                  bytes: size, totalBytes: size, fileName: target.lastPathComponent, mime: mime, clip: item.clip ? true : nil)
        Task { @MainActor in
            self.timeline.add(entry)
            self.timeline.save()
        }
        notifier.post(pcName, target.lastPathComponent)
        ReceiveHandler.saveToPhotos(target, mime: mime, defaults: defaults, saved: saved)
        if item.clip, let content = ClipContent.of(kind: "file", text: nil, url: nil, file: target) { onClip?(content) }
    }

    /// Moves a file the core has written into its place, under a name nothing has; nil when it could not be moved (it stays where it is).
    private func place(_ staged: URL, gallery: Bool) -> URL? {
        let fm = FileManager.default
        var directory = folder
        if gallery {
            // `<staging>/<computer>/Gallery/YYYY-MM/<name>` goes to the same place under the Documents folder.
            let root = staging.resolvingSymlinksInPath().pathComponents
            let parts = staged.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents
            guard parts.count > root.count, Array(parts.prefix(root.count)) == root else { return nil }
            for part in parts.dropFirst(root.count) { directory.appendPathComponent(part, isDirectory: true) }
        }
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let name = ReceiveHandler.unique(staged.lastPathComponent) { fm.fileExists(atPath: directory.appendingPathComponent($0).path) }
            let target = directory.appendingPathComponent(name)
            try fm.moveItem(at: staged, to: target)
            return target
        } catch {
            if (error as NSError).code == CocoaError.fileWriteOutOfSpace.rawValue { storageProblem(error.localizedDescription) }
            return nil
        }
    }

    /// Said once until a file gets through, as the item is asked for every few seconds.
    func storageProblem(_ reason: String) {
        lock.lock()
        let first = !reportedFull
        reportedFull = true
        lock.unlock()
        guard first else { return }
        let id = "full-" + pcId
        let name = pcName
        Task { @MainActor in
            self.timeline.add(TimelineEntry(id: id, direction: .received, kind: .text, pcName: name,
                                            title: String(localized: "This phone is out of storage"),
                                            detail: String(localized: "Files stay queued on \(name) until there is room."), state: .failed))
        }
    }

    // Files the core finished that could not be moved yet, and the part files it left: named by an item's id, which keeps them apart. All of this
    // computer's staging folder is walked, so a rename of the computer (the core files under its name) strands nothing.
    private func leftovers() -> (done: [URL], parts: [URL]) {
        let fm = FileManager.default
        var done: [URL] = []
        var parts: [URL] = []
        guard let walker = fm.enumerator(at: staging, includingPropertiesForKeys: [.isRegularFileKey]) else { return ([], []) }
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            if url.pathExtension == "part", isValidId(url.deletingPathExtension().lastPathComponent) {
                parts.append(url)
            } else {
                done.append(url)
            }
        }
        return (done, parts)
    }

    /// Files that were whole but could not be moved last time are moved now.
    func placeLeftovers() {
        for url in leftovers().done {
            let gallery = url.pathComponents.contains("Gallery")
            guard let target = place(url, gallery: gallery) else { continue }
            let mime = UTType(filenameExtension: target.pathExtension)?.preferredMIMEType
            if !gallery {
                let size = (try? target.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
                let entry = TimelineEntry(id: "in-left-" + UUID().uuidString, direction: .received, kind: .file, pcName: pcName, title: target.lastPathComponent,
                                          state: .done, bytes: size, totalBytes: size, fileName: target.lastPathComponent, mime: mime)
                Task { @MainActor in
                    self.timeline.add(entry)
                    self.timeline.save()
                }
                notifier.post(pcName, target.lastPathComponent)
            }
            ReceiveHandler.saveToPhotos(target, mime: mime, defaults: defaults, saved: saved)
        }
    }

    /// The computer was removed, so what it had begun is of no use. Only parts and folders with nothing in them go: a finished file that could
    /// not be placed (no room, say) stays in staging and is placed by a later launch.
    func discardParts() {
        leftovers().parts.forEach { try? FileManager.default.removeItem(at: $0) }
        removeEmptyFolders()
    }

    /// The folders under staging that hold nothing, deepest first, and staging itself when it is empty.
    func removeEmptyFolders() {
        let fm = FileManager.default
        let folders = (fm.enumerator(at: staging, includingPropertiesForKeys: [.isDirectoryKey])?.compactMap { $0 as? URL } ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .sorted { $0.pathComponents.count > $1.pathComponents.count }
        for folder in folders + [staging] where ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? ["x"]).isEmpty {
            try? fm.removeItem(at: folder)
        }
    }

    /// Parts nothing has touched for a day: the item they were for is gone from the computer's queue. Whole files left behind are moved.
    func removeStaleParts(now: Date = Date()) {
        placeLeftovers()
        for url in leftovers().parts {
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > 24 * 3600 else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func saveToPhotos(_ url: URL, mime: String?, taken: Date? = nil, defaults: UserDefaults, saved: SavedAssets) {
        guard defaults.bool(forKey: Keys.photos) else { return }
        let type = UTType(filenameExtension: url.pathExtension)
        let isVideo = mime?.hasPrefix("video/") == true || type?.conforms(to: .movie) == true
        let isImage = mime?.hasPrefix("image/") == true || type?.conforms(to: .image) == true
        guard isVideo || isImage else { return }
        // The id is kept only once the library has the asset, so a refused save is tried again by the gallery sync.
        let placeholder = PlaceholderId()
        PHPhotoLibrary.shared().performChanges({
            let request = isVideo ? PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                                  : PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
            if let taken = taken { request?.creationDate = taken }
            placeholder.id = request?.placeholderForCreatedAsset?.localIdentifier
        }, completionHandler: { done, _ in
            if done, let id = placeholder.id { saved.insert(id) }
        })
    }

    static func unique(_ name: String, taken: (String) -> Bool) -> String {
        if !taken(name) { return name }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            if !taken(candidate) { return candidate }
            n += 1
        }
    }
}
#endif
