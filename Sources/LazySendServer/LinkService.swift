import Foundation
import LazyLinkFfi
import LazySendKit
import Network
import Security

/// A guest paired with this device as its host.
public struct PairedDevice: Equatable, Identifiable, Sendable {
    public var id = ""
    public var name = ""
    public var platform = ""
    public var appVersion = ""
    public var paired: Date?
    public var lastSeen: Date?

    init(_ device: SendDevice) {
        id = device.id
        name = device.name
        platform = device.platform
        appVersion = device.appVersion
        paired = device.pairedMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        lastSeen = device.lastSeenMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
}

public struct ReceivedFile: Equatable, Sendable {
    public var deviceId: String
    public var deviceName: String
    public var url: URL
    public var size: Int64
    public var sourceId: String?
    public var clip: Bool

    public init(deviceId: String, deviceName: String, url: URL, size: Int64, sourceId: String? = nil, clip: Bool = false) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.url = url
        self.size = size
        self.sourceId = sourceId
        self.clip = clip
    }
}

/// The code a guest scans or types to pair, with what both screens show to check it.
public struct PairingOffer: Equatable, Sendable {
    /// The link the QR code holds.
    public var uri: String
    /// 8 characters without the dash.
    public var shortCode: String
    /// The digits both screens show when the guest scanned the code, and when it typed the short code.
    public var check: String
    public var match: String
    public var expires: Date

    /// `XXXX-XXXX`.
    public var shortCodeText: String { "\(shortCode.prefix(4))-\(shortCode.dropFirst(4))" }

    public static let lifetime: TimeInterval = 5 * 60
}

public final class PairedDeviceStore: @unchecked Sendable {
    var host: SendHost!

    public var onChange: (() -> Void)?

    public var devices: [PairedDevice] { host.devices().map(PairedDevice.init) }

    /// The id this device has as a host.
    public var desktopId: String { host.hostId() }

    /// Unpairs the guest and drops what waited for it; `onChange` hears of it once it is done.
    public func remove(_ id: String) {
        let host = self.host!
        Task { _ = await host.removeDevice(id: id) }
    }

    public static func cleanName(_ name: String?) -> String {
        DisplayName.clean(name)
    }

    /// The device type as the pairing question shows it: one of the known names, or empty.
    public static func knownPlatform(_ platform: String?) -> String {
        switch (platform ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
        case "ios", "iphone": return "iPhone"
        case "ipad", "ipados": return "iPad"
        case "android": return "Android"
        case "windows": return "Windows"
        case "mac", "macos": return "Mac"
        default: return ""
        }
    }
}

public final class Inbox: @unchecked Sendable {
    var host: SendHost!

    /// A file that arrived whole, in the folder it was received into.
    public var onFileReceived: ((ReceivedFile) -> Void)?

    /// The guests a gallery file is coming in from now.
    public var galleryDevices: Set<String> {
        Set(host.devices().map(\.id).filter { host.receivingGallery(deviceId: $0) })
    }
}

public final class Router: @unchecked Sendable {
    var host: SendHost!

    public var onTextReceived: ((ReceivedItem) -> Void)?
    public var onDevicePaired: ((PairedDevice) -> Void)?
    /// The question of `approvePairingMatching` for a guest is over, answered or not.
    public var onApprovalSettled: (() -> Void)?
    /// Whether the guest that presented a valid token may pair; the digits are the ones both screens show. No answer in 120 seconds is no.
    public var approvePairingMatching: ((PairRequest, String) async -> Bool)?
    public var desktopName: () -> String = { "Computer" } {
        didSet { host?.setName(name: PairedDeviceStore.cleanName(desktopName())) }
    }

    /// Guests that presented a valid token and wait for the answer.
    public var awaitingApproval: Int { Int(host.awaitingApproval()) }
}

public final class Server: @unchecked Sendable {
    var host: SendHost!

    public var isRunning: Bool { host.port() != nil }
    public var port: Int { Int(host.port() ?? 0) }
}

private final class Events: SendHostEvents, @unchecked Sendable {
    weak var service: LinkService?

    func approvePairing(guestId: String, guestName: String, platform: String, matchCode: String) async -> Bool {
        guard let ask = service?.router.approvePairingMatching else { return false }
        // The core gives the six digits together; the screens show them in two groups of three.
        let digits = matchCode.count == 6 && !matchCode.contains(" ") ? "\(matchCode.prefix(3)) \(matchCode.suffix(3))" : matchCode
        return await ask(PairRequest(token: "", phoneId: guestId, phoneName: guestName, platform: platform, appVersion: ""), digits)
    }

    func devicePaired(device: SendDevice) {
        service?.router.onDevicePaired?(PairedDevice(device))
        service?.devices.onChange?()
    }

