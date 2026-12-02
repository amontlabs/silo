import Foundation
import SiloTestSupport
import Testing

@testable import SiloClient

/// Every test of this target that calls `libsilo_client`. The library is one per process, so
/// these run one at a time, and never beside another target's suite that starts or stops it
/// (`libraryGate`).
@Suite(.serialized, .libraryGate) struct FFI {
    /// Starts the library from stopped.
    static func startFresh() throws {
        if SiloLibrary.isInitialized { try SiloLibrary.shutdown() }
        try SiloLibrary.initialize()
    }

    /// Stops the library and checks it found nothing open and no free was refused.
    static func stopClean() {
        #expect(throws: Never.self) { try SiloLibrary.shutdown() }
        #expect(SiloLibrary.refusedFrees.load(ordering: .relaxed) == 0)
    }

    static func code(_ body: () throws -> Void) -> SiloErrorCode? {
        do {
            try body()
            return nil
        } catch let e as SiloError {
            return e.code
        } catch {
            return nil
        }
    }

    /// One call of each wrapped function of the header that takes a handle, with arguments the
    /// library accepts, so only the handle decides its outcome.
    static let everyCall: [(String, @Sendable (LiveSiloClient) throws -> Void)] = [
        ("silo_engine_status", { _ = try $0.engineStatus() }),
        ("silo_engine_snapshot", { _ = try $0.snapshot() }),
        ("silo_engine_follow", { _ = try $0.follow(timeoutMs: 0) }),
        ("silo_computers_setup", { _ = try $0.computersSetup(name: "main", networkMode: .open) }),
        ("silo_computers_list", { _ = try $0.computersList() }),
        ("silo_computers_get", { _ = try $0.computersGet(computer: 1) }),
        ("silo_computers_start", { _ = try $0.computersStart(computer: 1) }),
        ("silo_computers_stop", { _ = try $0.computersStop(computer: 1) }),
        ("silo_computers_pause", { _ = try $0.computersPause(computer: 1) }),
        ("silo_computers_resume", { _ = try $0.computersResume(computer: 1) }),
        ("silo_computers_drop", { _ = try $0.computersDrop(computer: 1) }),
        ("silo_computers_ssh_info", { _ = try $0.computersSshInfo(computer: 1) }),
        ("silo_network_set_mode", { _ = try $0.networkSetMode(computer: 1, mode: .limited) }),
        ("silo_network_allow_host", { _ = try $0.networkAllowHost(computer: 1, host: "pypi.org") }),
        ("silo_network_revoke_host", { _ = try $0.networkRevokeHost(computer: 1, host: "pypi.org") }),
        ("silo_network_list_hosts", { _ = try $0.networkListHosts(computer: 1) }),
        ("silo_secrets_add", { _ = try $0.secretsAdd(name: "github", allowedHosts: ["api.github.com"], value: SecretBytes(copying: Array("v".utf8))) }),
        ("silo_secrets_list", { _ = try $0.secretsList() }),
        ("silo_secrets_attach", { _ = try $0.secretsAttach(secret: 1, computer: 1, envVar: "TOKEN") }),
        ("silo_secrets_detach", { _ = try $0.secretsDetach(secret: 1, computer: 1) }),
        ("silo_secrets_delete", { _ = try $0.secretsDelete(secret: 1) }),
        ("silo_checkpoints_create", { _ = try $0.checkpointsCreate(computer: 1, label: "before") }),
        ("silo_checkpoints_create (no label)", { _ = try $0.checkpointsCreate(computer: 1, label: nil) }),
        ("silo_checkpoints_list", { _ = try $0.checkpointsList(computer: 1) }),
        ("silo_checkpoints_restore", { _ = try $0.checkpointsRestore(computer: 1, checkpoint: 1) }),
        ("silo_checkpoints_fork", { _ = try $0.checkpointsFork(computer: 1, checkpoint: 1, name: "try") }),
        ("silo_checkpoints_diff", { _ = try $0.checkpointsDiff(computer: 1, from: 1, to: 2) }),
        ("silo_links_list_pending", { _ = try $0.linksListPending() }),
        ("silo_links_approve", { _ = try $0.linksApprove(link: 1) }),
        ("silo_links_deny", { _ = try $0.linksDeny(link: 1) }),
        ("silo_ports_list", { _ = try $0.portsList(computer: nil) }),
        ("silo_ports_open", { _ = try $0.portsOpen(computer: 1, guestPort: 3000, kind: .forward) }),
        ("silo_ports_close", { _ = try $0.portsClose(port: 1) }),
        ("silo_record_query", { _ = try $0.recordQuery(RecordQuery(computer: 1, kinds: [.gap], filter: .facts, limit: 5)) }),
        ("silo_record_query_pages", { try $0.recordEntries(RecordQuery(computer: 1, limit: 5)) { _ in } }),
        ("silo_record_head", { _ = try $0.recordHead(computer: 1) }),
        ("silo_record_verify", { _ = try $0.recordVerify(computer: 1) }),
        ("silo_receipts_list", { _ = try $0.receiptsList(computer: 1, sinceNs: 0, untilNs: nil) }),
        ("silo_receipts_get", { _ = try $0.receiptsGet(receipt: 1) }),
        ("silo_receipts_get_between", { _ = try $0.receiptsGetBetween(computer: 1, from: 1, to: 2) }),
        ("silo_receipts_export", { _ = try $0.receiptsExport(receipt: 1, format: .markdown, includeRecord: true, includeDiffs: true, destPath: nil) }),
        ("silo_receipts_export_between", { _ = try $0.receiptsExportBetween(computer: 1, from: 1, to: 2, format: .jsonl, includeRecord: true, includeDiffs: false, destPath: nil) }),
    ]

