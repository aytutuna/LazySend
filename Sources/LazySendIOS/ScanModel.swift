#if os(iOS)
import AVFoundation
import ImageIO
import LazySendScan
import LazySendScanModel
import SwiftUI
import UIKit

/// A shot or a page waiting for the corner editor: the photo upright, the corners to start from and what the answer is for.
struct CornerRequest: Identifiable {
    let id = UUID()
    let photo: RgbaImage
    let source: Data
    let corners: Quad
    let filter: CaptureFilter
    /// The page a recut replaces; nil for a new shot.
    let replacing: UUID?
}

enum CornerAnswer {
    case use(Quad)
    case whole
    case cancel
}

/// The scan mode of the camera tab: the live outline of the page, the shutter's decision (automatic or by hand), the pages
/// taken so far and what a page becomes (found, cut out and cleaned up with the filter chosen). The pages are kept in the
/// store until Done sends them, so a scan survives the app being closed by the system; memory holds only the page JPEGs.
/// The camera itself stays `CameraModel`'s: the frames come from its session and the photos from its photo output.
@MainActor
final class ScanModel: ObservableObject {
    @Published private(set) var pages: [ScanPage] = []
    @Published private(set) var live: LiveQuadUpdate?
    /// A shot is being read, cut out and cleaned up.
    @Published private(set) var working = false
    /// The corner editor for a shot the page was not clearly found in, and for a page cut again from the page stack.
    @Published var shotEditing: CornerRequest?
    @Published var pageEditing: CornerRequest?
    @Published var problem: String?
    /// The file name of the last scan sent, which is how its row in the timeline is found.
    @Published private(set) var lastName: String?

    private weak var camera: CameraModel?
    private let tracker: LiveScannerProtocol
    /// The Rust scanner: finds the page in a shot and cuts it out. A failure in it is a page that was not cut, never a crash.
    private let scanner: ScannerProtocol
    private var feed: ScanFrameFeed?
    /// The video output is in the session (scan mode in front of a running camera), and frames are handed to the tracker.
    private var attached = false
    private var flowing = false
    /// Auto waits this long after the camera starts, so opening the app over a page does not take it at once.
    private var graceEnds = Date.distantPast
    private var thumbnails: [UUID: UIImage] = [:]
    private let store: ScanPageStore?
    /// The store is only touched on this queue, in the order the work was asked for, so a delete after a save wins.
    private let queue = DispatchQueue(label: "LazySend.scanPages", qos: .utility)
    /// The pages the store has, or will have once the work queued for it is done.
    private var stored: Set<UUID> = []
    /// The photos of pages that could not be saved, so they can still be cut again this session.
    private var kept: [UUID: Data] = [:]
    private var loading = false
    private var loadTask: Task<Void, Never>?
    private var removedWhileLoading: Set<UUID> = []
    private var orderChangedWhileLoading = false
    /// Set by the owner of the settings: the filter new pages get, whether the shutter is automatic, and whether there is a
    /// device for the scan to go to, which a page is not taken without.
    var filter = CaptureFilter.enhanced
    var hasTarget = false {
        didSet { if hasTarget && !oldValue { try? tracker.reset() } }
    }
    var auto = true {
        didSet { if auto && !oldValue { try? tracker.rearm() } }
    }

    /// Scan mode is in front of a running camera on the camera tab with the app active (`active`, which is also when the camera
    /// runs) and the camera can be used: the video output is in the session.
    nonisolated static func attaches(active: Bool, scanning: Bool, cameraReady: Bool) -> Bool {
        active && scanning && cameraReady
    }

    /// Frames are handed to the tracker while the output is in the session and a sheet or the corner editor is not covering it.
    /// A cover only stops them, since taking the output out and back would restart the camera's format each time.
    nonisolated static func flows(attached: Bool, covered: Bool) -> Bool {
        attached && !covered
    }

    /// What the shutter's decision comes to: the photo is taken; or, when a photo cannot be taken now (one is being made, no
    /// device, Auto's wait after the camera started) the tracker forgets the decision, since it would otherwise keep the page as
    /// taken and never decide again; or nothing, with Auto off, where the decision stands for when it is turned on.
    enum AutoShot: Equatable {
        case take
        case forget
        case none
    }

    nonisolated static func autoShot(_ update: LiveQuadUpdate, auto: Bool, canShoot: Bool, inGrace: Bool) -> AutoShot {
        guard update.shouldCapture, auto else { return .none }
        return canShoot && !inGrace ? .take : .forget
    }

    /// Auto waits this long after the camera starts (`graceEnds`).
    private static let autoGraceMs = 1500.0

    /// `scanner` and `live` are the Rust core's, with the corner model when the build has it; tests give both fakes, or neither.
    init(store: ScanPageStore? = nil, scanner: ScannerProtocol? = nil, live: LiveScannerProtocol? = nil) {
        if let scanner, let live {
            self.scanner = scanner
            self.tracker = live
        } else {
            let real = Scanners.make()
            self.scanner = real
            self.tracker = LiveScanner(scanner: real)
        }
        self.store = store
        guard let store else { return }
        loading = true
        loadTask = Task {
            let loaded = await onQueue { store.load() }
            finishLoading(loaded)
        }
    }

