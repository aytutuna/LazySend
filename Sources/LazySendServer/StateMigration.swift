import Foundation

/// Takes the state the Swift link kept (the paired devices, the received texts, what waits for them, the files being received and
/// the gallery ids) into the folder of the Rust link core. Both name their fields alike; the Swift files hold times as ISO text and
/// the Rust ones as milliseconds. The Swift files stay where they are. A run writes every file first and `migrated.txt` last, so one
/// that stopped half way starts again from the same Swift files, and a run after that does nothing. The bookmarks of queued files go
/// to `bookmarks.json` (the Mac needs them to open a file after a restart; the core does not know them).
public enum StateMigration {
    public static let marker = "migrated.txt"

    private static let deviceTimes = ["paired", "lastSeen"]
    private static let historyTimes = ["received"]
    private static let outboxTimes = ["queued", "taken"]
    private static let incomingTimes = ["modified", "started", "finished"]

    public static func isDone(_ rust: URL) -> Bool {
        FileManager.default.fileExists(atPath: rust.appendingPathComponent(marker).path)
    }

    public static func toRust(from paths: SendPaths, to rust: URL) throws {
        guard !isDone(rust) else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: rust, withIntermediateDirectories: true)
        try convert(paths.devicesFile, rust.appendingPathComponent("devices.json"), list: "devices", times: deviceTimes)
        try convert(paths.historyFile, rust.appendingPathComponent("history.json"), list: "items", times: historyTimes)
        try convert(paths.outboxFile, rust.appendingPathComponent("outbox.json"), list: "items", times: outboxTimes, bookmarks: rust.appendingPathComponent("bookmarks.json"))
        try convertEach(paths.incomingDirectory, rust.appendingPathComponent("incoming", isDirectory: true), times: incomingTimes)
        try merge(paths.indexDirectory, rust.appendingPathComponent("index", isDirectory: true))
        try write(Data("1".utf8), to: rust.appendingPathComponent(marker))
    }

    private static func convert(_ from: URL, _ to: URL, list: String, times: [String], bookmarks: URL? = nil) throws {
        guard var root = read(from) else { return }
        var kept: [String: String] = [:]
        if var items = root[list] as? [[String: Any]] {
            for index in items.indices {
                change(&items[index], times)
                if bookmarks != nil, let id = items[index]["id"] as? String, let data = items[index]["bookmark"] as? String { kept[id] = data }
                items[index]["bookmark"] = nil
            }
            root[list] = items
        }
        try write(JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]), to: to)
        if let bookmarks = bookmarks, !kept.isEmpty { try write(JSONSerialization.data(withJSONObject: kept, options: [.sortedKeys]), to: bookmarks) }
    }

    /// Each *.json of `from` into `to`, which is emptied of such files first.
    private static func convertEach(_ from: URL, _ to: URL, times: [String]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: to, withIntermediateDirectories: true)
        for name in (try? fm.contentsOfDirectory(atPath: to.path)) ?? [] where name.hasSuffix(".json") {
            try fm.removeItem(at: to.appendingPathComponent(name))
        }
        for name in (try? fm.contentsOfDirectory(atPath: from.path)) ?? [] where name.hasSuffix(".json") {
            guard var item = read(from.appendingPathComponent(name)) else { continue }
            change(&item, times)
            try write(JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]), to: to.appendingPathComponent(name))
        }
    }

    /// The ids of every file of `from` added to the same file of `to`.
    private static func merge(_ from: URL, _ to: URL) throws {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: from.path) else { return }
        try fm.createDirectory(at: to, withIntermediateDirectories: true)
        for name in names where name.hasSuffix(".txt") {
            let target = to.appendingPathComponent(name)
            let have = Set(((try? String(contentsOf: target, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
            var seen = have
            let added = ((try? String(contentsOf: from.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n")
                .map(String.init).filter { seen.insert($0).inserted }
            guard !added.isEmpty else { continue }
            let old = (try? Data(contentsOf: target)) ?? Data()
            let separator = old.isEmpty || old.last == 10 ? Data() : Data("\n".utf8)
            try write(old + separator + Data(added.map { $0 + "\n" }.joined().utf8), to: target)
        }
    }

    private static func change(_ item: inout [String: Any], _ fields: [String]) {
        for field in fields {
            if let text = item[field] as? String, let time = milliseconds(text) { item[field] = time }
        }
    }

    static func milliseconds(_ text: String) -> Int64? {
        let plain = ISO8601DateFormatter()
        let fractions = ISO8601DateFormatter()
        fractions.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = plain.date(from: text) ?? fractions.date(from: text) else { return nil }
        return Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func read(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Written whole to a temporary file, flushed to the disk and renamed, so a crash leaves the old file or the new one.
    private static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let temp = URL(fileURLWithPath: url.path + ".tmp")
        fm.createFile(atPath: temp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temp)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? fm.removeItem(at: temp)
            throw error
        }
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: url)
        }
    }

    /// The records of files still coming in keep the absolute folder they go to, and the container of an iPhone app can move between
    /// launches. A record whose folder is not there is moved to the same place under `receiveRoot` when its path runs through a folder of
    /// that name (Documents), and dropped otherwise, so the guest sends the file again instead of the core writing into a path that is gone.
    static func relocateIncoming(in rust: URL, receiveRoot: URL) {
        let fm = FileManager.default
        let folder = rust.appendingPathComponent("incoming", isDirectory: true)
        let anchor = receiveRoot.lastPathComponent
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".json") {
            let file = folder.appendingPathComponent(name)
            guard var record = read(file), record["done"] as? Bool != true, let directory = record["directory"] as? String,
                  !fm.fileExists(atPath: directory) else { continue }
            let parts = directory.split(separator: "/").map(String.init)
            guard let at = parts.lastIndex(of: anchor) else {
                try? fm.removeItem(at: file)
                continue
            }
            let moved = parts[(at + 1)...].reduce(receiveRoot) { $0.appendingPathComponent($1, isDirectory: true) }
            record["directory"] = moved.path
            if let path = record["path"] as? String { record["path"] = moved.appendingPathComponent((path as NSString).lastPathComponent).path }
            if let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) { try? write(data, to: file) }
        }
    }
}
