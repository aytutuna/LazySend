import CryptoKit
import Foundation

/// Where the app keeps its files. Everything but the received files lives under `root`.
public struct SendPaths: Sendable {
    public var root: URL
    public var defaultReceiveRoot: URL

    public init(root: URL, defaultReceiveRoot: URL) {
        self.root = root
        self.defaultReceiveRoot = defaultReceiveRoot
    }

    var devicesFile: URL { root.appendingPathComponent("devices.json") }
    var settingsFile: URL { root.appendingPathComponent("settings.json") }
    var historyFile: URL { root.appendingPathComponent("history.json") }
    var incomingDirectory: URL { root.appendingPathComponent("incoming", isDirectory: true) }
    var indexDirectory: URL { root.appendingPathComponent("index", isDirectory: true) }
    /// The gallery files received as a guest, apart from what phones sent to this computer as a host.
    var guestIndexDirectory: URL { root.appendingPathComponent("guest-index", isDirectory: true) }
    var outboxFile: URL { root.appendingPathComponent("outbox.json") }
    /// Where the Rust link core keeps what it remembers between runs.
    public var rustDirectory: URL { root.appendingPathComponent("rust", isDirectory: true) }
}

struct SettingsFile: Codable {
    var receiveFolder = ""
    var receiveBookmark: Data?
    var copyTextToClipboard = false
}

public final class SendSettings: @unchecked Sendable {
    let paths: SendPaths
    private let lock = NSLock()
    private var file: SettingsFile
    /// Told the receive folder in use after each change, so the link core files what arrives from now on there.
    var didChangeReceiveRoot: ((URL) -> Void)?

    public init(paths: SendPaths) {
        self.paths = paths
        file = JsonFile.load(SettingsFile.self, from: paths.settingsFile) ?? SettingsFile()
    }

    /// The folder received files go under, one folder per phone inside it.
    public var receiveRoot: URL {
        lock.lock()
        defer { lock.unlock() }
        return file.receiveFolder.isEmpty ? paths.defaultReceiveRoot : URL(fileURLWithPath: file.receiveFolder, isDirectory: true)
    }

    public var receiveBookmark: Data? {
        lock.lock()
        defer { lock.unlock() }
        return file.receiveBookmark
    }

    public var isDefaultReceiveRoot: Bool {
        lock.lock()
        defer { lock.unlock() }
        return file.receiveFolder.isEmpty
    }

    /// A folder the user chose, with the bookmark that opens it again after a restart; nil for the default.
    public func setReceiveRoot(_ folder: URL?, bookmark: Data? = nil) {
        lock.lock()
        defer { lock.unlock() }
        file.receiveFolder = folder?.path ?? ""
        file.receiveBookmark = folder == nil ? nil : bookmark
        JsonFile.save(file, to: paths.settingsFile)
        didChangeReceiveRoot?(file.receiveFolder.isEmpty ? paths.defaultReceiveRoot : URL(fileURLWithPath: file.receiveFolder, isDirectory: true))
    }

    public var copyTextToClipboard: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return file.copyTextToClipboard
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            file.copyTextToClipboard = newValue
            JsonFile.save(file, to: paths.settingsFile)
        }
    }
}

/// JSON files written whole through a temporary file, so a crash leaves the old one or the new one.
enum JsonFile {
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// The file's value; nil when there is none, and a file that does not read is kept as .bad.
    static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let value = try? decoder().decode(T.self, from: data) { return value }
        let bad = URL(fileURLWithPath: url.path + ".bad")
        try? FileManager.default.removeItem(at: bad)
        try? FileManager.default.moveItem(at: url, to: bad)
        return nil
    }

    @discardableResult
    static func save<T: Encodable>(_ value: T, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temp = URL(fileURLWithPath: url.path + ".tmp")
            try encoder().encode(value).write(to: temp)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: url)
            }
            return true
        } catch {
            return false
        }
    }
}

/// Names from phones made safe as file and folder names.
public enum FileNames {
    static let maxBytes = 240

    // A right-to-left override makes "invoice\u{202E}fdp.exe" read as "invoiceexe.pdf".
    private static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
        [0x061C, 0x200E, 0x200F].contains(scalar.value) || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }

    /// A name that can be created: separators, ':' and control characters become '_', leading and trailing dots
    /// and spaces go, and the stem is cut so the whole is at most `maxBytes` UTF-8 bytes (room for " (2)").
    public static func clean(_ name: String?, fallback: String = "file") -> String {
        var text = ""
        for scalar in (name ?? "").unicodeScalars {
            let bad = scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || isBidiControl(scalar) || "/\\:".unicodeScalars.contains(scalar)
            text.unicodeScalars.append(bad ? "_" : scalar)
        }
        var kept = Array(text.trimmingCharacters(in: .whitespaces).unicodeScalars)
        while let last = kept.last, last == "." || last == " " { kept.removeLast() }
        var cleaned = String(String.UnicodeScalarView(kept.drop(while: { $0 == "." })))
        if cleaned.isEmpty { cleaned = fallback }
        let ns = cleaned as NSString
        var ext = ns.pathExtension.isEmpty ? "" : "." + ns.pathExtension
        var stem = ext.isEmpty ? cleaned : ns.deletingPathExtension
        if stem.isEmpty { (stem, ext) = (cleaned, "") }
        if ext.utf8.count > 32 { ext = "" }
        var budget = maxBytes - ext.utf8.count
        var cut = String.UnicodeScalarView()
        for scalar in stem.unicodeScalars {
            let size = scalar.value < 0x80 ? 1 : scalar.value < 0x800 ? 2 : scalar.value < 0x10000 ? 3 : 4
            if size > budget { break }
            budget -= size
            cut.append(scalar)
        }
        var tail = Array(cut)
        while let last = tail.last, last == "." || last == " " { tail.removeLast() }
        stem = String(String.UnicodeScalarView(tail))
        return (stem.isEmpty ? fallback : stem) + ext
    }

    /// Whether `directory` already holds this file, as `name`, `name (2)` and so on, with the same size and, when `sha256` is
    /// given, the same content. A library file that is already there is noted, not saved twice.
    static func hasCopy(in directory: URL, name: String, size: Int64, sha256: String?) -> Bool {
        let ns = name as NSString
        let ext = ns.pathExtension.isEmpty ? "" : "." + ns.pathExtension
        let stem = ext.isEmpty ? name : ns.deletingPathExtension
        let fm = FileManager.default
        var candidate = name
        var n = 2
        while fm.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            let url = directory.appendingPathComponent(candidate)
            if let length = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, length.int64Value == size {
                guard let wanted = sha256 else { return true }
                if let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                   SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == wanted {
                    return true
                }
            }
            candidate = "\(stem) (\(n))\(ext)"
            n += 1
        }
        return false
    }

    /// The first of `name`, `name (2)`, `name (3)`... that does not exist in `directory`.
    static func unique(in directory: URL, name: String) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension.isEmpty ? "" : "." + ns.pathExtension
        let stem = ext.isEmpty ? name : ns.deletingPathExtension
        var candidate = name
        var n = 2
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = "\(stem) (\(n))\(ext)"
            n += 1
        }
        return candidate
    }
}
