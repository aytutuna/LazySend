import Foundation
import Network
import XCTest
@testable import LazySendKit
@testable import LazySendServer

final class FileNameTests: XCTestCase {
    func testSeparatorsAndControlCharactersBecomeUnderscores() {
        XCTAssertEqual(FileNames.clean("a/b\\c:d\u{07}e.txt"), "a_b_c_d_e.txt")
    }

    func testEmptyAndDotOnlyNamesFallBack() {
        XCTAssertEqual(FileNames.clean(""), "file")
        XCTAssertEqual(FileNames.clean("  . . "), "file")
        XCTAssertEqual(FileNames.clean(nil, fallback: "Phone"), "Phone")
    }

    func testLongNamesKeepTheirExtensionAndFitInBytes() {
        let name = FileNames.clean(String(repeating: "é", count: 300) + ".jpeg")
        XCTAssertTrue(name.hasSuffix(".jpeg"))
        XCTAssertLessThanOrEqual(name.utf8.count, 240)
    }

    func testUniqueAddsANumberBeforeTheExtension() throws {
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: FileManager.default.temporaryDirectory, create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(FileNames.unique(in: folder, name: "a.txt"), "a.txt")
        FileManager.default.createFile(atPath: folder.appendingPathComponent("a.txt").path, contents: nil)
        XCTAssertEqual(FileNames.unique(in: folder, name: "a.txt"), "a (2).txt")
        FileManager.default.createFile(atPath: folder.appendingPathComponent("a (2).txt").path, contents: nil)
        XCTAssertEqual(FileNames.unique(in: folder, name: "a.txt"), "a (3).txt")
        XCTAssertEqual(FileNames.unique(in: folder, name: "noext"), "noext")
    }
}

final class PeerTests: XCTestCase {
    private func host(_ text: String) -> NWEndpoint.Host {
        NWEndpoint.Host(text)
    }

    func testLocalRangesAreAnswered() {
        for address in ["127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.1", "192.168.1.9", "169.254.3.4", "::1", "fe80::1", "fd12::5",
                        "::ffff:192.168.1.9"] {
            XCTAssertTrue(Peers.isLocal(host(address)), address)
        }
    }

    func testOtherAddressesAreNot() {
        for address in ["8.8.8.8", "172.32.0.1", "100.64.1.1", "2001:db8::1", "::ffff:8.8.8.8"] {
            XCTAssertFalse(Peers.isLocal(host(address)), address)
        }
    }

    func testAnOwnSubnetLetsASharedAddressIn() {
        let subnet = Subnet(name: "utun3", address: ipv4ToInt("100.64.1.10")!, prefix: 10)
        XCTAssertTrue(Peers.isAllowed(host("100.100.5.5"), subnets: [subnet]))
        XCTAssertFalse(Peers.isAllowed(host("100.100.5.5"), subnets: []))
        XCTAssertFalse(Peers.isAllowed(host("8.8.8.8"), subnets: [subnet]))
    }

    func testPairingAddressesPutSelfAssignedOnesLastAndStopAtEight() {
        let subnets = [
            Subnet(name: "en1", address: ipv4ToInt("169.254.9.9")!, prefix: 16),
            Subnet(name: "en0", address: ipv4ToInt("192.168.1.5")!, prefix: 24),
            Subnet(name: "bridge100", address: ipv4ToInt("172.20.10.2")!, prefix: 28),
        ]
        XCTAssertEqual(Peers.pairingAddresses(subnets, []), ["192.168.1.5", "172.20.10.2", "169.254.9.9"])
        let many = (1...12).map { Subnet(name: "en\($0)", address: ipv4ToInt("10.0.\($0).1")!, prefix: 24) }
        XCTAssertEqual(Peers.pairingAddresses(many, []).count, 8)
    }
}

