import Foundation
import SiloClient
import SiloTestSupport
import Testing

@testable import SiloAppCore

/// The app's store, its client and `libsilo_client` against real engine programs over real Unix
/// sockets. Each test runs its own engine on a data directory of its own in a short temporary
/// folder, and names its computers `e2e-…`. Nothing here reads `$SILO_DATA` or the owner's data.
///
/// `libsilo_client` is started and stopped once per process, and each test starts and stops it:
/// the tests run one at a time, and never beside another suite that does the same
/// (`libraryGate`).
@Suite(.serialized, .libraryGate, .timeLimit(.minutes(2)))
struct SiloE2ETests {}

/// Every state the store showed, in order, as it showed them.
@MainActor
final class ShownStates {
    private(set) var projections: [SiloProjection] = []

    init(_ store: SiloStore) {
        store.projectionObserver = { [weak self] p in self?.projections.append(p) }
    }
}

// ---------------------------------------------------------------------------------------------
// The real engine: `silo-engine` and its `LocalDriver`
// ---------------------------------------------------------------------------------------------

extension SiloE2ETests {
    @Suite struct RealEngine {
        /// A store follows `silo-engine` live; a secret's value reaches the engine and never its
        /// disk; a computer the driver cannot set up is shown only as it really was.
        @MainActor @Test func liveConnectionSecretsAndHonestFailure() async throws {
            try await E2EEnvironment.run(.local) { env in
                let store = env.store
                #expect(store.connectionState == .live)
                #expect(try env.projection.computers.isEmpty)
                #expect(await store.loadEngineStatus())
                let status = try #require(store.engineStatus.value)
                #expect(status.version == 2)
                #expect(status.history == (try env.projection.history))
                #expect(status.computersCount == 0)

                // A secret: its value is wiped once handed over, and the engine keeps it only in
                // memory.
                let secretValue = "silo-e2e-top-secret-9911"
                let secretName = "e2e-local-secret"
                let bytes = SecretBytes(copying: Array(secretValue.utf8))
                try await env.act(
                    .addSecret(name: secretName, allowedHosts: ["api.example.com"], value: bytes), "add a secret"
                ) {
                    store.projection?.secrets.contains { $0.name == secretName } == true
                }
                #expect(bytes.isWiped)
                let secret = try #require(try env.projection.secrets.first { $0.name == secretName })
                #expect(secret.hosts == ["api.example.com"])
                try env.expectSecretNowhere(value: secretValue, name: secretName, "once added")

                try await env.act(.deleteSecret(secret: secret.id), "delete the secret") {
                    store.projection?.secrets.isEmpty == true
                }

                // This Mac has no helper: the driver fails the setup. The app says so, and shows
                // the computer only in the state the engine had it in, setting up, until it is
                // gone.
                let shown = ShownStates(store)
                try await env.actFails(.setUpComputer(name: "e2e-local", networkMode: .limited), with: .driverFailed, "set up e2e-local")
                try await env.waitUntil("e2e-local to be gone") { env.computer(named: "e2e-local") == nil }
                #expect(store.pendingActions.isEmpty)
                let states = shown.projections.compactMap { p in p.computers.first { $0.name == "e2e-local" }?.state }
                #expect(states.allSatisfy { $0 == .settingUp }, "e2e-local was shown as \(states)")
                #expect(shown.projections.last?.computers.contains { $0.name == "e2e-local" } == false)
                for (earlier, later) in zip(shown.projections, shown.projections.dropFirst()) {
                    #expect(later.history == earlier.history && later.seq >= earlier.seq, "a state went back")
                }
                #expect(try env.withOwnClient { try $0.computersList() }.isEmpty)

                try env.expectSecretNowhere(value: secretValue, name: secretName, "at the end")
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
                try env.expectSecretNowhere(value: "e2e-kept-value", name: "e2e-kept", "after the restart")
            }
        }
    }
}
