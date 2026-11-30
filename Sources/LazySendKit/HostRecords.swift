import Foundation
import LazyLinkFfi

extension PcStore {
    /// The computer as the link core wants it, with the secret from the keychain; nil when its key or secret cannot be read.
    public func hostRecord(_ id: String) -> SendHostRecord? {
        guard let pc = get(id), pc.pin.count == 32, let secret = secret(for: id) else { return nil }
        return SendHostRecord(id: pc.id, name: pc.name, fingerprint: pc.pin, addresses: pc.addresses.filter { !$0.contains("%") },
                              port: UInt16(clamping: pc.port), lastAddress: pc.lastAddress, secret: secret)
    }

    /// Keeps what the core learned of a computer: the address that answered, the ones it lists and its port.
    public func remember(_ id: String, learned: SendHostRecord) {
        update(id) {
            let answered = learned.lastAddress.map { [$0] } ?? []
            $0.addresses = AddressBook.merged(hello: answered + learned.addresses, known: $0.addresses)
            if let last = learned.lastAddress { $0.lastAddress = last }
            $0.port = Int(learned.port)
        }
    }
}