    func deviceRemoved(device: SendDevice) {
        guard let service = service else { return }
        service.devices.onChange?()
        // The core is mid-call here, so what talks to it again runs on its own.
        let id = device.id
        Task.detached { service.outbox.clear(id) }
    }

    func textReceived(item: SendReceivedText) {
        service?.router.onTextReceived?(ReceivedItem(id: item.id, deviceId: item.deviceId, deviceName: item.deviceName, kind: item.kind,
                                                      text: item.text, url: item.url,
                                                      received: Date(timeIntervalSince1970: Double(item.receivedMs) / 1000), sendId: nil,
                                                      clip: item.clip ? true : nil))
    }

    func fileReceived(file: SendReceivedFile) {
        LinkService.markAsDownloaded(URL(fileURLWithPath: file.path))
        service?.inbox.onFileReceived?(ReceivedFile(deviceId: file.deviceId, deviceName: file.deviceName, url: URL(fileURLWithPath: file.path),
                                                    size: Int64(clamping: file.size), sourceId: file.sourceId, clip: file.clip))
    }

    func approvalSettled(guestId: String) {
        service?.router.onApprovalSettled?()
    }
}

/// This device as a host, over the Rust link core: the server, the paired guests, what they send and what waits for them. A computer hosts
/// for phones and for other computers; a phone hosts while its app is open. The core keeps its state in `SendPaths.rustDirectory`.
public final class LinkService: @unchecked Sendable {
    public let paths: SendPaths
    public let settings: SendSettings
    public let devices = PairedDeviceStore()
    public let outbox: Outbox
    public let inbox = Inbox()
    public let router = Router()
    public let server = Server()
    /// The texts and links received from the computers this device is a guest of, which the core knows nothing about.
    public let history: ReceivedHistory
    public let fingerprint: Data

    private let host: SendHost
    private let lock = NSLock()
    private var opened: Date?
    private var poller: Task<Void, Never>?

    /// `copies` is the folder that holds the copies of the files that wait in the queue, for an app whose container can move.
    /// The core opens asynchronously: the iPhone awaits this, so its main thread is never held while the core starts.
    public static func open(paths: SendPaths, identity: SecIdentity, desktopId: String? = nil, name: String = "Computer", copies: URL? = nil,
                            platform: LinkPlatform? = nil) async throws -> LinkService {
        let prepared = try prepare(paths: paths, identity: identity, desktopId: desktopId, name: name, copies: copies, platform: platform)
        let host = try await SendHost.open(settings: prepared.settings, identity: prepared.identity, platform: prepared.platform, events: prepared.events)
        return LinkService(paths: paths, prepared: prepared, host: host, name: name)
    }

    /// The same, for a caller that cannot wait (the Mac's app start and the tests); it waits for the core on this thread.
    public convenience init(paths: SendPaths, identity: SecIdentity, desktopId: String? = nil, name: String = "Computer", copies: URL? = nil,
                            platform: LinkPlatform? = nil) throws {
        let prepared = try LinkService.prepare(paths: paths, identity: identity, desktopId: desktopId, name: name, copies: copies, platform: platform)
        let host = try blocking { try await SendHost.open(settings: prepared.settings, identity: prepared.identity, platform: prepared.platform, events: prepared.events) }
        self.init(paths: paths, prepared: prepared, host: host, name: name)
    }

    private struct Prepared: @unchecked Sendable {
        var settings: SendHostSettings
        var identity: SendIdentity
        var platform: LinkPlatform
        var events: Events
        var sendSettings: SendSettings
    }

    private static func prepare(paths: SendPaths, identity: SecIdentity, desktopId: String?, name: String, copies: URL?, platform: LinkPlatform?) throws -> Prepared {
        let identity = try HostIdentity.make(identity)
        let rust = paths.rustDirectory
        try StateMigration.toRust(from: paths, to: rust)
        try LinkService.keepDesktopId(desktopId, in: rust)
        if let copies = copies { Outbox.relocate(in: rust, copies: copies) }
        let settings = SendSettings(paths: paths)
#if os(iOS)
        // Only the iPhone's container moves. The Mac's receive folder may sit behind a security scope that has not started yet, where a folder
        // that is there cannot be seen, so nothing is moved or dropped on the Mac.
        StateMigration.relocateIncoming(in: rust, receiveRoot: settings.receiveRoot)
#endif
        let subnets = CachedSubnets()
        let platform = platform ?? LinkPlatform(addresses: { Peers.pairingAddresses() }, allowPeer: { address, local in
            Peers.isServed(peer: address, local: local, addresses: subnets.addresses, subnets: subnets.subnets, subnets6: subnets.subnets6)
        })
        let hostSettings = SendHostSettings(stateDir: rust.path, receiveRoot: settings.receiveRoot.path, name: PairedDeviceStore.cleanName(name))
        return Prepared(settings: hostSettings, identity: identity, platform: platform, events: Events(), sendSettings: settings)
    }

