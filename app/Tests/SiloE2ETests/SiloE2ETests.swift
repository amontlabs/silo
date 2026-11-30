import Foundation
import SiloAppCore
import SiloClient
import Testing

/// The app's store, its client and `libsilo_client` against real engine programs over real Unix
/// sockets. Each test runs its own engine on a data directory of its own under `/private/tmp`,
/// and names its computers `e2e-…`. Nothing here reads `$SILO_DATA` or the owner's data.
///
/// The suites run one test at a time: `libsilo_client` is started and stopped once per process,
/// and each test starts and stops it. For the same reason they run only when no other test can
/// run beside them: SwiftPM runs every test target in one process, where `SiloClientTests`
/// stop and start the library on their own, and a store reconnecting meanwhile starts it again
/// under them. A run of every test skips this suite and says how to run it.
@Suite(
    .serialized, .timeLimit(.minutes(2)),
    .enabled(
        if: E2ERun.runsAlone,
        "the end-to-end tests share libsilo_client with SiloClientTests: run them with `swift test --filter SiloE2ETests`, or every test with `swift test --no-parallel`"
    )
)
struct SiloE2ETests {}

/// How the test process was started.
enum E2ERun {
    /// Whether no test of another target can run while these do: tests run one at a time, or
    /// every filter of the run names this target.
    static let runsAlone: Bool = {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--no-parallel") { return true }
        var filters: [String] = []
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            if argument == "--filter", let value = rest.popFirst() {
                filters.append(value)
            } else if argument.hasPrefix("--filter=") {
                filters.append(String(argument.dropFirst("--filter=".count)))
            }
        }
        return !filters.isEmpty && filters.allSatisfy { $0.contains("SiloE2ETests") }
    }()
}

// ---------------------------------------------------------------------------------------------
// The real engine: `silo-engine` and its `LocalDriver`
// ---------------------------------------------------------------------------------------------

extension SiloE2ETests {
    @Suite struct RealEngine {
        /// A store follows `silo-engine` live; a secret's value reaches the engine and never its
        /// disk; a computer the driver cannot set up is shown as it really ended.
        @MainActor @Test func liveConnectionSecretsAndHonestFailure() async throws {
            try await E2EEnvironment.run(.local) { env in
                let store = env.store
                #expect(store.connectionState == .live)
                #expect(try env.projection.computers.isEmpty)
                #expect(await store.loadEngineStatus())
                let status = try #require(store.engineStatus.value)
                #expect(status.version == 1)
                #expect(status.history == (try env.projection.history))
                #expect(status.computersCount == 0)

                // A secret: its value is wiped once handed over, and the engine keeps it only in
                // memory.
                let secretValue = "silo-e2e-top-secret-9911"
                let bytes = SecretBytes(copying: Array(secretValue.utf8))
                try await env.act(
                    .addSecret(name: "e2e-local-secret", allowedHosts: ["api.example.com"], value: bytes), "add a secret"
                ) {
                    store.projection?.secrets.contains { $0.name == "e2e-local-secret" } == true
                }
                #expect(bytes.isWiped)
                let secret = try #require(try env.projection.secrets.first { $0.name == "e2e-local-secret" })
                #expect(secret.hosts == ["api.example.com"])
                let scan = try E2EFolder.filesHolding(secretValue, under: env.data)
                #expect(scan.read > 0, "the engine wrote no file to scan")
                #expect(scan.holding.isEmpty, "the secret's value is on disk in \(scan.holding)")

                try await env.act(.deleteSecret(secret: secret.id), "delete the secret") {
                    store.projection?.secrets.isEmpty == true
                }

                // This Mac has no helper: the driver fails the setup, and the app says so and
                // shows no computer that is not there.
                try await env.actFails(.setUpComputer(name: "e2e-local", networkMode: .limited), with: .driverFailed, "set up e2e-local")
                try await env.waitUntil("e2e-local to be gone") { env.computer(named: "e2e-local") == nil }
                #expect(store.pendingActions.isEmpty)

                let afterAll = try E2EFolder.filesHolding(secretValue, under: env.data)
                #expect(afterAll.holding.isEmpty, "the secret's value is on disk in \(afterAll.holding)")
            }
        }

        /// `silo-engine` stopped with SIGTERM: the store shows it is gone, and once the engine runs
        /// again on the same data it is live on the same history.
        @MainActor @Test func cleanStopAndRestartKeepTheHistory() async throws {
            try await E2EEnvironment.run(.local) { env in
                let store = env.store
                let history = try env.projection.history
                try await env.act(
                    .addSecret(name: "e2e-kept", allowedHosts: ["api.example.com"], value: SecretBytes(copying: Array("e2e-kept-value".utf8))),
                    "add a secret"
                ) { store.projection?.secrets.contains { $0.name == "e2e-kept" } == true }

                env.stopEngine()
                try await env.waitUntil("the store to lose the engine") {
                    if case .disconnected = store.connectionState { return true }
                    return false
                }
                #expect(await store.perform(.deleteSecret(secret: 1)) == nil)

                try env.startEngine()
                try await env.waitLive()
                #expect(try env.projection.history == history)
                #expect(try env.projection.secrets.map(\.name) == ["e2e-kept"])
                #expect(store.pendingActions.isEmpty)
                let scan = try E2EFolder.filesHolding("e2e-kept-value", under: env.data)
                #expect(scan.holding.isEmpty, "the secret's value is on disk in \(scan.holding)")
            }
        }
    }
}
