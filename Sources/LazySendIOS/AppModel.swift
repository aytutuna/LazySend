#if os(iOS)
import BackgroundTasks
import Foundation
import LazySendKit
import LazySendScan
import LazySendServer
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private final class ProgressWire: @unchecked Sendable {
    private let lock = NSLock()
    private var acked: Int64 = 0
    private var inflight: Int64 = 0
    private var last = Date.distantPast

    func acknowledged(_ offset: Int64) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        acked = offset
        inflight = 0
        return due()
    }

    func sent(_ bytes: Int64) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        inflight = bytes
        return due()
    }

    // At most four reports a second.
    private func due() -> Int64? {
        let now = Date()
        if now.timeIntervalSince(last) < 0.25 { return nil }
        last = now
        return acked + inflight
    }
}

private struct Job {
    let entryId: String
    let work: @MainActor () async -> Void
}

enum Sent {
    case done
    /// Not delivered and worth another try later.
    case waiting
    case failed
}

/// Why the photo library may not give the gallery sync everything.
enum PhotoNotice: Equatable {
    case limited
    case denied
}

@MainActor
final class AppModel: ObservableObject {
    let env: AppEnvironment
    let store: PcStore
    let connector: PcConnector
    let link: GuestLink
    let timeline: Timeline
    let queue: ShareQueue
    let host: HostModel

    @Published private(set) var pcs: [PairedPc] = []
    @Published private(set) var phones: [PairedDevice] = []
    @Published private(set) var selectedId: String?
    @Published var notice: String?
    @Published private(set) var links: [String: LinkKind] = [:]
    @Published private(set) var savesToPhotos: Bool
    @Published private(set) var savesCameraToPhotos: Bool
    /// Photos add access was refused when "Save camera photos to Photos" was turned on.
    @Published private(set) var cameraPhotosDenied = false
    @Published private(set) var photoFormat = PhotoFormat.jpeg
    /// The filter new pages of a scan get, and whether the camera takes a page by itself once it holds still.
    @Published private(set) var scanFilter = CaptureFilter.enhanced
    @Published private(set) var scanAuto = true
    @Published private(set) var photoNotice: PhotoNotice?
    @Published private(set) var galleryRunning = false
    @Published private(set) var feeds: [String: GalleryFeedProgress] = [:]
    /// The banner for what was just put on the pasteboard, "Copied from <device>".
    @Published private(set) var copied: String?

    /// The pairing of a computer that is under way, kept here so it survives the Pair screen being built again.
    lazy var pairing = PairModel(app: self)

    private var galleryTask: Task<Void, Never>?
    private var galleryRun = 0
    private var gallerySaved = 0
    private var watchers: [String: Task<Void, Never>] = [:]
    private var collectors: [String: (PcCollector, ReceiveHandler)] = [:]
    private var jobs: [Job] = []
    private var pump: Task<Void, Never>?
    private var alongside: [String: Task<Void, Never>] = [:]
    private var current: String?
    private var currentTask: Task<Void, Never>?
    private var queued: Set<String> = []
    private var resuming: Set<String> = []
    private var held: Set<String> = []
    private var grace = UIBackgroundTaskIdentifier.invalid
    private var copiedBanner: Task<Void, Never>?
    private let saved: SavedAssets
    private let gallery: GalleryIndex

    init(env: AppEnvironment) {
        self.env = env
        let store = PcStore(file: env.folder.appendingPathComponent("pcs.json"), secrets: env.secrets)
        let timeline = Timeline(file: env.support.appendingPathComponent("timeline.json"))
        let saved = SavedAssets(file: env.support.appendingPathComponent("saved-assets.json"))
        self.store = store
        self.timeline = timeline
        self.saved = saved
        gallery = GalleryIndex(directory: env.support.appendingPathComponent("guest-index", isDirectory: true))
        connector = PcConnector(store: store, discovery: env.discovery)
        link = GuestLink(store: store, connector: connector)
        queue = ShareQueue(root: env.folder)
        host = HostModel(env: env, phoneId: { store.phoneId }, timeline: timeline, saved: saved)
        savesToPhotos = env.defaults.bool(forKey: Keys.photos)
        savesCameraToPhotos = env.defaults.bool(forKey: Keys.cameraPhotos)
        photoFormat = env.defaults.string(forKey: Keys.photoFormat).flatMap(PhotoFormat.init(rawValue:)) ?? .jpeg
        scanFilter = env.defaults.string(forKey: Keys.scanFilter).flatMap(CaptureFilter.init(rawValue:)) ?? .enhanced
        scanAuto = env.defaults.object(forKey: Keys.scanAuto) as? Bool ?? true
        host.onDevicesChanged = { [weak self] in self?.refreshPcs() }
        host.$feeds.assign(to: &$feeds)
        host.onPhotosDenied = { [weak self] in self?.photoNotice = .denied }
        host.onReady = { [weak self] in self?.drainShareQueue() }
        host.onClip = { [weak self] content, name in self?.clipped(content, from: name) }
        if env.demo { seedDemo() }
        removeStrayCopies()
        removeOldParts()
        sweepIncoming()
        refreshPcs()
    }

    // Where a file being sent is kept until it is delivered. Application Support, not tmp, which the system may empty.
    private var outgoing: URL {
        env.support.appendingPathComponent("Outgoing", isDirectory: true)
    }