final class HostingInterfaceTests: XCTestCase {
    func testAPhoneHostsOnWifiWiredAndHotspotInterfacesOnly() {
        XCTAssertTrue(Subnet6(address: [UInt8](repeating: 1, count: 16), prefix: 64, name: "en0").probeable)
        XCTAssertTrue(Subnet6(address: [UInt8](repeating: 1, count: 16), prefix: 64, name: "bridge100").probeable)
        XCTAssertTrue(Subnet6(address: [UInt8](repeating: 1, count: 16), prefix: 64, name: "ap1").probeable)
        XCTAssertFalse(Subnet6(address: [UInt8](repeating: 1, count: 16), prefix: 64, name: "pdp_ip0").probeable)
        XCTAssertTrue(Subnet(name: "en0", address: 0xC0A8_0105, prefix: 24).probeable)
        XCTAssertFalse(Subnet(name: "pdp_ip0", address: 0x0A00_0001, prefix: 8).probeable)
        XCTAssertFalse(Subnet(name: "utun3", address: 0x6440_0001, prefix: 10).probeable)
    }

    func testTheInterfacesInUseAreFilteredOnAPhoneAndNotOnAComputer() {
        let phone = Peers.hostSubnets(phone: true)
        XCTAssertTrue(phone.allSatisfy { $0.probeable })
        XCTAssertEqual(Peers.hostSubnets(phone: false), LocalNetworks.current())
        XCTAssertTrue(Peers.hostSubnets6(phone: true).allSatisfy { $0.probeable })
#if os(iOS)
        XCTAssertTrue(Peers.onPhone)
#else
        XCTAssertFalse(Peers.onPhone)
#endif
    }
}

final class MatchCodeTests: XCTestCase {
    func testTheMatchCodeVectorAgreesWithTheWindowsServer() {
        let fingerprint = Data((0..<32).map { UInt8($0) })
        XCTAssertEqual(SpkiFingerprint.checkCode(fingerprint), "066 051")
        XCTAssertEqual(SpkiFingerprint.matchCode(fingerprint, shortCode: "7KQ2M9XD"), "987 292")
    }
}

final class ServedConnectionTests: XCTestCase {
    private let wifi = [Subnet(name: "en0", address: 0xC0A8_0105, prefix: 24)]
    private let own: [[UInt8]] = [[192, 168, 1, 5], [0xFE, 0x80, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]]

    private func served(_ peer: String, _ local: String) -> Bool {
        Peers.isServed(peer: peer, local: local, addresses: own, subnets: wifi, subnets6: [])
    }

    func testALoopbackOrHostInterfaceConnectionIsServed() {
        XCTAssertTrue(served("127.0.0.1", "127.0.0.1"))
        XCTAssertTrue(served("192.168.1.9", "192.168.1.5"))
    }

    func testALinkLocalAddressOfAHostInterfaceIsServed() {
        XCTAssertTrue(served("fe80::9", "fe80::102:304:506:708"))
    }

    func testALinkLocalAddressOfAnotherInterfaceIsNot() {
        // pdp_ip and utun interfaces have link-local addresses too, which no host interface owns.
        XCTAssertFalse(served("fe80::9", "fe80::aaaa:bbbb:cccc:dddd"))
    }

    func testAConnectionToAnAddressOfAnotherInterfaceIsNot() {
        XCTAssertFalse(served("10.0.0.8", "100.64.1.2"))
        XCTAssertFalse(served("192.168.1.9", "10.7.7.7"))
    }

    func testAPeerOutsideTheNetworkIsNotServedOnAHostInterface() {
        XCTAssertFalse(served("8.8.8.8", "192.168.1.5"))
    }

    func testTheInterfacesOfThisDeviceAreReadWithoutScopeBytes() {
        for address in Peers.hostInterfaceAddresses(phone: false) where address.count == 16 && address[0] == 0xFE && (address[1] & 0xC0) == 0x80 {
            XCTAssertEqual(Array(address[2...3]), [0, 0])
        }
    }
}