    @Suite struct Library {
        @Test func startAndStopLeaveNothingOpen() throws {
            try FFI.startFresh()
            #expect(SiloLibrary.isInitialized)
            #expect(throws: SiloError.self) { try SiloLibrary.initialize() }
            #expect(FFI.code { try SiloLibrary.initialize() } == .alreadyInitialized)
            // The app's start does nothing when the library is started.
            try SiloLibrary.ensureInitialized()
            FFI.stopClean()
            #expect(!SiloLibrary.isInitialized)
            #expect(FFI.code { try SiloLibrary.shutdown() } == .notInitialized)
            try SiloLibrary.ensureInitialized()
            #expect(SiloLibrary.isInitialized)
            FFI.stopClean()
        }

        @Test func aMissingEngineFailsAndItsMessageIsFreed() throws {
            try FFI.startFresh()
            let missing = FileManager.default.temporaryDirectory.appendingPathComponent("silo-none-\(UUID().uuidString.prefix(8))").path
            do {
                _ = try SiloClientHandle.open(dataDirectory: missing)
                Issue.record("opened an engine that is not there")
            } catch {
                #expect(error.code == .engineUnreachable)
                #expect(error == .failed(.engineUnreachable, message: "engine_unreachable"))
            }
            // A stop that finds the error's message still held says `leftOpen`.
            FFI.stopClean()
        }

        @Test func openRefusesWhatCannotBeAnEngine() throws {
            try FFI.startFresh()
            #expect(FFI.code { _ = try SiloClientHandle.open(dataDirectory: "") } == .invalidArgument)
            let long = "/" + String(repeating: "d", count: 120)
            #expect(FFI.code { _ = try SiloClientHandle.open(dataDirectory: long) } == .socketPathTooLong)
            FFI.stopClean()
            // A stopped library opens nothing.
            #expect(FFI.code { _ = try SiloClientHandle.open(dataDirectory: "/x") } == .notInitialized)
        }

        @Test func everyCallOnAHandleNeverIssuedIsRefusedAndFreesItsBuffers() throws {
            try FFI.startFresh()
            for raw in [UInt64(0), UInt64.max] {
                let client = LiveSiloClient(handle: .wrapping(raw: raw))
                for (name, call) in FFI.everyCall {
                    #expect(FFI.code { try call(client) } == .invalidHandle, "\(name) on \(raw)")
                }
                // Closing it is refused by the library, and its status freed.
                client.close()
                #expect(client.handle.isClosed)
                client.close()
                for (name, call) in FFI.everyCall {
                    #expect(FFI.code { try call(client) } == .handleClosed, "\(name) on closed \(raw)")
                }
            }
            #expect(FFI.everyCall.count == 42)
            FFI.stopClean()
        }

        @Test func everyCallOnAStoppedLibraryIsNotInitialized() throws {
            if SiloLibrary.isInitialized { try SiloLibrary.shutdown() }
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            for (name, call) in FFI.everyCall {
                #expect(FFI.code { try call(client) } == .notInitialized, "\(name)")
            }
            client.close()
        }

        @Test func argumentsAreRefusedBeforeTheHandleIsRead() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            #expect(FFI.code { _ = try client.computersSetup(name: String(repeating: "n", count: 33), networkMode: .open) } == .invalidInput)
            #expect(FFI.code { _ = try client.checkpointsFork(computer: 1, checkpoint: 1, name: String(repeating: "n", count: 33)) } == .invalidInput)
            #expect(FFI.code { _ = try client.networkAllowHost(computer: 1, host: String(repeating: "h", count: 254)) } == .invalidHost)
            #expect(FFI.code { _ = try client.networkRevokeHost(computer: 1, host: String(repeating: "h", count: 254)) } == .invalidHost)
            #expect(FFI.code { _ = try client.secretsAttach(secret: 1, computer: 1, envVar: String(repeating: "E", count: 64)) } == .invalidInput)
            #expect(FFI.code { _ = try client.checkpointsCreate(computer: 1, label: String(repeating: "l", count: 64)) } == .invalidInput)
            #expect(FFI.code { _ = try client.receiptsExport(receipt: 1, format: .bundle, includeRecord: false, includeDiffs: false, destPath: nil) } == .invalidArgument)
            #expect(FFI.code { _ = try client.receiptsExport(receipt: 1, format: .markdown, includeRecord: false, includeDiffs: false, destPath: "/" + String(repeating: "p", count: 1024)) } == .invalidArgument)
            FFI.stopClean()
        }