    private init(paths: SendPaths, prepared: Prepared, host: SendHost, name: String) {
        self.host = host
        self.paths = paths
        settings = prepared.sendSettings
        fingerprint = prepared.identity.fingerprint()
        history = ReceivedHistory(url: paths.root.appendingPathComponent("guest-history.json"))
        outbox = Outbox(scopes: FileScopes(file: paths.rustDirectory.appendingPathComponent("bookmarks.json")))
        prepared.events.service = self
        for target in [devices.setHost, inbox.setHost, router.setHost, server.setHost] { target(host) }
        outbox.attach(host)
        settings.didChangeReceiveRoot = { [host] root in try? host.setReceiveRoot(path: root.path) }
        router.desktopName = { name }
    }

    /// The texts and links received, newest first: by this device as a host and as a guest.
    public var receivedItems: [ReceivedItem] {
        let mine = host.history().map {
            ReceivedItem(id: $0.id, deviceId: $0.deviceId, deviceName: $0.deviceName, kind: $0.kind, text: $0.text, url: $0.url,
                         received: Date(timeIntervalSince1970: Double($0.receivedMs) / 1000), sendId: nil, clip: $0.clip ? true : nil)
        }
        return (mine + history.items).sorted { $0.received > $1.received }
    }

    public var port: Int { server.port }

    @discardableResult
    public func start(port: Int = LinkProtocol.defaultPort) async throws -> Int {
        let bound = Int(try await host.start(port: UInt16(clamping: port)))
        lock.lock()
        if poller == nil {
            let outbox = self.outbox
            poller = Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    outbox.poll()
                }
            }
        }
        lock.unlock()
        return bound
    }

    public func stop() async {
        lock.lock()
        let task = poller
        poller = nil
        lock.unlock()
        task?.cancel()
        await host.stop()
    }

    /// Opens a pairing: a new code, which the one before no longer matches.
    public func openPairing(addresses: [String]? = nil) throws -> PairingOffer {
        let offer = try host.openPairing(addresses: addresses ?? Peers.pairingAddresses())
        let now = Date()
        lock.lock()
        opened = now
        lock.unlock()
        return PairingOffer(offer, expires: now.addingTimeInterval(PairingOffer.lifetime))
    }

    /// The code that is open now, with the addresses of the moment; nil when it was used, ran out or was closed.
    public func pairingOffer(addresses: [String]? = nil) -> PairingOffer? {
        guard let offer = host.currentPairing(addresses: addresses ?? Peers.pairingAddresses()) else { return nil }
        lock.lock()
        let started = opened ?? Date()
        lock.unlock()
        return PairingOffer(offer, expires: started.addingTimeInterval(PairingOffer.lifetime))
    }

    public func closePairing() {
        host.closePairing()
    }

    /// The device id of this host is the one the app has for it, so the id a guest sees is the same on every screen.
    /// Tags the file as downloaded, so Gatekeeper's checks apply to what another device sends (an app, a script). There is no Gatekeeper on
    /// iOS, so files stay as they are there.
    static func markAsDownloaded(_ url: URL) {
#if os(macOS)
        let value = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));Lazy Send;"
        _ = value.withCString { setxattr(url.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
#endif
    }

    private static func keepDesktopId(_ id: String?, in rust: URL) throws {
        guard let id = id, isValidId(id) else { return }
        let file = rust.appendingPathComponent("devices.json")
        var root = ((try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        guard root["desktopId"] as? String != id else { return }
        root["desktopId"] = id
        if root["devices"] == nil { root["devices"] = [] }
        try FileManager.default.createDirectory(at: rust, withIntermediateDirectories: true)
        let temp = rust.appendingPathComponent("devices.json.tmp")
        try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]).write(to: temp)
        if FileManager.default.fileExists(atPath: file.path) {
            _ = try FileManager.default.replaceItemAt(file, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: file)
        }
    }
}

extension PairingOffer {
    init(_ offer: SendPairingOffer, expires: Date) {
        self.init(uri: offer.link, shortCode: offer.shortCode, check: offer.checkCode, match: offer.matchCode, expires: expires)
    }
}

private extension PairedDeviceStore {
    func setHost(_ host: SendHost) { self.host = host }
}

private extension Inbox {
    func setHost(_ host: SendHost) { self.host = host }
}

private extension Router {
    func setHost(_ host: SendHost) { self.host = host }
}

private extension Server {
    func setHost(_ host: SendHost) { self.host = host }
}

private final class ResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

/// Runs async work to its end on the thread of the caller, for an init that cannot wait.
func blocking<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do {
            box.result = .success(try await work())
        } catch {
            box.result = .failure(error)
        }
        done.signal()
    }
    done.wait()
    return try box.result!.get()
}
