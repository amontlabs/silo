import Foundation
import SiloAppCore
import SiloClient
import Testing

@testable import SiloAppUI

/// History's filters are the store's: they stay while a computer is open, and they can name a
/// computer dropped before the app started.
@MainActor
@Suite(.serialized) struct HistoryFilterTests {
    func setUp(_ h: Harness, _ name: String) async throws -> UInt64 {
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: name, networkMode: .open))
        try await h.converge("setup of \(name)")
        guard let c = h.store.projection?.computers.first(where: { $0.name == name })?.id else {
            throw TimedOut(description: "no computer \(name)")
        }
        return c
    }

    @Test func filtersStayWhileAComputerIsOpenAndGoWithTheirHistory() async throws {
        let h = Harness()
        try await h.start()
        let c = try await setUp(h, "dev-box")
        h.store.overviewMode = .history
        h.store.historyCategories = [.lifecycle]
        h.store.historyComputers = [c]

        h.store.openComputer(c)
        #expect(h.store.activeView == .computer(c))
        h.store.showOverview()
        #expect(h.store.historyCategories == [.lifecycle])
        #expect(h.store.historyComputers == [c])

        // Ids belong to one history; kinds are not tied to one.
        h.engine.rebuild()
        try await h.eventually("another history") { h.store.historyComputers.isEmpty }
        #expect(h.store.historyCategories == [.lifecycle])
        await h.stop()
    }

    @Test func aComputerDroppedBeforeTheAppStartedCanBePicked() async throws {
        let first = Harness()
        try await first.start()
        let gone = try await setUp(first, "old-box")
        let kept = try await setUp(first, "dev-box")
        await first.store.submitAnswered(.drop(computer: gone))
        try await first.eventually("dropped") { first.store.projection?.computer(gone) == nil }
        await first.stop()

        // The app starts again: the dropped computer is only in the records.
        let h = Harness(engine: first.engine)
        try await h.start()
        #expect(h.store.observedComputerNames[gone] == nil)
        try await h.eventually("History names the dropped computer") {
            h.store.historyEntries.contains { $0.computer == gone } && h.store.historyComputerNames[gone] != nil
        }
        let choices = h.store.historyFilterComputers
        #expect(choices.map(\.id).contains(kept))
        #expect(choices.first { $0.id == gone } == HistoryFilterComputer(id: gone, name: "old-box", state: nil))
        #expect(Set(choices.map(\.id)).count == choices.count, "each computer once")
        await h.stop()
    }
}
