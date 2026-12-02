import Foundation
import SiloClient
import Testing

@testable import SiloAppCore
@testable import SiloAppUI

// A rebuilt engine numbers its computers, secrets, checkpoints, links and ports from 1 again, so
// a number read in one history names another thing in the next. What a view asks for in one
// history is never carried out in another: the store refuses an action that names a number of
// another history, every form and button passes the history it was drawn in, and a pick made in
// one history is no pick in the next.

@MainActor
@Suite(.serialized) struct HistoryPinningTests {
    /// Sets up one stopped computer through the store.
    func computer(_ h: Harness, _ name: String) async throws -> UInt64 {
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: name, networkMode: .open))
        h.engine.autoFinish = false
        try await h.converge("setup of \(name)")
        return try #require(h.store.projection?.computers.first { $0.name == name }?.id)
    }

    /// The store, shown a new history whose computer has the number of the one before.
    func rebuilt(_ h: Harness) async throws -> (before: String, now: String, computer: UInt64) {
        let c = try await computer(h, "dev-box")
        let before = try #require(h.store.projection?.history)
        h.engine.rebuild()
        try await h.converge("new history")
        let now = try #require(h.store.projection?.history)
        #expect(now != before)
        #expect(h.store.projection?.computer(c) != nil, "the new history has no computer \(c)")
        return (before, now, c)
    }

    @Test func anActionThatNamesANumberIsSentOnlyInTheHistoryItWasAskedIn() async throws {
        let h = Harness()
        try await h.start()
        let (before, now, c) = try await rebuilt(h)
        let calls = h.engine.locked { h.engine.clientCalls }

        #expect(await h.store.submitAnswered(.drop(computer: c), history: before) == nil)
        #expect(await h.store.submitAnswered(.allowHost(computer: c, host: "api.example.com"), history: before) == nil)
        #expect(h.engine.locked { h.engine.clientCalls } == calls, "a call of the history before reached the engine")
        #expect(h.store.toasts.items.filter { $0.message == UserText.otherHistory }.count == 2)
        #expect(h.store.actions.isEmpty)

        // In the history shown it is sent; one that names no number is sent in any.
        h.engine.autoFinish = true
        #expect(await h.store.submitAnswered(.stop(computer: c), history: now) != nil)
        #expect(await h.store.submitAnswered(.setUpComputer(name: "made-anew", networkMode: .open), history: before) != nil)
        h.engine.autoFinish = false
        try await h.converge("the new computer")
        #expect(h.store.projection?.computers.contains { $0.name == "made-anew" } == true)
        await h.stop()
    }

    @Test func aRevertOfAnotherHistoryIsNotSent() async throws {
        let h = Harness()
        try await h.start()
        let (before, _, c) = try await rebuilt(h)
        let calls = h.engine.locked { h.engine.clientCalls }
        let revert = HistoryRevertAction(history: before, call: .setNetworkMode(computer: c, mode: .limited))
        #expect(await h.store.submitRevertAnswered(revert) == nil)
        #expect(h.engine.locked { h.engine.clientCalls } == calls)
        await h.stop()
    }

    // -----------------------------------------------------------------------------------------
    // A pick
    // -----------------------------------------------------------------------------------------

    @Test func aPickIsReadOnlyInTheHistoryItWasMadeIn() {
        var pick = HistoryPick<UInt64>()
        #expect(pick.value(in: "a") == nil)
        pick.set(2, in: "a")
        #expect(pick.value(in: "a") == 2)
        // The next history has a computer 2 too: it is not the one picked.
        #expect(pick.value(in: "b") == nil)
        #expect(pick.value(in: nil) == nil)
        // Picked again in the new history, it is that history's.
        pick.set(2, in: "b")
        #expect(pick.value(in: "b") == 2 && pick.value(in: "a") == nil)
        pick.set(nil, in: "b")
        #expect(pick.value(in: "b") == nil)
        // With no history shown, nothing can be picked.
        pick.set(3, in: nil)
        #expect(pick.value(in: nil) == nil && pick.value(in: "b") == nil)
    }

    @Test func aTimelinePickOfTheHistoryBeforeIsNoPick() {
        var picked = HistoryPick<TimelineSelection>()
        picked.set(.checkpoint(TimelineNodeKey(lane: 1, checkpoint: 3)), in: "a")
        #expect(picked.value(in: "a") == .checkpoint(TimelineNodeKey(lane: 1, checkpoint: 3)))
        #expect(picked.value(in: "b") == nil)
        var comparing = HistoryPick<TimelineCompare>()
        comparing.set(TimelineCompare(anchor: TimelineNodeKey(lane: 1, checkpoint: 1)), in: "a")
        #expect(comparing.value(in: "b") == nil)
    }

    // -----------------------------------------------------------------------------------------
    // Every view passes it
    // -----------------------------------------------------------------------------------------

    static let views = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/SiloAppUI")

    /// Every call of `submit`, `exportReceipt` and `exportReceiptBetween` in the views names
    /// the history it was asked in. A call spread over several lines is read to its end.
    @Test func everyViewPassesTheHistoryItWasDrawnIn() throws {
        let files = try #require(FileManager.default.enumerator(at: Self.views, includingPropertiesForKeys: nil))
        var calls = 0
        var missing: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for call in ["store.submit(", "store.exportReceipt(", "store.exportReceiptBetween("] {
                var from = text.startIndex
                while let r = text.range(of: call, range: from..<text.endIndex) {
                    calls += 1
                    var depth = 1
                    var i = r.upperBound
                    while i < text.endIndex, depth > 0 {
                        if text[i] == "(" { depth += 1 } else if text[i] == ")" { depth -= 1 }
                        i = text.index(after: i)
                    }
                    if !text[r.lowerBound..<i].contains("history:") {
                        let line = text[..<r.lowerBound].filter { $0 == "\n" }.count + 1
                        missing.append("\(url.lastPathComponent):\(line)")
                    }
                    from = i
                }
            }
        }
        #expect(calls >= 14, "the views were not found: \(calls) calls")
        #expect(missing == [], "these calls do not name their history")
    }
}
