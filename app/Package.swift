// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The engine's client library is built by Zig into `engine/zig-out/lib` (run
// `Scripts/build-engine-lib.sh`). Its path is found from this manifest's own place, so any
// checkout of the repository builds without a path of one machine.
let appDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let engineLibDirectory = appDirectory
    .deletingLastPathComponent()
    .appendingPathComponent("engine/zig-out/lib")
    .path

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
            linkerSettings: [
                .unsafeFlags(["-L\(engineLibDirectory)"]),
                .linkedLibrary("silo_client"),
            ]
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
