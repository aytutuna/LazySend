import Foundation
@testable import LazySendKit
@testable import LazySendServer

/// A photo library of small files made on demand, counting how many were exported.
final class FakeLibrary: @unchecked Sendable {
    private let lock = NSLock()
    private let folder: URL
    private var exported = 0
    var assets: [(id: String, name: String, taken: Date?)]
    /// Sizes the assets claim; 3 for the rest.
    var sizes: [String: Int64] = [:]
    /// How many more exports of an asset fail.
    var failures: [String: Int] = [:]

    init(folder: URL, count: Int) {
        self.folder = folder
        assets = (1...count).map { ("asset-\($0)#photo", "IMG_\($0).jpg", Date(timeIntervalSince1970: 1_615_809_600 + Double($0))) }
    }

    var exports: Int {
        lock.lock()
        defer { lock.unlock() }
        return exported
    }

    func items() -> [GalleryItem] {
        assets.map { asset in
            GalleryItem(sourceId: asset.id, name: asset.name, mime: "image/jpeg", modified: asset.taken, sizeHint: sizes[asset.id] ?? 3) { [self] in
                lock.lock()
                exported += 1
                let failing = failures[asset.id] ?? 0
                if failing > 0 { failures[asset.id] = failing - 1 }
                lock.unlock()
                if failing > 0 { throw CocoaError(.fileReadUnknown) }
                let temp = folder.appendingPathComponent("export-" + UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                let file = temp.appendingPathComponent("original")
                try Data(repeating: 1, count: Int(sizes[asset.id] ?? 3)).write(to: file)
                return ExportedFile(url: file, size: 3, cleanup: { try? FileManager.default.removeItem(at: temp) })
            }
        }
    }
}
