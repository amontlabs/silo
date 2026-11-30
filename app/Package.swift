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
        .executable(name: "SiloApp", targets: ["SiloApp"]),
    ],
    targets: [
        // The C interface of the engine's client, `engine/include/silo_client.h`, as a module.
        .target(name: "CSiloClient"),
        .target(
            name: "SiloClient",
            dependencies: ["CSiloClient"],
            linkerSettings: [.unsafeFlags([engineArchive])]
        ),
        .executableTarget(name: "SiloApp", dependencies: ["SiloClient"]),
        .testTarget(
            name: "SiloClientTests",
            dependencies: ["SiloClient"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
