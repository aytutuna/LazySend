#if os(macOS)
import Foundation
import LazyLinkFfi

/// Another device pairing with the service under test, through the link core as a guest does.
struct PeerRefused: Error {
    var code: String
}

private final class Confirm: SendMatchConfirm, @unchecked Sendable {
    private let ask: @Sendable (String) async -> Bool

    init(_ ask: @escaping @Sendable (String) async -> Bool) {
        self.ask = ask
    }

    func confirm(matchCode: String) async -> Bool {
        await ask(matchCode)
    }
}

enum Peer {
    /// Pairs by the link a code carries; the secret the host handed over.
    @discardableResult
    static func pair(link: String, id: String, name: String, platform: String = "ios") async throws -> String {
        do {
            return try await sendPairWithLink(guest: SendGuestInfo(id: id, name: name, platform: platform, appVersion: "1"), link: link).secret
        } catch SendFailure.Refused(_, let code, _, _) {
            throw PeerRefused(code: code)
        }
    }

    /// Pairs by the short code; false when `confirm` said the digits differ.
    @discardableResult
    static func pair(code: String, port: Int, id: String, name: String, platform: String = "ios",
                     confirm: @escaping @Sendable (String) async -> Bool = { _ in true }) async throws -> Bool {
        do {
            let record = try await sendPairWithCode(guest: SendGuestInfo(id: id, name: name, platform: platform, appVersion: "1"), addresses: ["127.0.0.1"],
                                                    port: UInt16(port), code: code, confirm: Confirm(confirm))
            return record != nil
        } catch SendFailure.Refused(_, let code, _, _) {
            throw PeerRefused(code: code)
        }
    }
}
#endif
