# Lazy Send

Lazy Send moves text, links, files and whole photo galleries between a computer and a phone, in both directions, over the local network or a USB cable. The computer listens and the phone connects.

The code is copyright Alazy Inc., all rights reserved (see LICENSE).

The Windows app is in windows/ (LazySend.App, with LazySend.Core for what it keeps and LazySend.RustCore for its phone link), the Android app in android/ and the iPhone app in ios/ with its shared Swift package at the root (Sources/LazySendKit, Sources/LazySendIOS).

The Windows app's phone link runs on the Rust core of aytutuna/LazyKit, at the commit named in testdata/link.pin. Every Windows build needs its library and C# bindings first. With cargo, uniffi-bindgen-cs and a LazyKit checkout at that commit:

    bash scripts/rust_link_build.sh <LazyKit checkout> .scratch/rust-link x64

then, with the .NET 10 SDK:

    dotnet test windows/LazySend.sln

The build looks for the library in .scratch/rust-link/x64 and says so when it is not there; -p:RustLinkDir=<folder> names another one, and a publish for arm64 needs the arm64 folder the same script makes.

Swift does not build on Windows, so the iPhone app is built and tested on the MacBook with SharedKit's mac/run.sh (`scripts/mac_ci.sh test`: `swift test` for LazySendKit, XcodeGen and xcodebuild for the app; `testflight` and `macappstore` upload). The apps run their link on the Rust core from LazyKit: `bash scripts/rust_link_apple.sh <LazyKit checkout at the commit in testdata/link.pin>` builds its XCFramework and Swift bindings into .scratch/rust-link-apple, which Package.swift reads, so run it before `swift test` or xcodegen. On a Mac, `xcodegen generate --spec ios/project.yml` writes ios/LazySendiOS.xcodeproj.

The Mac app is in mac/ (a thin target) and Sources/LazySendMac, with the host side of the link (a layer over the Rust core) in Sources/LazySendServer. It is sandboxed for the Mac App Store; `swift test` runs the server and model tests, and `xcodegen generate --spec mac/project.yml` writes mac/LazySendMacApp.xcodeproj.
