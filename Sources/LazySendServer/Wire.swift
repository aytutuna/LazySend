import Foundation
import LazySendKit

public enum Limits {
    public static let maxUrlLength = 8192
    public static let maxSourceIdLength = 256
    public static let minFree: Int64 = 1024 * 1024 * 1024
    public static let maxOutboxItemsPerDevice = 1000
    public static let maxDevices = 16
}

enum ItemKind {
    static let text = "text"
    static let link = "link"
    static let file = "file"
}

/// An id the link core gives an item: 32 lowercase hexadecimal characters. A part file is `<item id>.part`, and only a name of this shape counts as
/// one: a finished file somebody sent under a name like `archive01.part` is theirs, and is never taken for a part and deleted.
public func isItemId(_ id: String) -> Bool {
    id.utf8.count == 32 && id.utf8.allSatisfy { ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9")) || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f")) }
}

public func isValidId(_ id: String?) -> Bool {
    guard let id = id, (8...64).contains(id.utf8.count) else { return false }
    return id.utf8.allSatisfy { byte in
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "_"):
            return true
        default:
            return false
        }
    }
}

func newId() -> String {
    UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
}

func isAcceptableLink(_ url: String?) -> Bool {
    guard let url = url, !url.isEmpty, url.count <= Limits.maxUrlLength, let parsed = URL(string: url),
          let scheme = parsed.scheme?.lowercased() else { return false }
    return (scheme == "http" || scheme == "https") && parsed.host?.isEmpty == false
}