    /// The Swift link kept half-received files in Documents as `<name>.part` (and `<id>.part` under a computer's folder). The core receives into
    /// its own staging folder and asks the computer again, so these are of no use and can be large: they go once, and their rows say so.
    func removeOldParts() {
        guard !env.defaults.bool(forKey: Keys.sweptOldParts) else { return }
        let fm = FileManager.default
        // Main's partial files: `<name>.part` in the Documents folder, which a row of a file still coming in names exactly, and `<id>.part` in the
        // folder of a computer this phone is paired with. Nothing else is touched: not a finished file, not a folder of the person's own, and not a
        // part of a phone this one hosts for, whose record (old or moved) is still kept.
        let hosting = ["incoming", "rust/incoming"].flatMap {
            (try? fm.contentsOfDirectory(atPath: env.folder.appendingPathComponent("Host/" + $0).path)) ?? []
        }.map { ($0 as NSString).deletingPathExtension }
        let inProgress = Set(timeline.entries.filter { $0.direction == .received && $0.state != .done && $0.state != .failed }.compactMap(\.fileName))
        for url in (try? fm.contentsOfDirectory(at: env.documents, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "part" {
            if inProgress.contains(url.lastPathComponent) { try? fm.removeItem(at: url) }
        }
        for pc in store.pcs {
            let folder = env.documents.appendingPathComponent(FileNames.clean(pc.name, fallback: "Computer"), isDirectory: true)
            for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "part" {
                let id = url.deletingPathExtension().lastPathComponent
                if isValidId(id) && !hosting.contains(id) { try? fm.removeItem(at: url) }
            }
        }
        for entry in timeline.entries where entry.direction == .received && entry.fileName?.hasSuffix(".part") == true
            && (entry.state == .paused || entry.state == .active) {
            timeline.update(entry.id) {
                $0.state = .failed
                $0.detail = String(localized: "Not finished before the update. It is received again.")
                $0.fileName = nil
            }
        }
        timeline.save()
        env.defaults.set(true, forKey: Keys.sweptOldParts)
    }

    private func removeStrayCopies() {
        let fm = FileManager.default
        let wanted = Set(timeline.entries.filter { $0.state != .done }.compactMap(\.localFile).map { ($0 as NSString).deletingLastPathComponent })
        let folders = (try? fm.contentsOfDirectory(at: outgoing, includingPropertiesForKeys: nil)) ?? []
        for folder in folders where !wanted.contains(folder.lastPathComponent) {
            try? fm.removeItem(at: folder)
        }
    }

    var selected: PairedPc? {
        pcs.first { $0.id == selectedId }
    }

    func documentURL(_ name: String) -> URL {
        env.documents.appendingPathComponent(name)
    }

    /// Who a send can go to: the computers this phone is a guest of, then the phones that are its guests. A phone's id
    /// starts with `HostedPhones.prefix`, so a device that is both has two entries.
    struct Target: Identifiable, Equatable {
        var id: String
        var name: String
        var phone: Bool
    }

    var targets: [Target] {
        pcs.map { Target(id: $0.id, name: $0.name, phone: false) }
            + phones.map { Target(id: HostedPhones.target($0.id), name: $0.name, phone: true) }
    }

    var selectedTarget: Target? {
        targets.first { $0.id == selectedId }
    }

    func refreshPcs() {
        pcs = store.pcs
        phones = host.devices
        let saved = selectedId ?? env.defaults.string(forKey: Keys.selected)
        selectedId = targets.contains { $0.id == saved } ? saved : targets.first?.id
    }

    func remove(phone: PairedDevice) {
        host.remove(phone.id)
    }

    func select(_ id: String) {
        selectedId = id
        env.defaults.set(id, forKey: Keys.selected)
    }

    func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            host.sceneChanged(active: true)
            start()
        case .background:
            host.sceneChanged(active: false)
            stopWatching()
            scheduleCheck()
        default:
            break
        }
    }

    func start() {
        refreshPcs()
        for pc in pcs where watchers[pc.id] == nil {
            let id = pc.id
            watchers[id] = Task { await self.watch(id) }
        }
        drainShareQueue()
        resumeSends()
        resumeGallery()
    }

    func stopWatching() {
        for task in watchers.values { task.cancel() }
        watchers = [:]
    }

    private func watch(_ id: String) async {
        while !Task.isCancelled {
            let reached: Reached?
            do {
                reached = try await connector.awaitReachable(id)
            } catch {
                return
            }
            guard let reached = reached else {
                lostPc(id)
                return
            }
            links[id] = reached.link
            guard let (collector, handler) = outboxCollector(for: id) else { return }
            do {
                while true {
                    // Files the core finished that could not be moved yet go first.
                    handler.removeStaleParts()
                    _ = try await collector.collect(wait: LinkProtocol.maxOutboxWait, sink: handler)
                }
            } catch is CancellationError {
                return
            } catch {
                if let failure = error as? LinkError {
                    if failure.status == 401 {
                        lostPc(id)
                        return
                    }
                    if failure.code == "diskFull" || failure.code == "folderUnusable" { handler.storageProblem(failure.localizedDescription) }
                }
                links[id] = nil
                try? await Task.sleep(nanoseconds: UInt64(Double.random(in: 2...5) * 1_000_000_000))
            }
        }
    }

