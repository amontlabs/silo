// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The engine's client library is built by Zig into `app/.zig-out` (run
// `Scripts/build-engine-lib.sh`), apart from `engine/zig-out`, which the engine's own check
// builds for this Mac's version of macOS. Its path is found from this manifest's own place, so
// any checkout of the repository builds without a path of one machine. The archive is passed by
// its path, so the linker takes it and no other library of the same name.
let appDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let engineArchive = appDirectory.appendingPathComponent(".zig-out/lib/libsilo_client.a").path

let package = Package(
    name: "Silo",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SiloClient", targets: ["SiloClient"]),
        .library(name: "SiloAppCore", targets: ["SiloAppCore"]),
        .library(name: "SiloAppUI", targets: ["SiloAppUI"]),
        .executable(name: "SiloApp", targets: ["SiloApp"]),
    ],
    targets: [
        // The C interface of the engine's client as a module: the header installed in
        // `app/.zig-out/include` with the archive, so the two are always of one build.
        .target(name: "CSiloClient"),
        .target(
            name: "SiloClient",
            dependencies: ["CSiloClient"],
            linkerSettings: [.unsafeFlags([engineArchive])]
        ),
        // The store and the view models: everything the views read, and no view.
        .target(name: "SiloAppCore", dependencies: ["SiloClient"]),
        // The views, the scenes and the app's delegate: everything the app shows, apart from the
        // program, so tests can import them.
        .target(name: "SiloAppUI", dependencies: ["SiloClient", "SiloAppCore"]),
        // The program alone: its `@main` type shows the scenes of `SiloAppUI`.
        .executableTarget(name: "SiloApp", dependencies: ["SiloClient", "SiloAppCore", "SiloAppUI"]),
        // What test targets share: the gate that runs one suite at a time on `libsilo_client`.
        .target(name: "SiloTestSupport", path: "Tests/SiloTestSupport"),
        .testTarget(
            name: "SiloClientTests",
            dependencies: ["SiloClient", "SiloTestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "SiloAppTests", dependencies: ["SiloAppCore", "SiloClient", "SiloAppUI"]),
        // End to end: the store, the client and the library against real engine programs, which
        // `Scripts/build-engine-lib.sh` and `zig build e2e-engine` build into `app/.zig-out`.
        .testTarget(name: "SiloE2ETests", dependencies: ["SiloAppCore", "SiloClient", "SiloTestSupport"]),
    ],
    swiftLanguageModes: [.v6]
)