        @Test func aSecretIsWipedOnEveryWayOut() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let cases: [(String, [String], SecretBytes, SiloErrorCode)] = [
                ("github", ["api.github.com"], SecretBytes(copying: Array("ghp_secret".utf8)), .invalidHandle),
                (String(repeating: "n", count: 64), ["api.github.com"], SecretBytes(copying: Array("ghp_secret".utf8)), .invalidInput),
                ("github", Array(repeating: "a.example", count: 9), SecretBytes(copying: Array("ghp_secret".utf8)), .invalidInput),
                ("github", [String(repeating: "h", count: 254)], SecretBytes(copying: Array("ghp_secret".utf8)), .invalidHost),
                ("github", ["api.github.com"], SecretBytes(count: 4097), .invalidInput),
            ]
            for (name, hosts, value, expected) in cases {
                value.withMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0x41) }
                #expect(FFI.code { _ = try client.secretsAdd(name: name, allowedHosts: hosts, value: value) } == expected)
                #expect(value.isWiped)
                #expect(SecretBytesTests.allZero(value))
            }
            FFI.stopClean()
            // The stop closed the handle; a handle on the stopped library is refused too.
            let value = SecretBytes(copying: Array("ghp_secret".utf8))
            #expect(FFI.code { _ = try client.secretsAdd(name: "github", allowedHosts: ["api.github.com"], value: value) } == .handleClosed)
            #expect(SecretBytesTests.allZero(value))
            let stopped = LiveSiloClient(handle: .wrapping(raw: .max))
            let next = SecretBytes(copying: Array("ghp_secret".utf8))
            #expect(FFI.code { _ = try stopped.secretsAdd(name: "github", allowedHosts: ["api.github.com"], value: next) } == .notInitialized)
            #expect(SecretBytesTests.allZero(next))
        }

        /// Random sequences of starts, stops, opens and every call, against a model of what the
        /// library answers. After every step no free was refused and every secret is wiped; at
        /// the end the library stops with nothing left open.
        @Test(arguments: [UInt64(1), 2, 3, 4])
        func randomSequencesMatchTheModel(seed: UInt64) throws {
            if SiloLibrary.isInitialized { try SiloLibrary.shutdown() }
            var rng = SplitMix64(seed: seed)
            var started = false
            let missing = FileManager.default.temporaryDirectory.appendingPathComponent("silo-none").path
            for step in 0..<300 {
                let what = rng.next() % 10
                let actual: SiloErrorCode?
                let expected: SiloErrorCode?
                switch what {
                case 0:
                    expected = started ? .alreadyInitialized : nil
                    actual = FFI.code { try SiloLibrary.initialize() }
                    started = true
                case 1:
                    expected = nil
                    actual = FFI.code { try SiloLibrary.ensureInitialized() }
                    started = true
                case 2:
                    expected = started ? nil : .notInitialized
                    actual = FFI.code { try SiloLibrary.shutdown() }
                    started = false
                case 3:
                    expected = started ? .engineUnreachable : .notInitialized
                    actual = FFI.code { _ = try SiloClientHandle.open(dataDirectory: missing) }
                case 4:
                    expected = started ? .invalidArgument : .notInitialized
                    actual = FFI.code { _ = try SiloClientHandle.open(dataDirectory: "") }
                case 5:
                    let value = SecretBytes(copying: (0..<Int(rng.next() % 64)).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
                    let client = LiveSiloClient(handle: .wrapping(raw: rng.next() | (1 << 63)))
                    // No bytes are no secret: refused before the library is reached.
                    expected = value.count == 0 ? .invalidArgument : started ? .invalidHandle : .notInitialized
                    actual = FFI.code { _ = try client.secretsAdd(name: "s", allowedHosts: ["a.example"], value: value) }
                    #expect(SecretBytesTests.allZero(value), "step \(step)")
                default:
                    let (name, call) = FFI.everyCall[Int(rng.next() % UInt64(FFI.everyCall.count))]
                    let raw: UInt64 = rng.next() % 2 == 0 ? 0 : rng.next() | (1 << 63)
                    let client = LiveSiloClient(handle: .wrapping(raw: raw))
                    expected = started ? .invalidHandle : .notInitialized
                    actual = FFI.code { try call(client) }
                    if actual != expected { Issue.record("step \(step): \(name)") }
                    client.close()
                }
                #expect(actual == expected, "seed \(seed) step \(step) op \(what)")
                #expect(SiloLibrary.refusedFrees.load(ordering: .relaxed) == 0, "seed \(seed) step \(step)")
            }
            if !started { try SiloLibrary.initialize() }
            FFI.stopClean()
        }
    }
}

/// A small, seeded generator, so a failing sequence is found again from its seed.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