    private func receiveHandler(for pc: PairedPc) -> ReceiveHandler {
        let name = pc.name
        // One folder per computer, by its id, so two computers with the same name never share one.
        let hostStaging = staging.appendingPathComponent(pc.id, isDirectory: true)
        try? FileManager.default.createDirectory(at: hostStaging, withIntermediateDirectories: true)
        // What waits here is only on its way to Documents: a backup leaves it out.
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var root = staging
        try? root.setResourceValues(excluded)
        return ReceiveHandler(pcId: pc.id, pcName: pc.name, timeline: timeline, folder: env.documents, staging: hostStaging, notifier: env.notifier,
                              defaults: env.defaults, saved: saved, onClip: { [weak self] content in self?.clipped(content, from: name) })
    }

    private func outboxCollector(for id: String) -> (PcCollector, ReceiveHandler)? {
        if let existing = collectors[id], existing.0.isCurrent { return existing }
        guard let pc = store.get(id) else { return nil }
        let handler = receiveHandler(for: pc)
        guard let made = try? PcCollector(pc: pc, store: store, root: staging.appendingPathComponent(pc.id, isDirectory: true), indexDirectory: gallery.directory,
                                          platform: LinkPlatform()) else { return nil }
        collectors[id] = (made, handler)
        return (made, handler)
    }

    // Where the link core writes what a computer sends, until the file is moved to Documents (or the library) and acknowledged.
    private var staging: URL {
        env.support.appendingPathComponent("Incoming", isDirectory: true)
    }

