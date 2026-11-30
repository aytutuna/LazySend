import Foundation
import LazyLinkFfi

extension SendFailure {
    /// What the app's code says of a failure of the link core.
    public var linkError: LinkError {
        switch self {
        case .Network(let reason): return .network(reason)
        case .Refused(let status, let code, let reason, let offset):
            return .refused(status: Int(status), code: code, message: reason, offset: offset)
        case .LocalFile(let reason): return .refused(status: 0, code: "localFile", message: reason, offset: nil)
        case .DiskFull(let reason): return .refused(status: 507, code: "diskFull", message: reason, offset: nil)
        case .FolderUnusable(let reason): return .refused(status: 0, code: "folderUnusable", message: reason, offset: nil)
        case .Invalid(let reason): return .refused(status: 0, code: "invalid", message: reason, offset: nil)
        case .Unexpected(let reason): return .network(reason)
        }
    }

    /// The core ended the call because the app asked it to.
    var wasCancelled: Bool {
        if case .Network(let reason) = self { return reason == "cancelled" }
        return false
    }
}

/// Runs `body`, turning what the link core throws into what the app's code knows, and a call that was cancelled into a cancellation.
func mapped<T>(_ body: () async throws -> T) async throws -> T {
    do {
        return try await body()
    } catch let failure as SendFailure {
        if failure.wasCancelled, Task.isCancelled { throw CancellationError() }
        throw failure.linkError
    }
}

/// What the link core asks of the platform: space, the zone, and for a host the addresses and which peers are on its network.
public final class LinkPlatform: SendPlatform, @unchecked Sendable {
    private let addressList: @Sendable () -> [String]
    private let peerAllowed: @Sendable (String, String) -> Bool

    public init(addresses: @escaping @Sendable () -> [String] = { [] }, allowPeer: @escaping @Sendable (String, String) -> Bool = { _, _ in true }) {
        addressList = addresses
        peerAllowed = allowPeer
    }

    public func freeBytes(path: String) -> UInt64 {
        var probe = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
#if os(iOS)
        // The plain figure leaves out what the system clears when it needs room, which is what a big file may take.
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage else { return UInt64.max }
#else
        guard let free = (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity else { return UInt64.max }
#endif
        return UInt64(max(free, 0))
    }

    public func localOffsetSeconds(atMs: Int64) -> Int32 {
        Int32(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: Double(atMs) / 1000)))
    }

    public func addresses() -> [String] {
        addressList()
    }

    public func allowPeer(address: String, local: String) -> Bool {
        peerAllowed(address, local)
    }
}
