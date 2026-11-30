import Foundation
import LazyLinkFfi

public struct Reached: Sendable {
    public let host: String
    public let link: LinkKind
}

public enum Reach: Sendable {
    case reached(Reached)
    /// Nothing answered at any known address, by announcement or by looking around this phone's networks.
    case unreachable
    /// The computer answered and does not know this phone any more.
    case forgotten

    public var reached: Reached? {
        if case .reached(let value) = self { return value }
        return nil
    }
}

/// What looking around needs from the system; the app uses `live`, tests their own.
public struct Discovery: Sendable {
    public var announced: @Sendable (TimeInterval) async -> [String: NearbyHost]
    public var subnets: @Sendable () -> [Subnet]
    public var probe: @Sendable ([String], Int) async -> [String]

    public init(announced: @escaping @Sendable (TimeInterval) async -> [String: NearbyHost], subnets: @escaping @Sendable () -> [Subnet],
                probe: @escaping @Sendable ([String], Int) async -> [String]) {
        self.announced = announced
        self.subnets = subnets
        self.probe = probe
    }

    public static let live = Discovery(
        announced: { await ServiceBrowser.find(seconds: $0) },
        subnets: { LocalNetworks.current() },
        probe: { await LocalNetworks.probe($0, port: $1) })
}

/// Finds which address a paired computer answers on right now, and on which kind of link. The core asks every address of a record at once
/// and gives up after its own few seconds, so the probe waits a little longer; what looking around finds (an announcement, a host that took
/// a connection on the port) is added to the addresses it asks.
public actor PcConnector {
    private struct Search {
        let at: Date
        let announced: [String: NearbyHost]
        let probed: [Int: [String]]
    }

    private let store: PcStore
    private let discovery: Discovery
    private let clock: @Sendable () -> Date
    private let timeout: TimeInterval
    private var lastSearch: Search?
    private var searching: Task<Search, Never>?
    private var failedSearches = 0

    public init(store: PcStore, discovery: Discovery = .live, timeout: TimeInterval = 7, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.discovery = discovery
        self.timeout = timeout
        self.clock = clock
    }

    /// `userAction` is for a person waiting on the answer: it may look around again sooner than the background checks.
    public func connect(_ pc: PairedPc, search: Bool = true, userAction: Bool = false) async -> Reach {
        var forgotten = false
        func attempt(extra: [String], port: Int? = nil) async -> Reached? {
            switch await ask(pc, extra: extra, port: port) {
            case .reached(let reached): return reached
            case .forgotten: forgotten = true
            case .unreachable: break
            }
            return nil
        }
        if let reached = await attempt(extra: []) {
            failedSearches = 0
            return .reached(reached)
        }
        if forgotten { return .forgotten }
        if !search { return .unreachable }
        let (around, fresh) = await lookAround(userAction: userAction)
        let known = Set(AddressBook.order(lastAddress: pc.lastAddress, known: pc.addresses))
        // A computer that took another port (its own was busy) says so in its announcement.
        if let nearby = around.announced[pc.id] {
            let found = AddressBook.order(lastAddress: nil, known: nearby.addresses).filter { !known.contains($0) || nearby.port != pc.port }
            if !found.isEmpty, let reached = await attempt(extra: found, port: nearby.port) {
                failedSearches = 0
                return .reached(reached)
            }
        }
        let probed = AddressBook.order(lastAddress: nil, known: around.probed[pc.port] ?? []).filter { !known.contains($0) }
        if !probed.isEmpty, let reached = await attempt(extra: probed) {
            failedSearches = 0
            return .reached(reached)
        }
        if fresh { failedSearches += 1 }
        return forgotten ? .forgotten : .unreachable
    }

    /// Waits, trying again every `every` seconds, until the computer answers; nil when it was forgotten there or removed here.
    public func awaitReachable(_ pcId: String, every: TimeInterval = 5) async throws -> Reached? {
        while true {
            guard let pc = store.get(pcId) else { return nil }
            switch await connect(pc) {
            case .reached(let reached): return reached
            case .forgotten: return nil
            case .unreachable: try await Task.sleep(nanoseconds: UInt64(every * 1_000_000_000))
            }
        }
    }

    private func ask(_ pc: PairedPc, extra: [String], port: Int?) async -> Reach {
        guard var record = store.hostRecord(pc.id) else { return .unreachable }
        if !extra.isEmpty { record.addresses = AddressBook.merged(hello: extra, known: record.addresses) }
        if let port = port { record.port = UInt16(clamping: port) }
        // Nowhere to ask: the core would wait for an address to come.
        if record.addresses.isEmpty && record.lastAddress == nil { return .unreachable }
        let phone = store.phoneId
        let wait = timeout
        let learned: SendHostRecord
        do {
            learned = try await PcConnector.probe(record, phone: phone, timeout: wait)
        } catch let failure as SendFailure {
            if case .Refused(let status, _, _, _) = failure, status == 401 { return .forgotten }
            return .unreachable
        } catch {
            return .unreachable
        }
        store.remember(pc.id, learned: learned)
        let host = learned.lastAddress ?? ""
        return .reached(Reached(host: host, link: LocalNetworks.kind(of: host, in: discovery.subnets())))
    }

    /// Asks the computer something small on the addresses of `record` and gives the record as the core learned it.
    nonisolated static func probe(_ record: SendHostRecord, phone: String, timeout: TimeInterval) async throws -> SendHostRecord {
        let session = try SendSession(host: record, guestId: phone)
        defer { session.cancel() }
        return try await withThrowingTaskGroup(of: SendHostRecord.self) { group in
            group.addTask {
                _ = try await session.galleryMissing(ids: [])
                return await session.host()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                session.cancel()
                throw SendFailure.Network(reason: "timed out")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw SendFailure.Network(reason: "no answer") }
            return first
        }
    }

    private func lookAround(userAction: Bool) async -> (Search, Bool) {
        let wait: TimeInterval = userAction ? 10 : [30, 60, 120, 300][min(failedSearches, 3)]
        if let last = lastSearch, clock().timeIntervalSince(last.at) < wait { return (last, false) }
        if let running = searching { return (await running.value, false) }
        let task = Task { await self.search() }
        searching = task
        let result = await task.value
        searching = nil
        lastSearch = result
        return (result, true)
    }

    private func search() async -> Search {
        let announced = await discovery.announced(2)
        let candidates = LocalNetworks.probeCandidates(discovery.subnets())
        var probed: [Int: [String]] = [:]
        for port in Set(store.pcs.map(\.port)) { probed[port] = await discovery.probe(candidates, port) }
        return Search(at: clock(), announced: announced, probed: probed)
    }
}