    // The pasteboard is written at once, also while the app is in the background, and off the main actor, since reading a big
    // file takes a while; the banner only matters in front.
    nonisolated func clipped(_ content: ClipContent, from name: String) {
        Task.detached { content.write() }
        Task { @MainActor in
            self.copied = String(localized: "Copied from \(name)")
            self.copiedBanner?.cancel()
            self.copiedBanner = Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled { self.copied = nil }
            }
        }
    }

    /// The computer no longer knows this phone, so the pairing is dropped here too.
    private func lostPc(_ id: String) {
        guard let pc = store.get(id) else { return }
        forgetGallery(of: pc)
        store.remove(id)
        collectors[id] = nil
        links[id] = nil
        timeline.add(TimelineEntry(id: "notice-" + UUID().uuidString, direction: .received, kind: .text, pcName: pc.name,
                                   title: String(localized: "\(pc.name) no longer knows this phone. It was removed here."), state: .done))
        refreshPcs()
    }

    func pair(_ code: PairingCode) async throws -> PairedPc {
        if env.pairDelay > 0 { try await Task.sleep(nanoseconds: UInt64(env.pairDelay * 1_000_000_000)) }
        let pc = try await Pairing.pair(code, phoneName: env.phoneName, appVersion: env.appVersion,
                                        platform: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "ios", store: store)
        refreshPcs()
        select(pc.id)
        env.notifier.ask()
        start()
        return pc
    }

    func remove(_ pc: PairedPc) async {
        watchers[pc.id]?.cancel()
        watchers[pc.id] = nil
        await link.forget(pc)
        forgetGallery(of: pc)
        store.remove(pc.id)
        collectors[pc.id] = nil
        links[pc.id] = nil
        refreshPcs()
    }

    private func forgetGallery(of pc: PairedPc) {
        gallery.clear(pc.id)
        // What the computer's files already acknowledged but not yet in place are placed first; what it had begun is of no use, and its folder goes.
        let handler = collectors[pc.id]?.1 ?? receiveHandler(for: pc)
        handler.placeLeftovers()
        handler.discardParts()
    }

    /// What computers removed earlier left in staging: files already acknowledged that could not be placed then (no room, say) are placed now,
    /// what they had begun goes, and their folder goes once it is empty. Paired computers are looked after by their own watch.
    func sweepIncoming() {
        let fm = FileManager.default
        let paired = Set(store.pcs.map(\.id))
        for folder in (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? [] where !paired.contains(folder.lastPathComponent) {
            let name = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).first ?? "Computer"
            let gone = PairedPc(id: folder.lastPathComponent, name: name, fingerprint: "", addresses: [], port: 0)
            let handler = receiveHandler(for: gone)
            handler.placeLeftovers()
            handler.discardParts()
        }
    }

    func setSavesToPhotos(_ on: Bool) {
        guard on else {
            savesToPhotos = false
            env.defaults.set(false, forKey: Keys.photos)
            return
        }
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            let allowed = status == .authorized || status == .limited
            self.savesToPhotos = allowed
            self.env.defaults.set(allowed, forKey: Keys.photos)
        }
    }

    func setPhotoFormat(_ format: PhotoFormat) {
        photoFormat = format
        env.defaults.set(format.rawValue, forKey: Keys.photoFormat)
    }

    func setScanFilter(_ filter: CaptureFilter) {
        scanFilter = filter
        env.defaults.set(filter.rawValue, forKey: Keys.scanFilter)
    }

    func setScanAuto(_ on: Bool) {
        scanAuto = on
        env.defaults.set(on, forKey: Keys.scanAuto)
    }

    /// A photo picked from the Photos item goes in the chosen format; videos, RAW, animated pictures and other files are left as they are.
    /// Each is sent as soon as it is ready.
    func sendPhoto(_ url: URL, to target: Target) async {
        let format = photoFormat
        let prepared = await Task.detached { PhotoFormatting.prepare(url, as: format) }.value
        sendFiles([prepared], to: target)
    }

    func setSavesCameraToPhotos(_ on: Bool) {
        guard on else {
            savesCameraToPhotos = false
            cameraPhotosDenied = false
            env.defaults.set(false, forKey: Keys.cameraPhotos)
            return
        }
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            let allowed = status == .authorized || status == .limited
            self.savesCameraToPhotos = allowed
            self.cameraPhotosDenied = !allowed
            self.env.defaults.set(allowed, forKey: Keys.cameraPhotos)
        }
    }

    /// A photo from the camera goes as a file named by its time in the chosen format (`ext`), to be put on the clipboard there. Returns the file name,
    /// which carries the milliseconds when another send already has the plain one, so the row can be found by it.
    /// Throws when the file cannot be written or the device is gone, so the caller can say so.
    func sendCameraPhoto(_ photo: Data, ext: String = "jpg", to target: Target) async throws -> String {
        let name = try await sendMade({ try photo.write(to: $0) }, named: { ClipName.photo(milliseconds: $0, ext: ext) }, clip: true, to: target)
        if savesCameraToPhotos { addToPhotos(photo) }
        return name
    }

    /// A scan goes to `target` as one file named by its time: a page as the image it is, to be put on the clipboard there like a
    /// camera photo, two or more as one PDF. Returns the file name, as `sendCameraPhoto` does. Scans are not saved to Photos.
    func sendScan(_ pages: [ScanPage], to target: Target) async throws -> String {
        guard let first = pages.first else { throw CancellationError() }
        if pages.count == 1 {
            return try await sendMade({ try first.jpeg.write(to: $0) }, named: { ClipName.scan(milliseconds: $0, ext: "jpg") }, clip: true, to: target)
        }
        // The PDF is written to its file a page at a time, so a long scan is not built in memory as well.
        return try await sendMade({ url in try ScanPdf.write(count: pages.count, to: url) { pages[$0] } },
                                  named: { ClipName.scan(milliseconds: $0, ext: "pdf") }, clip: nil, to: target)
    }

    private func sendMade(_ write: @escaping @Sendable (URL) throws -> Void, named: (Bool) -> String, clip: Bool?, to target: Target) async throws -> String {
        let plain = named(false)
        let name = timeline.entries.contains { $0.direction == .sent && $0.title == plain } ? named(true) : plain
        if let pc = pcs.first(where: { $0.id == target.id }), HostedPhones.id(ofTarget: target.id) == nil {
            try await keep(write, named: name, clip: clip, for: pc)
            return name
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lazysend-photo-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        do {
            try await Task.detached { try write(file) }.value
            guard let phone = HostedPhones.id(ofTarget: target.id) else { throw HostSendError.notPaired }
            try await host.sendFiles([file], to: phone, clip: clip)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return name
    }

    // The shot or the scan goes straight into the folder a send keeps its copy in, and its row is saved with it, before the
    // caller lets go of the pages or the shutter: waiting behind a long upload in a temporary folder the system may empty is how it was lost.
    private func keep(_ write: @escaping @Sendable (URL) throws -> Void, named name: String, clip: Bool?, for pc: PairedPc) async throws {
        let id = "out-" + UUID().uuidString
        let folder = outgoing.appendingPathComponent(id, isDirectory: true)
        let file = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await Task.detached { try write(file) }.value
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        drainShareQueue()
        timeline.add(TimelineEntry(id: id, direction: .sent, kind: .file, pcName: pc.name, title: name, pcId: pc.id, localFile: id + "/" + name,
                                   sendId: newSendId(), clip: clip))
        start(id, clip: clip) { await self.sendStaged(file, to: pc, entryId: id, resumeItemId: nil, clip: clip, at: Date()) }
    }

    // The library's id is kept so the gallery sync does not send the photo again.
    private func addToPhotos(_ photo: Data) {
        let saved = self.saved
        let placeholder = PlaceholderId()
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, data: photo, options: nil)
            placeholder.id = request.placeholderForCreatedAsset?.localIdentifier
        }, completionHandler: { done, _ in
            if done, let id = placeholder.id { saved.insert(id) }
        })
    }

    func sendNote(_ text: String, to pc: PairedPc, clip: Bool? = nil, at: Date = Date()) throws {
        var request = try ItemRequest.note(text, clip: clip)
        request.sendId = newSendId()
        drainShareQueue()
        let id = "out-" + UUID().uuidString
        timeline.add(TimelineEntry(id: id, direction: .sent, kind: request.kind == "link" ? .link : .text, pcName: pc.name,
                                   title: request.url ?? request.text ?? "", pcId: pc.id, sendId: request.sendId, clip: clip))
        start(id, clip: clip) { _ = await self.post(request, to: pc, entryId: id, at: at) }
    }

    /// `scoped` is for URLs from the document picker, which are copied first; picked photos are temp files already.
    func sendFiles(_ urls: [URL], to pc: PairedPc, scoped: Bool = false, clip: Bool? = nil, at: Date = Date()) {
        drainShareQueue()
        for url in urls {
            let id = "out-" + UUID().uuidString
            timeline.add(TimelineEntry(id: id, direction: .sent, kind: .file, pcName: pc.name, title: url.lastPathComponent, pcId: pc.id,
                                       sendId: newSendId(), clip: clip))
            start(id, clip: clip) { await self.deliverFile(url, scoped: scoped, to: pc, entryId: id, at: at) }
        }
    }

    func sendNote(_ text: String, to target: Target, clip: Bool? = nil) throws {
        if let phone = HostedPhones.id(ofTarget: target.id) {
            try host.sendNote(text, to: phone, clip: clip)
        } else if let pc = pcs.first(where: { $0.id == target.id }) {
            try sendNote(text, to: pc, clip: clip)
        }
    }

    func sendFiles(_ urls: [URL], to target: Target, scoped: Bool = false, clip: Bool? = nil) {
        notice = nil
        if let phone = HostedPhones.id(ofTarget: target.id) {
            Task {
                do {
                    try await host.sendFiles(urls, to: phone, scoped: scoped, clip: clip)
                } catch {
                    notice = error.localizedDescription
                }
            }
        } else if let pc = pcs.first(where: { $0.id == target.id }) {
            sendFiles(urls, to: pc, scoped: scoped, clip: clip)
        }
    }

    func resumeSend(_ entryId: String) {
        held.remove(entryId)
        guard let entry = timeline.get(entryId), entry.direction == .sent, !resuming.contains(entryId),
              entry.state == .paused || entry.state == .failed else { return }
        if entry.kind == .text || entry.kind == .link { return resumeNote(entry) }
        guard entry.kind == .file, let local = entry.localFile else { return }
        let file = outgoing.appendingPathComponent(local)
        guard FileManager.default.fileExists(atPath: file.path) else {
            discardStaged(entryId)
            finish(entryId, .failed, String(localized: "The file is no longer available."))
            return
        }
        guard let pc = entry.pcId.flatMap({ store.get($0) }) else {
            discardStaged(entryId)
            finish(entryId, .failed, String(localized: "\(entry.pcName) was removed."))
            return
        }
        resuming.insert(entryId)
        timeline.update(entryId) {
            $0.state = .active
            $0.detail = ""
        }
        let itemId = entry.itemId
        enqueue(entryId) {
            await self.sendStaged(file, to: pc, entryId: entryId, resumeItemId: itemId, clip: nil)
            self.resuming.remove(entryId)
        }
    }

    // A text that did not get through is sent again from its row, with the id it had, so a first try that did land is not stored twice.
    private func resumeNote(_ entry: TimelineEntry) {
        guard let pcId = entry.pcId, var request = try? ItemRequest.note(entry.title, clip: nil) else { return }
        guard let pc = store.get(pcId) else {
            finish(entry.id, .failed, String(localized: "\(entry.pcName) was removed."))
            return
        }
        request.sendId = entry.sendId ?? newSendId()
        resuming.insert(entry.id)
        timeline.update(entry.id) {
            $0.state = .active
            $0.detail = ""
            $0.sendId = request.sendId
        }
        let sent = request
        enqueue(entry.id) {
            _ = await self.post(sent, to: pc, entryId: entry.id)
            self.resuming.remove(entry.id)
        }
    }

    private func resumeSends() {
        for entry in timeline.entries where entry.direction == .sent && entry.kind == .file && entry.state == .paused
            && entry.localFile != nil && !held.contains(entry.id) {
            resumeSend(entry.id)
        }
    }

    func resumeGallerySync(_ entry: TimelineEntry) {
        guard entry.kind == .gallery, let pc = store.get(String(entry.id.dropFirst(TimelineEntry.galleryPrefix.count))) else { return }
        startGallerySync(for: pc)
    }

    func startGallerySync(for pc: PairedPc) {
        guard galleryTask == nil else { return }
        galleryRunning = true
        env.defaults.set(true, forKey: Keys.galleryPending)
        beginGrace()
        galleryTask = Task { await self.runGallery(pc) }
    }

    /// Sends the whole library to a phone that is this phone's guest, a few files at a time as it picks them up.
    func startGalleryFeed(for target: Target) {
        guard let id = HostedPhones.id(ofTarget: target.id), feeds[id]?.done != false else { return }
        Task { @MainActor in
            switch await env.photos.access() {
            case .denied:
                photoNotice = .denied
                return
            case .limited:
                photoNotice = .limited
            case .allowed:
                photoNotice = nil
            }
            await host.startFeed(id)
        }
    }

    func stopGalleryFeed(for target: Target) {
        guard let id = HostedPhones.id(ofTarget: target.id) else { return }
        host.stopFeed(id)
    }

    func stopGallery() {
        env.defaults.set(false, forKey: Keys.galleryPending)
        galleryTask?.cancel()
    }

    /// For the system ending a background task: the sync pauses and carries on when the app is opened again.
    func pauseGallery() {
        galleryTask?.cancel()
    }

    func waitForGallery() async {
        await galleryTask?.value
    }

    private func resumeGallery() {
        guard galleryTask == nil, let id = galleryToResume(timeline.entries, pending: env.defaults.bool(forKey: Keys.galleryPending)) else { return }
        guard let pc = store.get(id) else {
            env.defaults.set(false, forKey: Keys.galleryPending)
            return
        }
        startGallerySync(for: pc)
    }

    private func runGallery(_ pc: PairedPc) async {
        let id = TimelineEntry.galleryId(pc.id)
        galleryRun += 1
        let run = galleryRun
        gallerySaved = 0
        defer {
            galleryTask = nil
            galleryRunning = false
            if env.background { UIApplication.shared.isIdleTimerDisabled = false }
            endGrace()
        }
        switch await env.photos.access() {
        case .denied:
            photoNotice = .denied
            env.defaults.set(false, forKey: Keys.galleryPending)
            if timeline.get(id)?.state == .paused { finish(id, .failed, String(localized: "Photos are not allowed.")) }
            return
        case .limited:
            photoNotice = .limited
        case .allowed:
            photoNotice = nil
        }
        if env.background { UIApplication.shared.isIdleTimerDisabled = true }
        let previous = timeline.get(id)
        timeline.add(TimelineEntry(id: id, direction: .sent, kind: .gallery, pcName: pc.name, title: String(localized: "Photos and videos"),
                                   detail: String(localized: "Looking for what is new"), state: .active,
                                   count: previous?.count ?? 0, totalCount: previous?.totalCount ?? 0))
        BackgroundGallery.request(title: String(localized: "Sending photos and videos"), subtitle: pc.name)
        let items = await env.photos.items(saved.all)
        let connector = self.connector
        let sync = GallerySync(
            items: items, link: link, pc: pc,
            awaitReachable: { [weak self] in
                guard let reached = try await connector.awaitReachable(pc.id) else { return false }
                await self?.noteLink(reached.link, for: pc.id)
                return true
            },
            report: { [weak self] progress in
                Task { @MainActor in self?.galleryProgress(progress, run: run, pc: pc) }
            })
        do {
            let result = try await sync.run()
            if result == .forgotten { lostPc(pc.id) }
            timeline.update(id) { $0.finish(result, pcName: pc.name) }
            timeline.save()
            env.defaults.set(false, forKey: Keys.galleryPending)
            if case .finished = result {
                BackgroundGallery.finish(success: true)
            } else {
                BackgroundGallery.finish(success: false)
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                finish(id, .paused)
            } else {
                env.defaults.set(false, forKey: Keys.galleryPending)
                finish(id, .failed, error.localizedDescription)
            }
            BackgroundGallery.finish(success: false)
        }
    }

    private func noteLink(_ link: LinkKind, for pcId: String) {
        links[pcId] = link
    }

    private func galleryProgress(_ progress: GalleryProgress, run: Int, pc: PairedPc) {
        guard run == galleryRun, galleryTask != nil else { return }
        let link = links[pc.id]
        timeline.update(TimelineEntry.galleryId(pc.id)) { $0.apply(progress, pcName: pc.name, link: link) }
        if progress.count != gallerySaved, progress.count % 20 == 0 {
            gallerySaved = progress.count
            timeline.save()
        }
        if let entry = timeline.get(TimelineEntry.galleryId(pc.id)) {
            BackgroundGallery.update(title: String(localized: "Sending photos and videos"), subtitle: entry.progressLine,
                                     completed: progress.bytes, total: progress.totalBytes)
        }
    }

    /// Stops one row: the upload running now, a clip beside the queue, or a job still waiting its turn. The others go on.
    func stopSending(_ entryId: String) {
        held.insert(entryId)
        if let running = alongside[entryId] {
            running.cancel()
        } else if current == entryId {
            currentTask?.cancel()
        } else if let index = jobs.firstIndex(where: { $0.entryId == entryId }) {
            jobs.remove(at: index)
            resuming.remove(entryId)
            if entryId.hasPrefix("share-") { queued.remove(String(entryId.dropFirst("share-".count))) }
            finish(entryId, .paused)
        }
    }

    func stopSending() {
        held.formUnion(jobs.map(\.entryId))
        held.formUnion(alongside.keys)
        if let current = current { held.insert(current) }
        pump?.cancel()
        for task in alongside.values { task.cancel() }
    }

    func waitForSends() async {
        await pump?.value
        for task in Array(alongside.values) { await task.value }
    }

    // A shot or paste does not wait behind an earlier upload; it runs in its own task.
    func start(_ entryId: String, clip: Bool?, _ work: @escaping @MainActor () async -> Void) {
        guard clip == true else { return enqueue(entryId, work) }
        beginGrace()
        alongside[entryId] = Task {
            await work()
            self.alongside[entryId] = nil
            self.endGrace()
        }
    }

    // A clip is only worth putting on the clipboard while it is fresh; `at` is when it was made.
    private func freshClip(_ clip: Bool?, at: Date?, entryId: String) -> Bool? {
        guard clip == true, let at = at, Date().timeIntervalSince(at) > LinkProtocol.clipMaxAge else { return clip }
        timeline.update(entryId) { $0.clip = nil }
        return nil
    }

    func enqueue(_ entryId: String,_ work: @escaping @MainActor () async -> Void) {
        jobs.append(Job(entryId: entryId, work: work))
        guard pump == nil else { return }
        beginGrace()
        pump = Task {
            while !self.jobs.isEmpty {
                let job = self.jobs.removeFirst()
                if Task.isCancelled {
                    self.finish(job.entryId, .paused)
                    self.resuming.remove(job.entryId)
                    // A share left unsent is picked up again by the next drain, not only after a relaunch.
                    if job.entryId.hasPrefix("share-") { self.queued.remove(String(job.entryId.dropFirst("share-".count))) }
                } else {
                    self.current = job.entryId
                    // Each job runs in a task of its own so one row can be stopped; stopping them all, or the system ending the
                    // grace period, cancels this loop and through it the job.
                    let running = Task { await job.work() }
                    self.currentTask = running
                    await withTaskCancellationHandler { await running.value } onCancel: { running.cancel() }
                    self.currentTask = nil
                    self.current = nil
                }
            }
            self.pump = nil
            self.endGrace()
        }
    }

    // The grace period after leaving the app is a few seconds, enough to finish a small item; a big one pauses
    // when it runs out, keeps its copy and the computer's id for it, and carries on from the computer's offset.
    private func beginGrace() {
        guard env.background, grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "send") { [weak self] in
            MainActor.assumeIsolated {
                self?.pump?.cancel()
                self?.alongside.values.forEach { $0.cancel() }
                // A continued processing task is given its own time, so the gallery only stops with that one.
                if !BackgroundGallery.isRunning { self?.galleryTask?.cancel() }
                self?.endGrace(force: true)
            }
        }
    }

    // Shared by the send queue and the gallery sync: it ends when both are done, or when the system says time is up.
    private func endGrace(force: Bool = false) {
        guard grace != .invalid, force || (pump == nil && alongside.isEmpty && galleryTask == nil) else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    private func finish(_ id: String, _ state: EntryState, _ detail: String = "") {
        timeline.update(id) {
            $0.state = state
            $0.detail = detail
        }
        timeline.save()
    }

    private func setBytes(_ id: String, _ bytes: Int64) {
        timeline.update(id) { $0.bytes = bytes }
    }

    private func reach(_ pc: PairedPc, entryId: String) async -> Reached? {
        switch await connector.connect(pc, userAction: true) {
        case .reached(let reached):
            links[pc.id] = reached.link
            return reached
        case .unreachable:
            finish(entryId, .failed, String(localized: "\(pc.name) is not reachable"))
        case .forgotten:
            lostPc(pc.id)
            finish(entryId, .failed, String(localized: "\(pc.name) no longer knows this phone."))
        }
        return nil
    }

    private func missed(_ pc: PairedPc) -> Sent {
        store.get(pc.id) == nil ? .failed : .waiting
    }

    private func post(_ request: ItemRequest, to pc: PairedPc, entryId: String, at: Date? = nil) async -> Sent {
        guard await reach(pc, entryId: entryId) != nil else { return missed(pc) }
        var request = request
        request.clip = freshClip(request.clip, at: at, entryId: entryId)
        do {
            try await link.send(request, to: pc)
            finish(entryId, .done)
            return .done
        } catch is CancellationError {
            finish(entryId, .paused)
            return .waiting
        } catch {
            return failed(error, pc: pc, entryId: entryId)
        }
    }

    func failed(_ error: Error, pc: PairedPc, entryId: String) -> Sent {
        finish(entryId, .failed, error.localizedDescription)
        guard let link = error as? LinkError else { return .failed }
        if link.status == 401 {
            lostPc(pc.id)
            return .failed
        }
        return link.isTransient ? .waiting : .failed
    }

    private func deliverFile(_ url: URL, scoped: Bool, to pc: PairedPc, entryId: String, at: Date) async {
        let folder = outgoing.appendingPathComponent(entryId, isDirectory: true)
        let file: URL
        do {
            file = try await Task.detached { try AppModel.stage(url, scoped: scoped, into: folder) }.value
        } catch {
            finish(entryId, .failed, error.localizedDescription)
            return
        }
        timeline.update(entryId) { $0.localFile = entryId + "/" + file.lastPathComponent }
        timeline.save()
        await sendStaged(file, to: pc, entryId: entryId, resumeItemId: nil, clip: timeline.get(entryId)?.clip, at: at)
    }

    // A picked file is ours already and is moved; one from the document picker is copied while access to it lasts.
    nonisolated static func stage(_ url: URL, scoped: Bool, into folder: URL, name: String? = nil) throws -> URL {
        let fm = FileManager.default
        let target = folder.appendingPathComponent(FileNames.clean(name ?? url.lastPathComponent))
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if scoped {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                try fm.copyItem(at: url, to: target)
            } else {
                try fm.moveItem(at: url, to: target)
                try? fm.removeItem(at: url.deletingLastPathComponent())
            }
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
        return target
    }

    private func sendStaged(_ file: URL, to pc: PairedPc, entryId: String, resumeItemId: String?, clip: Bool?, at: Date? = nil) async {
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType
        let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let outcome = await upload(file, name: file.lastPathComponent, mime: mime, modified: modified, to: pc, entryId: entryId,
                                   sendId: timeline.get(entryId)?.sendId, clip: clip, at: at)
        settle(outcome, entryId: entryId)
    }

    /// Only a delivered file loses its copy. A refusal (disk full, a damaged file, a server error) leaves it for Resume: for a
    /// camera shot or a scan it is the only one there is. Resume throws the copy away itself when the computer or the file is gone.
    func settle(_ outcome: Sent, entryId: String) {
        if outcome == .done { discardStaged(entryId) }
    }

    private func discardStaged(_ entryId: String) {
        try? FileManager.default.removeItem(at: outgoing.appendingPathComponent(entryId, isDirectory: true))
        timeline.update(entryId) {
            $0.localFile = nil
            $0.itemId = nil
        }
        timeline.save()
    }

    // The core carries a send on from where the computer has it by the id of the send, so a later run of the same row goes on, not over.
    private func upload(_ file: URL, name: String, mime: String?, modified: Date?, to pc: PairedPc, entryId: String,
                        sendId: String? = nil, clip: Bool? = nil, at: Date? = nil) async -> Sent {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        timeline.update(entryId) { $0.totalBytes = size }
        guard await reach(pc, entryId: entryId) != nil else { return missed(pc) }
        let fresh = freshClip(clip, at: at, entryId: entryId)
        let id = sendId ?? newSendId()
        // The core names a file by its path.
        let named: URL
        do {
            named = try await Task.detached { try AppModel.named(file, as: name) }.value
        } catch {
            finish(entryId, .failed, error.localizedDescription)
            return .failed
        }
        defer { if named != file { try? FileManager.default.removeItem(at: named.deletingLastPathComponent()) } }
        let wire = ProgressWire()
        let show: @Sendable (Int64) -> Void = { [weak self] bytes in
            Task { @MainActor in self?.setBytes(entryId, bytes) }
        }
        do {
            let duplicate = try await link.sendFile(at: named, mime: mime, modified: modified, sendId: id, clip: fresh, to: pc) { offset in
                if let total = wire.acknowledged(offset) { show(total) }
            }
            let detail = duplicate ? String(localized: "Already on the PC") : ""
            timeline.update(entryId) {
                $0.bytes = $0.totalBytes
                $0.state = .done
                $0.detail = detail
                $0.itemId = nil
            }
            timeline.save()
            return .done
        } catch is CancellationError {
            finish(entryId, .paused)
            return .waiting
        } catch {
            return failed(error, pc: pc, entryId: entryId)
        }
    }

    // A file whose name is not the one to send under is linked (or copied) into a folder of its own with that name.
    nonisolated static func named(_ file: URL, as name: String) throws -> URL {
        let clean = FileNames.clean(name)
        guard clean != file.lastPathComponent else { return file }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lazysend-named-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(clean)
        do {
            try FileManager.default.linkItem(at: file, to: target)
        } catch {
            try FileManager.default.copyItem(at: file, to: target)
        }
        return target
    }

    func drainShareQueue() {
        for item in queue.items() where !queued.contains(item.id) {
            if let phone = HostedPhones.id(ofTarget: item.pcId) {
                guard host.isPairedOnDisk(phone) else {
                    queue.remove(item.id)
                    continue
                }
                queued.insert(item.id)
                Task {
                    if await host.deliver(item, dataURL: queue.dataURL(item.id), to: phone) { queue.remove(item.id) }
                    queued.remove(item.id)
                }
                continue
            }
            guard let pc = store.get(item.pcId) else {
                queue.remove(item.id)
                continue
            }
            queued.insert(item.id)
            let id = "share-" + item.id
            let kind: EntryKind = item.kind == "file" ? .file : (item.kind == "link" ? .link : .text)
            timeline.add(TimelineEntry(id: id, direction: .sent, kind: kind, pcName: pc.name, title: item.url ?? item.text ?? item.name ?? ""))
            enqueue(id) { await self.deliver(item, to: pc, entryId: id) }
        }
    }

    private func deliver(_ item: QueuedItem, to pc: PairedPc, entryId: String) async {
        let outcome: Sent
        if item.kind == "file" {
            outcome = await upload(queue.dataURL(item.id), name: item.name ?? "file", mime: item.mime, modified: item.modified, to: pc,
                                   entryId: entryId, sendId: item.sendId)
        } else {
            outcome = await post(ItemRequest(kind: item.kind, text: item.text, url: item.url, sendId: item.sendId), to: pc, entryId: entryId)
        }
        queued.remove(item.id)
        if outcome != .waiting { queue.remove(item.id) }
    }


    func scheduleCheck() {
        guard env.background else { return }
        let request = BGAppRefreshTaskRequest(identifier: Keys.check)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    func check() async {
        scheduleCheck()
        for pc in store.pcs {
            guard await connector.connect(pc, search: false).reached != nil, let (collector, handler) = outboxCollector(for: pc.id) else { continue }
            _ = try? await collector.collect(wait: 0, sink: handler)
        }
    }


    private func seedDemo() {
        let pc = PairedPc(id: "demo-office-pc", name: "Office PC", fingerprint: Base64Url.encode(Data(repeating: 7, count: 32)),
                          addresses: [], port: LinkProtocol.defaultPort)
        try? store.put(pc, secret: "demo")
        if env.demoEmpty { return }
        let now = Date()
        let entries = [
            TimelineEntry(id: "demo-1", time: now.addingTimeInterval(-18000), direction: .sent, kind: .text, pcName: pc.name,
                          title: "Book the meeting room for Thursday", state: .done),
            TimelineEntry(id: "demo-2", time: now.addingTimeInterval(-14400), direction: .sent, kind: .link, pcName: pc.name,
                          title: "https://alazy.app/send/", state: .done),
            TimelineEntry(id: "demo-3", time: now.addingTimeInterval(-10800), direction: .received, kind: .file, pcName: pc.name,
                          title: "Quarterly report.pdf", state: .done, bytes: 2_400_000, totalBytes: 2_400_000,
                          fileName: "Quarterly report.pdf", mime: "application/pdf"),
            TimelineEntry(id: "demo-4", time: now.addingTimeInterval(-7200), direction: .sent, kind: .file, pcName: pc.name,
                          title: "Holiday video.mp4", detail: "Office PC is not reachable", state: .failed, totalBytes: 183_000_000),
            TimelineEntry(id: "demo-5", time: now.addingTimeInterval(-1800), direction: .received, kind: .text, pcName: pc.name,
                          title: "The door code is 4821", state: .done),
            TimelineEntry(id: "demo-6", time: now.addingTimeInterval(-600), direction: .sent, kind: .gallery, pcName: pc.name,
                          title: String(localized: "Photos and videos"), detail: LinkKind.wifi.label, state: .active, bytes: 1_300_000_000,
                          totalBytes: 3_900_000_000, count: 128, totalCount: 412),
        ]
        for entry in entries { timeline.add(entry) }
    }
}
#endif
