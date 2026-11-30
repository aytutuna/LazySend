// swift-tools-version: 6.0
import PackageDescription

// LazySendKit is the phone side of the link and needs Foundation and Network only, so the
// Mac app can use it too. LazySendIOS holds the iPhone's views and services (every file is wrapped in
// `#if os(iOS)`); ios/project.yml starts it from a thin app target. LazySendServer is the host side of
// the link, which the Mac and the iPhone both run, and LazySendMac the Mac app's views and services (every file
// is wrapped in `#if os(macOS)`); mac/project.yml starts it the same way. LazySendScan is the iPhone scan mode's page
// pipeline (finding the page, perspective, filters, the PDF) in plain Foundation and CoreGraphics, so macOS CI can test it;
// LazySendScanModel runs its corner model (DocAligner's FastViT-T8) on ONNX Runtime (MIT), kept in Vendor/onnxruntime.
// The code stays in the Swift 5 language mode.
let package = Package(
    name: "LazySend",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "LazySendKit", targets: ["LazySendKit"]),
        .library(name: "LazySendIOS", targets: ["LazySendIOS"]),
        .library(name: "LazySendServer", targets: ["LazySendServer"]),
        .library(name: "LazySendMac", targets: ["LazySendMac"]),
    ],
    dependencies: [
        .package(path: "Vendor/onnxruntime"),
    ],
    targets: [
        // The Rust link core: scripts/rust_link_apple.sh builds the XCFramework and its Swift bindings into .scratch/rust-link-apple.
        .binaryTarget(name: "lazy_link_ffiFFI", path: ".scratch/rust-link-apple/LazyLinkFfi.xcframework"),
        .target(
            name: "LazyLinkFfi",
            dependencies: ["lazy_link_ffiFFI"],
            path: ".scratch/rust-link-apple/Swift",
            resources: [.copy("RUST-THIRD-PARTY-NOTICES.txt")],
            linkerSettings: [.linkedFramework("Security"), .linkedFramework("CoreFoundation"), .linkedLibrary("iconv")]
        ),
        .target(name: "LazySendKit", dependencies: ["LazyLinkFfi"], path: "Sources/LazySendKit"),
        .target(name: "LazySendScan", path: "Sources/LazySendScan"),
        .target(
            name: "LazySendScanModel",
            dependencies: ["LazySendScan", .product(name: "onnxruntime", package: "onnxruntime")],
            path: "Sources/LazySendScanModel",
            // The model (scripts/fetch_docaligner.sh); the folder holds only the licences until it is fetched.
            resources: [.copy("Models")]
        ),
        .target(name: "LazySendIOS", dependencies: ["LazySendKit", "LazySendServer", "LazySendScan", "LazySendScanModel"], path: "Sources/LazySendIOS"),
        .target(name: "LazySendServer", dependencies: ["LazySendKit", "LazyLinkFfi"], path: "Sources/LazySendServer"),
        .target(name: "LazySendMac", dependencies: ["LazySendKit", "LazySendServer"], path: "Sources/LazySendMac"),
        .testTarget(
            name: "LazySendKitTests",
            dependencies: ["LazySendKit"],
            path: "Tests/LazySendKitTests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "LazySendScanTests",
            dependencies: ["LazySendScan"],
            path: "Tests/LazySendScanTests"
        ),
        // The corner model on the page photos in Tests/LazySendScanModelTests/Fixtures/Pages; skipped where it was not fetched.
        .testTarget(
            name: "LazySendScanModelTests",
            dependencies: ["LazySendScan", "LazySendScanModel"],
            path: "Tests/LazySendScanModelTests",
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "LazySendIOSTests",
            dependencies: ["LazySendKit", "LazySendServer", "LazySendIOS", "LazySendScan"],
            path: "Tests/LazySendIOSTests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "LazySendServerTests",
            dependencies: ["LazySendKit", "LazySendServer"],
            path: "Tests/LazySendServerTests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "LazySendMacTests",
            dependencies: ["LazySendKit", "LazySendServer", "LazySendMac"],
            path: "Tests/LazySendMacTests",
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