    /// The pages the store held come first; a page taken before they were read goes after them.
    private func finishLoading(_ loaded: [ScanPage]) {
        loading = false
        let have = Set(pages.map(\.id))
        let fromDisk = loaded.filter { !removedWhileLoading.contains($0.id) && !have.contains($0.id) }
        stored.formUnion(fromDisk.map(\.id))
        pages = fromDisk + pages
        removedWhileLoading = []
        if orderChangedWhileLoading { saveOrder() }
        orderChangedWhileLoading = false
    }

    private func onQueue<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    private func persist(_ work: @escaping (ScanPageStore) -> Void) {
        guard let store else { return }
        queue.async { work(store) }
    }

    /// Returns once the pages are read and everything asked of the store so far is written.
    func waitForDisk() async {
        await loadTask?.value
        await onQueue {}
    }

    /// Where the app keeps the pages of a scan in progress. The demo's is in the temporary folder and starts empty, unless the test relaunches
    /// the app to see what it kept.
    static func liveStore() -> ScanPageStore {
        let fm = FileManager.default
        if ScanDemo.isOn {
            let folder = fm.temporaryDirectory.appendingPathComponent("demo-scan-pages")
            let store = ScanPageStore(folder: folder)
            if !ScanDemo.restores { store.removeAll() }
            return store
        }
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        return ScanPageStore(folder: base.appendingPathComponent("Scan pages"))
    }

    func configure(camera: CameraModel) {
        self.camera = camera
    }

    func setLive(attached on: Bool, covered: Bool) {
        guard let camera else { return }
        if on != attached {
            attached = on
            if ScanDemo.isOn {
                // The Simulator has no camera: the frames are the demo's.
            } else if on {
                let feed = ScanFrameFeed(live: tracker)
                self.feed = feed
                graceEnds = Date().addingTimeInterval(ScanModel.autoGraceMs / 1000)
                camera.setFrames(feed)
            } else {
                feed?.stop()
                feed = nil
                camera.setFrames(nil)
                camera.setTorch(false)
                try? tracker.pause()
                flowing = false
                live = nil
                return
            }
        }
        let flow = ScanModel.flows(attached: attached, covered: covered)
        guard flow != flowing else { return }
        flowing = flow
        if ScanDemo.isOn {
            live = flow ? ScanDemo.update : nil
        } else if flow {
            feed?.start { [weak self] update in
                Task { @MainActor in self?.apply(update) }
            }
        } else {
            feed?.stop()
            try? tracker.pause()
            live = nil
        }
    }

    private func apply(_ update: LiveQuadUpdate) {
        guard flowing else { return }
        live = update
        switch ScanModel.autoShot(update, auto: auto, canShoot: canShoot, inGrace: Date() < graceEnds) {
        case .take: shoot()
        case .forget: try? tracker.reset()
        case .none: break
        }
    }

    /// A photo can be taken: a camera that runs, no shot being worked on and no editor open.
    var canShoot: Bool {
        guard let camera else { return false }
        let ready = ScanDemo.isOn || (camera.availability == .available && !camera.interrupted && !camera.busy)
        return ready && hasTarget && !working && shotEditing == nil && pageEditing == nil
    }

    // MARK: Taking a page

    func shoot() {
        guard canShoot, let camera else { return }
        working = true
        problem = nil
        try? tracker.markCaptured()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let filter = filter
        let searcher: ScannerProtocol = ScanDemo.isOn ? ScanDemo.scanner(over: scanner) : scanner
        Task {
            var data: Data?
            if ScanDemo.isOn {
                data = ScanDemo.photo
            } else {
                data = await camera.takePhoto(format: .jpeg, flash: false)?.data
            }
            guard let data else {
                working = false
                problem = String(localized: "The photo could not be taken.")
                try? tracker.reset()
                return
            }
            let outcome = await Task.detached(priority: .userInitiated) { ScanModel.read(data, filter: filter, scanner: searcher) }.value
            working = false
            switch outcome {
            case .page(let page):
                add(page, source: data)
            case .corners(let photo, let corners):
                shotEditing = CornerRequest(photo: photo, source: data, corners: corners, filter: filter, replacing: nil)
            case .failed:
                problem = String(localized: "The photo could not be read.")
                try? tracker.reset()
            }
        }
    }

    private enum Outcome: Sendable {
        case page(ScanPage)
        case corners(RgbaImage, Quad)
        case failed
    }

    /// A shot read, its page looked for and, when it is found clearly, cut out; else the photo and the corners to start from.
    private nonisolated static func read(_ data: Data, filter: CaptureFilter, scanner: ScannerProtocol) -> Outcome {
        guard let photo = PhotoReader.decode(data) else { return .failed }
        let found = scanner.find(photo)
        if found.clear, let page = scanner.page(photo: photo, corners: found.corners, filter: filter) {
            return .page(page)
        }
        return .corners(photo, found.corners)
    }

