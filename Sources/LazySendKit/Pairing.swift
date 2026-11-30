import Foundation
import LazyLinkFfi

public enum PairingError: Error, LocalizedError, Equatable {
    case unreachable
    /// The computer refused: declined, expired, used, closed or too many phones (its own message).
    case refused(String)
    case notKept
    /// The user saw different digits on the two screens, so the short code was never sent.
    case notConfirmed

    public var errorDescription: String? {
        switch self {
        case .unreachable:
            return "Could not reach your PC. Both need to be on the same Wi-Fi, the phone's hotspot or a USB tether."
        case .refused(let message): return message
        case .notKept: return "The pairing could not be saved on this phone."
        case .notConfirmed: return "Cancelled: the digits did not match, so nothing was sent."
        }
    }
}

private final class Comparison: SendMatchConfirm, @unchecked Sendable {
    private let compare: @Sendable (String) async -> Bool

    init(_ compare: @escaping @Sendable (String) async -> Bool) {
        self.compare = compare
    }

    func confirm(matchCode: String) async -> Bool {
        await compare(matchCode)
    }
}

public enum Pairing {
    /// Pairs with the computer in `code`: the connection is pinned to its key from the start, and the computer's user is asked to approve.
    /// The pairing is kept only once its secret is saved.
    public static func pair(_ code: PairingCode, phoneName: String, appVersion: String, platform: String = "ios", store: PcStore) async throws -> PairedPc {
        guard store.secretsAvailable else { throw PairingError.notKept }
        let guest = SendGuestInfo(id: store.phoneId, name: phoneName, platform: platform, appVersion: appVersion)
        let record: SendHostRecord
        do {
            record = try await sendPairWithLink(guest: guest, link: code.uri)
        } catch let failure as SendFailure {
            throw error(failure)
        }
        guard record.id == code.desktopId else { throw LinkError.badResponse }
        return try keep(record, name: code.name, known: code.addresses, guest: guest, store: store)
    }

    /// Pairs with `host` by the short code its screen shows. Its key is not known yet, so it is taken from the first answer and `confirm`
    /// gets the six digits worked out from it and the code: the user checks them against the host's screen, and the code is not sent
    /// unless the answer is yes.
    public static func pair(code typed: String, with host: NearbyHost, phoneName: String, appVersion: String, platform: String,
                            confirm: @escaping @Sendable (String) async -> Bool, store: PcStore) async throws -> PairedPc {
        guard store.secretsAvailable else { throw PairingError.notKept }
        guard let code = ShortCode.normalize(typed) else {
            throw PairingError.refused("A code is 8 letters and digits, like 7KQ2-M9XD.")
        }
        let guest = SendGuestInfo(id: store.phoneId, name: phoneName, platform: platform, appVersion: appVersion)
        let record: SendHostRecord?
        do {
            record = try await sendPairWithCode(guest: guest, addresses: host.addresses, port: UInt16(clamping: host.port), code: code,
                                                confirm: Comparison(confirm))
        } catch let failure as SendFailure {
            throw error(failure)
        }
        guard let met = record else { throw PairingError.notConfirmed }
        guard met.id == host.id else { throw LinkError.badResponse }
        return try keep(met, name: host.name, known: host.addresses, guest: guest, store: store)
    }

    private static func error(_ failure: SendFailure) -> Error {
        switch failure {
        case .Network, .Unexpected: return PairingError.unreachable
        case .Refused(_, _, let reason, _), .Invalid(let reason): return PairingError.refused(reason)
        default: return failure.linkError
        }
    }

    private static func keep(_ record: SendHostRecord, name: String, known: [String], guest: SendGuestInfo, store: PcStore) throws -> PairedPc {
        let shown = DisplayName.clean(record.name)
        let answered = record.lastAddress.map { [$0] } ?? []
        let pc = PairedPc(id: record.id, name: shown.isEmpty ? name : shown, fingerprint: Base64Url.encode(record.fingerprint),
                          addresses: AddressBook.merged(hello: answered, known: known), port: Int(record.port), lastAddress: record.lastAddress)
        do {
            try store.put(pc, secret: record.secret)
        } catch {
            Task { try? await sendForget(host: record, guestId: guest.id) }
            throw PairingError.notKept
        }
        return pc
    }
}
