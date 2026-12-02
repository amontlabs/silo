import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

// History walks every event of every record held. It is built off the main actor, so a new
// event or a new line never holds the app's windows while it is built.

@MainActor
@Suite(.serialized) struct HistoryBuildTests {
    nonisolated static let perComputer = 10_000

    /// The records of `computers` computers, each holding `perComputer` engine events, as many
    /// as one read brings. They are written and decoded off the main actor, which every other
    /// test of the app shares.
    @concurrent nonisolated static func records(of computers: Int) async throws -> [UInt64: [RecordLine]] {
        let history = Wire.historyHex(1)
        let zeros = String(repeating: "0", count: 64)
        var records: [UInt64: [RecordLine]] = [:]
        for c in 1...computers {
            let id = UInt64(c)
            let raw = (1...perComputer).map { i -> String in
                let seq = (c - 1) * perComputer + i
                let time = String(
                    format: "2026-12-01T%02d:%02d:%02d.%09dZ", (i / 3_600_000) % 24, (i / 60_000) % 60,
                    (i / 1000) % 60, (i % 1000) * 1_000_000)
                let state = ["starting", "running", "stopping", "stopped"][i % 4]
                return "{\"v\":1,\"seq\":\(i),\"prev\":\"\(zeros)\",\"time\":\"\(time)\",\"computer\":\"c\(id)\",\"source\":{\"engine_event\":\(seq),\"history\":\"\(history)\"},\"is\":\"fact\",\"kind\":\"computer_state\",\"computer_id\":\(id),\"state\":\"\(state)\"}"
            }
            records[id] = try RecordLine.decodeLines(Data(raw.joined(separator: "\n").utf8))
        }
        return records
    }

    /// A store following `computers` computers whose records it read whole.
    func storeWithRecords(of computers: Int) async throws -> Harness {
        let records = try await Self.records(of: computers)
        let engine = FakeEngine()
        engine.locked {
            for (id, lines) in records.sorted(by: { $0.key < $1.key }) {
                engine.state.computers.append(FakeState.Computer(id: id, name: "c\(id)", state: .running, networkMode: .open))
                engine.extraRecordLines[id] = lines
            }
        }
        let h = Harness(engine: engine)
        try await h.start()
        for id in records.keys.sorted() {
            #expect(await h.store.loadRecords(computer: id, full: true))
            #expect(h.store.recordsByComputer[id]?.value?.lines.count == Self.perComputer)
        }
        return h
    }

    @Test func historyIsBuiltOffTheMainActor() async throws {
        let h = try await storeWithRecords(of: 4)
        let built = h.store.historyEntries
        #expect(built.count > 19_000, "the records' events are in History")

        // Asking for a build hands the main actor back at once; the build lands later.
        let clock = ContinuousClock()
        let start = clock.now
        h.store.rebuildHistory()
        let held = clock.now - start
        await h.store.historySettled()
        let landed = clock.now - start
        #expect(held * 5 < landed, "the main actor was held \(held) of a build of \(landed)")
        #expect(h.store.historyEntries == built)
        await h.stop()
    }
}
