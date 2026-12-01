import Foundation
import LazyScanFfi
import LazySendScan
import os

private let modelLog = Logger(subsystem: "LazySend", category: "CornerModel")

/// DocAligner's FastViT-T8 corner model (DocsaidLab/DocAligner 1.1.1, Apache-2.0, see Models/DocAligner-LICENSE.txt) as the
/// scanner reads it: its file is fetched into this target's Models folder by scripts/fetch_docaligner.sh and read when the first
/// photo or frame needs the model, on whichever queue that is, not where the scanner is made. The Rust core runs it on ONNX
/// Runtime, on Core ML where there is one.
public final class BundledModel: ModelSource, @unchecked Sendable {
    static let fileName = "fastvit_t8_h_e_bifpn_256_fp32"

    /// The model's file; nil when it was not fetched.
    public static let url: URL? = Bundle.module.url(forResource: fileName, withExtension: "onnx", subdirectory: "Models")

    public static var isAvailable: Bool { url != nil }

    public init() {}

    public func model() throws -> Data {
        guard let url = BundledModel.url else { throw ScanError.Model(reason: "the corner model is not in this build") }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw ScanError.Model(reason: error.localizedDescription)
        }
    }
}

public enum Scanners {
    /// The scanner, with the corner model when this build has its file; without it pages are cut by hand. `library` names
    /// the ONNX Runtime library to load where the Rust core loads it by path (the Mac), and is not looked at where it is
    /// linked in (the iPhone).
    public static func make(library: String = "") -> LazyScanFfi.Scanner {
        guard BundledModel.isAvailable else {
            modelLog.error("The corner model is not in this build")
            return LazyScanFfi.Scanner()
        }
        return LazyScanFfi.Scanner.withModel(source: BundledModel(), ortLibrary: library, threads: 2)
    }
}
