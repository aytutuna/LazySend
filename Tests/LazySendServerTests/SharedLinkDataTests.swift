import CryptoKit
import Foundation
import XCTest
@testable import LazySendKit
@testable import LazySendServer

// Reads testdata/link, the phone link's shared test data, and checks this code base against every case in it.

private typealias Json = [String: Any]

private func loadFile(_ file: String) throws -> Json {
    var folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    while !FileManager.default.fileExists(atPath: folder.appendingPathComponent("testdata/link/\(file)").path) {
        let parent = folder.deletingLastPathComponent()
        guard parent != folder else { throw CocoaError(.fileNoSuchFile) }
        folder = parent
    }
    let data = try Data(contentsOf: folder.appendingPathComponent("testdata/link/\(file)"))
    return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? Json)
}

private struct DataError: Error, CustomStringConvertible {
    var description: String
}

private func list(_ json: Json, _ key: String) throws -> [Json] {
    guard let items = json[key] as? [Json], !items.isEmpty else { throw DataError(description: "\(key) is missing, empty or not a list of objects") }
    return items
}

private func string(_ json: Json, _ key: String) -> String? { json[key] as? String }

private func int(_ value: Any?) throws -> Int {
    guard let number = value as? NSNumber, !isBool(number) else { throw DataError(description: "\(String(describing: value)) is not a number") }
    return number.intValue
}

private func int64(_ value: Any?) throws -> Int64 {
    guard let number = value as? NSNumber, !isBool(number) else { throw DataError(description: "\(String(describing: value)) is not a number") }
    return number.int64Value
}

private func pattern(_ from: Int64, _ to: Int64) -> Data {
    Data([UInt8](unsafeUninitializedCapacity: Int(to - from)) { buffer, count in
        for i in 0..<Int(to - from) { buffer[i] = UInt8((from + Int64(i)) % 251) }
        count = Int(to - from)
    })
}

private func hasSeparatorOrControl(_ text: String) -> Bool {
    for scalar in text.unicodeScalars {
        let value = scalar.value
        if value < 0x20 || (0x7F...0x9F).contains(value) { return true }
        if value == 0x2F || value == 0x5C || value == 0x3A { return true }
    }
    return false
}

private func isBool(_ value: Any) -> Bool {
    guard let number = value as? NSNumber else { return false }
    return CFGetTypeID(number) == CFBooleanGetTypeID()
}

private func same(_ expected: Any, _ actual: Any?) -> Bool {
    if expected is NSNull { return actual == nil }
    if let text = expected as? String { return actual as? String == text }
    if isBool(expected) { return actual as? Bool == (expected as? NSNumber)?.boolValue }
    if let number = expected as? NSNumber {
        if actual is String || actual is Bool || actual == nil { return false }
        return (actual as? NSNumber)?.int64Value == number.int64Value || (actual as? Int64) == number.int64Value || (actual as? Int) == number.intValue
    }
    if let items = expected as? [String] { return actual as? [String] == items }
    return false
}

final class SharedLinkDataTests: XCTestCase {
    func testPairingCodesAreReadAsTheDataSays() throws {
        for c in try list(try loadFile("pairing-uris.json"), "cases") {
            let name = string(c, "name")!
            let result = string(c, "result")!
            let uri = string(c, "uri")!
            do {
                let read = try PairingCode.parse(uri)
                guard result == "ok" else { XCTFail("\(name): expected \(result), got a code"); continue }
                let p = c["pairing"] as! Json
                XCTAssertEqual(read.desktopId, string(p, "desktopId"), name)
                XCTAssertEqual(read.name, string(p, "name"), name)
                XCTAssertEqual(read.fingerprint, string(p, "fingerprint"), name)
                XCTAssertEqual(read.port, try int(p["port"]), name)
                XCTAssertEqual(read.token, string(p, "token"), name)
                XCTAssertEqual(read.addresses, p["addresses"] as? [String], name)
                XCTAssertEqual(read.checkCode, string(p, "checkCode"), name)
                XCTAssertEqual(try PairingCode.parse(read.uri), read, "\(name): writing and reading again gives another code")
            } catch let error as PairingCodeError {
                XCTAssertEqual(String(describing: error.problem).lowercased(), result.lowercased(), name)
            }
        }
    }

    func testCheckCodesMatch() throws {
        for c in try list(try loadFile("check-codes.json"), "cases") {
            let fingerprint = Data((c["fingerprint"] as! [NSNumber]).map { UInt8($0.intValue) })
            XCTAssertEqual(SpkiFingerprint.checkCode(fingerprint), string(c, "checkCode"))
            XCTAssertEqual(SpkiFingerprint.matchCode(fingerprint, shortCode: string(c, "shortCode")!), string(c, "matchCode"))
        }
    }

    func testNamesAndIdsAreMadeSafeAsTheDataSays() throws {
        let data = try loadFile("names.json")
        let maxBytes = try int(data["maxFileNameBytes"])
        for c in try list(data, "cleanFileName") {
            let name = c["name"] as? String
            let clean = FileNames.clean(name)
            let label = "\"\(name ?? "nothing")\" became \"\(clean)\""
            XCTAssertTrue(!clean.isEmpty && clean.utf8.count <= maxBytes, "\(label): empty or too long")
            XCTAssertFalse(hasSeparatorOrControl(clean), "\(label): a separator or control character is left")
            XCTAssertFalse(clean.hasSuffix(".") || clean.hasSuffix(" "), "\(label): ends with a dot or space")
            if let keep = string(c, "keep") { XCTAssertTrue(clean.hasSuffix(keep), "\(label): lost \(keep)") }
            if let exact = string(c, "exact") { XCTAssertEqual(clean, exact, label) }
        }
        for id in data["validIds"] as! [String] { XCTAssertTrue(isValidId(id), "id \(id) refused") }
        for id in data["invalidIds"] as! [String] { XCTAssertFalse(isValidId(id), "id \(id) accepted") }
    }
}
