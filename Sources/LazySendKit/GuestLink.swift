import Foundation
import LazyLinkFfi

private final class ByteReport: SendProgress, @unchecked Sendable {
    private let report: @Sendable (Int64) -> Void

    init(_ report: @escaping @Sendable (Int64) -> Void) {
        self.report = report
    }

    func progress(bytes: UInt64) {
        report(Int64(clamping: bytes))
    }
}

/// What this device sends to the computers it is paired with, through the link core: a session per call, on the addresses kept for the
/// computer. The core connects again by itself when the network drops and carries a file on from where the computer says it stands, by
/// the id of the send. What the core learned of the computer (the address that answered) is kept whatever the send came to.
public final class GuestLink: @unchecked Sendable {
    public let store: PcStore
    public let connector: PcConnector

    public init(store: PcStore, connector: PcConnector) {
        self.store = store
        self.connector = connector
    }

    /// A session for the computer with what is kept of it now.
    public func session(for pc: PairedPc) throws -> SendSession {
        guard let record = store.hostRecord(pc.id) else {
            throw LinkError.refused(status: 0, code: "keyUnreadable", message: "The key for \(pc.name) cannot be read. Connect to it again.", offset: nil)
        }
        return try SendSession(host: record, guestId: store.phoneId)
    }

    /// Runs `body` on a session. A cancelled task cuts the call off where it stands.
    public func withSession<T>(_ pc: PairedPc, _ body: (SendSession) async throws -> T) async throws -> T {
        let session = try session(for: pc)
        do {
            let result = try await withTaskCancellationHandler { try await mapped { try await body(session) } } onCancel: { session.cancel() }
            store.remember(pc.id, learned: await session.host())
            return result
        } catch {
            store.remember(pc.id, learned: await session.host())
            throw error
        }
    }

    /// A text or a link (what `ItemRequest.note` made of it). The send id of the note names the send, so the same row sent again after a restart is stored once.
    @discardableResult
    public func send(_ note: ItemRequest, to pc: PairedPc) async throws -> Bool {
        let clip = note.clip == true
        let state = try await withSession(pc) { session in
            if note.kind == "link", let url = note.url {
                return try await session.sendLinkAs(url: url, clip: clip, sendId: note.sendId)
            }
            return try await session.sendTextAs(text: note.text ?? "", clip: clip, sendId: note.sendId)
        }
        return state.duplicate
    }

    /// A file, named by the last part of its path. `sendId` marks the send, so a repeat of it after a drop (or a restart) goes on where the
    /// computer has it; `onProgress` gets the bytes the computer is known to have. Returns whether the computer had the send already.
    @discardableResult
    public func sendFile(at url: URL, mime: String?, modified: Date? = nil, sendId: String? = nil, clip: Bool? = nil, sourceId: String? = nil,
                         to pc: PairedPc, onProgress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> Bool {
        let options = SendFileOptions(sourceId: sourceId, modifiedMs: modified.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) },
                                      sendId: sendId, clip: clip == true, mime: mime)
        let state = try await withSession(pc) { session in
            try await session.sendFile(path: url.path, options: options, progress: ByteReport(onProgress))
        }
        return state.duplicate
    }

    /// The library ids the computer does not have yet.
    public func galleryMissing(_ ids: [String], for pc: PairedPc) async throws -> [String] {
        try await withSession(pc) { session in
            var missing: [String] = []
            var start = 0
            while start < ids.count {
                let end = min(start + LinkProtocol.galleryBatch, ids.count)
                missing += try await session.galleryMissing(ids: Array(ids[start..<end]))
                start = end
            }
            return missing
        }
    }

    /// Tells the computer to forget this device; false when it cannot be asked now.
    @discardableResult
    public func forget(_ pc: PairedPc) async -> Bool {
        guard let record = store.hostRecord(pc.id) else { return false }
        do {
            try await sendForget(host: record, guestId: store.phoneId)
            return true
        } catch {
            return false
        }
    }
}
