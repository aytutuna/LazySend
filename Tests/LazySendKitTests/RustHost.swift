import Foundation
import LazyLinkFfi
@testable import LazySendKit

/// What a host in the tests heard and decides.
final class Recorder: SendHostEvents, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [SendReceivedText] = []
    private var files: [SendReceivedFile] = []
    private var asked: [String] = []
    private var allow = true

    var approves: Bool {
        get { lock.lock(); defer { lock.unlock() }; return allow }
        set { lock.lock(); allow = newValue; lock.unlock() }
    }

    var receivedTexts: [SendReceivedText] { lock.lock(); defer { lock.unlock() }; return texts }
    var receivedFiles: [SendReceivedFile] { lock.lock(); defer { lock.unlock() }; return files }
    var digitsAsked: [String] { lock.lock(); defer { lock.unlock() }; return asked }

    func approvePairing(guestId: String, guestName: String, platform: String, matchCode: String) async -> Bool {
        lock.lock()
        asked.append(matchCode)
        let answer = allow
        lock.unlock()
        return answer
    }

    func devicePaired(device: SendDevice) {}

    func deviceRemoved(device: SendDevice) {}

    func textReceived(item: SendReceivedText) {
        lock.lock()
        texts.append(item)
        lock.unlock()
    }

    func fileReceived(file: SendReceivedFile) {
        lock.lock()
        files.append(file)
        lock.unlock()
    }

    func approvalSettled(guestId: String) {}
}

/// A host of the link core in this process on loopback, the computer a guest under test is paired with.
final class RustHost: @unchecked Sendable {
    let host: SendHost
    let events = Recorder()
    let root: URL
    let port: Int

    init(name: String = "Studio Mac") async throws {
        root = try temporaryFolder()
        host = try await SendHost.open(
            settings: SendHostSettings(stateDir: root.appendingPathComponent("state").path, receiveRoot: root.appendingPathComponent("received").path, name: name),
            identity: try SendIdentity.generate(name: name), platform: LinkPlatform(addresses: { ["127.0.0.1"] }), events: events)
        port = Int(try await host.start(port: 0))
    }

    var received: URL { root.appendingPathComponent("received", isDirectory: true) }

    /// The link a guest scans, for a pairing opened now.
    func pairingLink() throws -> String {
        try host.openPairing(addresses: ["127.0.0.1"]).link
    }

    func stop() async {
        await host.stop()
        try? FileManager.default.removeItem(at: root)
    }
}

/// The guest side of the tests: a store of paired computers with its secrets in memory.
func guestStore(_ folder: URL) -> PcStore {
    PcStore(file: folder.appendingPathComponent("pcs.json"), secrets: MemorySecrets())
}

func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

let quiet = Discovery(announced: { _ in [:] }, subnets: { [] }, probe: { _, _ in [] })
