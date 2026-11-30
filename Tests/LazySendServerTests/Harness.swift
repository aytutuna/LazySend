import CryptoKit
import Foundation
import Security
import XCTest
@testable import LazySendKit
@testable import LazySendServer

// The real link service on loopback with a temporary folder for everything it keeps. Its certificate is the test-only PKCS#12 in
// Fixtures (password "test"). Guests talk to it through the link core as the apps do.

final class Harness: @unchecked Sendable {
    let root: URL
    let paths: SendPaths
    private(set) var service: LinkService
    private(set) var port = 0
    var approve: @Sendable (PairRequest) async -> Bool = { _ in true }

    var received: URL { paths.defaultReceiveRoot }

    init() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lazysend-server-" + UUID().uuidString, isDirectory: true)
        paths = SendPaths(root: root.appendingPathComponent("state"), defaultReceiveRoot: root.appendingPathComponent("received"))
        service = try Harness.makeService(paths)
        try await begin()
    }

    private static func makeService(_ paths: SendPaths) throws -> LinkService {
        try LinkService(paths: paths, identity: try identity(), name: "Test Mac", platform: LinkPlatform(addresses: { ["127.0.0.1"] }))
    }

    private func begin(port wanted: Int = 0) async throws {
        let approve = self.approve
        service.router.approvePairingMatching = { request, _ in await approve(request) }
        port = try await service.start(port: wanted)
    }

    /// Stops the server and starts a new one on the same folders, as a restart of the app would.
    func restart() async throws {
        let before = port
        await service.stop()
        service = try Harness.makeService(paths)
        try await begin(port: before)
    }

    func tearDown() async {
        await service.stop()
        try? FileManager.default.removeItem(at: root)
    }

    /// Opens a pairing and gives the code a guest scans.
    func pairingCode() throws -> PairingCode {
        try PairingCode.parse(try service.openPairing(addresses: ["127.0.0.1"]).uri)
    }

    static func fixture(_ name: String, _ ext: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try Data(contentsOf: url)
    }

    static func identity() throws -> SecIdentity {
        var options: [String: Any] = [kSecImportExportPassphrase as String: "test"]
        if #available(macOS 15.0, iOS 15.0, *) { options[kSecImportToMemoryOnly as String] = true }
        var items: CFArray?
        let status = SecPKCS12Import(try fixture("test-server", "p12") as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let identity = first[kSecImportItemIdentity as String] else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return identity as! SecIdentity
    }
}

func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func bytes(_ count: Int, seed: UInt8 = 7) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
}

/// The month folder of a gallery file taken at `date`, as the link core names it: the local zone's year and month.
func month(_ date: Date) -> String {
    let parts = Calendar.current.dateComponents([.year, .month], from: date)
    return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
}

/// A poll that waits for a condition, which the link core's events and the poller reach on their own threads.
func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    func save(_ data: Data, for key: String) throws {
        lock.lock()
        items[key] = data
        lock.unlock()
    }

    func load(for key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return items[key]
    }

    func delete(for key: String) throws {
        lock.lock()
        items[key] = nil
        lock.unlock()
    }
}