    // MARK: The corner editor

    /// What the editor was asked for, answered: the page is cut along the corners as placed, or is the whole photo, or the
    /// shot is dropped (a retake) and a recut leaves the page as it was.
    func answer(_ request: CornerRequest, _ answer: CornerAnswer) {
        if shotEditing?.id == request.id { shotEditing = nil }
        if pageEditing?.id == request.id { pageEditing = nil }
        var corners = request.corners
        var whole = false
        switch answer {
        case .cancel:
            // The page still in view may be taken again.
            try? tracker.reset()
            return
        case .use(let placed):
            corners = placed
        case .whole:
            whole = true
        }
        let cut = corners
        let wholePhoto = whole
        working = true
        let scanner = scanner
        Task {
            let page = await Task.detached(priority: .userInitiated) { () -> ScanPage? in
                let id = request.replacing ?? UUID()
                if wholePhoto {
                    return scanner.wholePage(photo: request.photo, filter: request.filter, id: id)
                }
                return scanner.page(photo: request.photo, corners: cut, filter: request.filter, id: id)
            }.value
            working = false
            guard let page else {
                problem = String(localized: "The page could not be cut out.")
                return
            }
            // The page it replaces went while it was being cut: it must not come back.
            if let replacing = request.replacing, !pages.contains(where: { $0.id == replacing }) { return }
            add(page, source: request.source)
        }
    }

    /// The page added at the end, or in place of the page it was cut again from, with the photo it was cut from.
    func add(_ page: ScanPage, source: Data) {
        // A page the store has keeps its photo, so a cut again writes only the page.
        let photo = stored.contains(page.id) ? nil : source
        stored.insert(page.id)
        let id = page.id
        persist { [weak self] store in
            do {
                try store.save(page, source: photo)
                if photo != nil { Task { @MainActor in self?.kept[id] = nil } }
            } catch {
                Task { @MainActor in self?.saveFailed(id, source: source) }
            }
        }
        thumbnails[page.id] = nil
        if let index = pages.firstIndex(where: { $0.id == page.id }) {
            pages[index] = page
        } else {
            pages.append(page)
            lastName = nil
        }
    }

    private func saveFailed(_ id: UUID, source: Data) {
        guard pages.contains(where: { $0.id == id }) else { return }
        stored.remove(id)
        kept[id] = source
        problem = String(localized: "The page could not be saved.")
    }

    /// The page cut again: its photo is read and the editor opens at the corners it was cut along.
    func recut(_ page: ScanPage) {
        guard !working else { return }
        working = true
        let store = store
        let id = page.id
        let memory = kept[id]
        Task {
            // Read on the store's queue, after whatever is still being written for the page.
            var found = memory
            if found == nil { found = await onQueue { store?.source(of: id) } }
            let data = found
            let read = await Task.detached(priority: .userInitiated) { () -> (Data, RgbaImage)? in
                guard let data, let photo = PhotoReader.decode(data) else { return nil }
                return (data, photo)
            }.value
            working = false
            guard let (source, photo) = read else {
                problem = String(localized: "The photo could not be read.")
                return
            }
            let corners = PageFinder.clamped(page.corners, width: photo.width, height: photo.height)
            pageEditing = CornerRequest(photo: photo, source: source, corners: corners, filter: page.filter, replacing: page.id)
        }
    }

    // MARK: The pages

    func delete(_ id: UUID) {
        drop([id])
    }

    private func drop(_ ids: [UUID]) {
        let gone = Set(ids)
        pages.removeAll { gone.contains($0.id) }
        for id in ids {
            thumbnails[id] = nil
            kept[id] = nil
            stored.remove(id)
        }
        if loading { removedWhileLoading.formUnion(ids) }
        persist { store in ids.forEach(store.remove) }
    }

    func move(from source: IndexSet, to destination: Int) {
        pages.move(fromOffsets: source, toOffset: destination)
        saveOrder()
    }

    /// `id` one place earlier (`by` -1) or later (1).
    func shift(_ id: UUID, by step: Int) {
        guard let index = pages.firstIndex(where: { $0.id == id }), pages.indices.contains(index + step) else { return }
        pages.swapAt(index, index + step)
        saveOrder()
    }

    private func saveOrder() {
        // The stored list is not read yet; it is written when it is.
        if loading {
            orderChangedWhileLoading = true
            return
        }
        let ids = pages.map(\.id)
        persist { try? $0.setOrder(ids) }
    }

    /// The pages `ids` went in one file named `name`; pages taken while it was being sent stay.
    func sent(_ name: String, ids: [UUID]) {
        lastName = name
        drop(ids)
        try? tracker.reset()
    }

    /// A small picture of the page, kept until the page changes.
    func thumbnail(_ page: ScanPage) -> UIImage? {
        if let kept = thumbnails[page.id] { return kept }
        guard let source = CGImageSourceCreateWithData(page.jpeg as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 360]
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: small)
        thumbnails[page.id] = image
        return image
    }
}
#endif
