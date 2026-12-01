import Testing

@testable import SiloAppCore

/// Overview draws a fork from the lane that holds the checkpoint it was made from, and says
/// "from #N" on the fork's row whenever no such line is drawn.
@Suite struct ForkSourceTests {
    /// P took #5; F1 was forked from P at #5 and took #6; F2 was forked from F1 at #5, which F1
    /// inherited and never took.
    static let parents: [UInt64: UInt64] = [2: 1, 3: 2]
    static let taken: [UInt64: Set<UInt64>] = [1: [5], 2: [6], 3: []]

    static func lane(of computer: UInt64, at checkpoint: UInt64, shown: Set<UInt64>, read: Set<UInt64> = [1, 2, 3]) -> UInt64? {
        ForkSource.lane(
            parentComputer: parents[computer], parentCheckpoint: checkpoint, of: computer, shown: shown,
            parentOf: { parents[$0] },
            holds: { lane, cp in read.contains(lane) && taken[lane]?.contains(cp) == true })
    }

    @Test func aForkAtAnInheritedCheckpointIsDrawnFromTheLaneThatTookIt() {
        #expect(Self.lane(of: 3, at: 5, shown: [1, 2, 3]) == 1)
        #expect(Self.lane(of: 2, at: 5, shown: [1, 2, 3]) == 1)
        // A fork at a checkpoint its source took is drawn from that source.
        #expect(Self.lane(of: 3, at: 6, shown: [1, 2, 3]) == 2)
    }

    @Test func noLaneWhenNoneShownAndReadHoldsTheCheckpoint() {
        // The computer that took it is not shown, or its checkpoints are not read yet.
        #expect(Self.lane(of: 3, at: 5, shown: [2, 3]) == nil)
        #expect(Self.lane(of: 3, at: 5, shown: [1, 2, 3], read: [2, 3]) == nil)
        // Set up from nothing, or a line of forks that goes round.
        #expect(ForkSource.lane(parentComputer: nil, parentCheckpoint: nil, of: 1, shown: [1], parentOf: { _ in nil }, holds: { _, _ in true }) == nil)
        #expect(ForkSource.lane(
            parentComputer: 2, parentCheckpoint: 9, of: 1, shown: [1, 2], parentOf: { $0 == 2 ? 1 : 2 }, holds: { _, _ in false }) == nil)
    }

    @Test func theRowSaysWhereAForkCameFromWhenNoLineIsDrawn() {
        #expect(ForkSource.originLabel(parentCheckpoint: 5, connected: false) == "from #5")
        #expect(ForkSource.originLabel(parentCheckpoint: 5, connected: true) == nil)
        #expect(ForkSource.originLabel(parentCheckpoint: nil, connected: false) == nil)
    }
}
