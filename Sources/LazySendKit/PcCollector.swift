import Foundation
import LazyLinkFfi

/// Takes what one computer has queued for this device, through the link core. A file is written into `<root>/<computer name>/` (a gallery
/// file into `Gallery/YYYY-MM/` under it) and acknowledged once it is whole; the sink hears of each item before that, so what it does with
/// the file (moving it where the person finds it) is done before the computer lets go of it. A text, a link or a failed item reaches the
/// sink the same way. One per computer, kept for as long as the pairing is the same: the core remembers the items it handed over lately,
/// so one the computer lists again after a lost acknowledgement is only acknowledged.
public final class PcCollector: @unchecked Sendable {
    public let hostId: String
    private let store: PcStore
    private let collector: SendCollector
    private let secret: String
    private let fingerprint: Data

    public init(pc: PairedPc, store: PcStore, root: URL, indexDirectory: URL, platform: SendPlatform) throws {
        guard let record = store.hostRecord(pc.id) else {
            throw LinkError.refused(status: 0, code: "keyUnreadable", message: "The key for \(pc.name) cannot be read. Connect to it again.", offset: nil)
        }
        hostId = pc.id
        self.store = store
        secret = record.secret
        fingerprint = record.fingerprint
        collector = try SendCollector(host: record, guestId: store.phoneId, root: root.path, indexDir: indexDirectory.path, platform: platform)
    }

    /// Whether the pairing is still the one this was made for: pairing again replaces the secret.
    public var isCurrent: Bool {
        guard let record = store.hostRecord(hostId) else { return false }
        return record.secret == secret && record.fingerprint == fingerprint
    }

    /// Asks the computer once; with nothing waiting it holds the request open up to `wait` seconds. Returns whether it holds more than one
    /// answer carries, so the caller asks again. A failure leaves the rest queued there.
    public func collect(wait: Int, sink: SendCollectSink) async throws -> Bool {
        do {
            let more = try await withTaskCancellationHandler {
                try await mapped { try await collector.collect(waitSeconds: UInt64(max(wait, 0)), sink: sink) }
            } onCancel: { collector.cancel() }
            store.remember(hostId, learned: await collector.host())
            return more
        } catch {
            store.remember(hostId, learned: await collector.host())
            throw error
        }
    }

    public func cancel() {
        collector.cancel()
    }
}
