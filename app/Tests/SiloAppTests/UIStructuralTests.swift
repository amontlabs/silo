import CoreGraphics
import SiloAppCore
import Testing

@testable import SiloAppUI

// States the workspace and the shell must never hold: a rail of one kind drawn as another, a
// Live diff from a later checkpoint to an earlier one or from a checkpoint to itself, and the
// list of computers' cursor landing on another computer when the list changes under it.

// ---------------------------------------------------------------------------------------------
// Rails
// ---------------------------------------------------------------------------------------------

struct EpistemicRailGeometryTests {
    /// Row heights the rails are drawn at: a record row, a notice band, a tall inspector line.
    static let heights: [CGFloat] = [12, 18, 20, 24, 28, 48]

    @Test(arguments: heights)
    func everyKindHasItsOwnShape(height: CGFloat) {
        let kinds: [EpistemicKind] = [.fact, .report, .opinion, .gap]
        let shapes = kinds.map { EpistemicRailGeometry.shapes($0, height: height) }
        for i in shapes.indices {
            for j in shapes.indices where i < j {
                #expect(shapes[i] != shapes[j], "\(kinds[i]) and \(kinds[j]) share a rail at \(height)pt")
            }
        }
    }

    @Test(arguments: heights)
    func aFactIsOneSolidLine(height: CGFloat) {
        let fact = EpistemicRailGeometry.shapes(.fact, height: height)
        #expect(fact.fills.count == 1)
        #expect(fact.fills.first?.minY == 0)
        #expect(fact.fills.first?.maxY == height)
        #expect(fact.stems.isEmpty)
        #expect(fact.diamond == nil)
    }

    /// A gap is broken in its middle, whatever the height, so it never reads as a fact's line
    /// even where its amber cannot be told from the fact's color.
    @Test(arguments: heights)
    func aGapIsBrokenNeverSolid(height: CGFloat) {
        let gap = EpistemicRailGeometry.shapes(.gap, height: height)
        #expect(gap.fills.count == 2)
        let sorted = gap.fills.sorted { $0.minY < $1.minY }
        #expect(sorted.first?.minY == 0)
        #expect(sorted.last?.maxY == height)
        let covered = gap.fills.reduce(0) { $0 + $1.height }
        #expect(covered < height)
        #expect(sorted[0].maxY < sorted[1].minY)
        #expect(gap.fills != EpistemicRailGeometry.shapes(.fact, height: height).fills)
    }

    @Test func aReportIsDotsAndAnOpinionADiamondOnItsStem() {
        let report = EpistemicRailGeometry.shapes(.report, height: 24)
        #expect(report.fills.count == 4)
        #expect(report.fills.allSatisfy { $0.height == EpistemicRailGeometry.dotSize })
        let opinion = EpistemicRailGeometry.shapes(.opinion, height: 24)
        #expect(opinion.fills.isEmpty)
        #expect(opinion.diamond != nil)
        #expect(opinion.stems.count == 2)
    }

    @Test func everyRailStaysInItsColumn() {
        for kind in [EpistemicKind.fact, .report, .opinion, .gap] {
            for height in Self.heights {
                let shapes = EpistemicRailGeometry.shapes(kind, height: height)
                for rect in shapes.fills + shapes.stems {
                    #expect(rect.minX >= 0 && rect.maxX <= EpistemicRailGeometry.width)
                    #expect(rect.minY >= 0 && rect.maxY <= height)
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------
// The Live diff pair
// ---------------------------------------------------------------------------------------------

struct LiveDiffPairTests {
    static let order = LiveDiffPair.Order(base: nil, checkpoints: [3, 5, 8, 13])

    @Test func fromComesStrictlyBeforeTo() {
        #expect(LiveDiffPair(from: 3, to: 8, in: Self.order) != nil)
        #expect(LiveDiffPair(from: 8, to: 3, in: Self.order) == nil)
        #expect(LiveDiffPair(from: 5, to: 5, in: Self.order) == nil)
        #expect(LiveDiffPair(from: 4, to: 8, in: Self.order) == nil)
        #expect(LiveDiffPair(from: 3, to: 99, in: Self.order) == nil)
    }

    @Test func theLatestTwoByDefault() {
        #expect(LiveDiffPair.latest(in: Self.order) == LiveDiffPair(from: 8, to: 13, in: Self.order))
        #expect(LiveDiffPair.latest(in: .init(base: nil, checkpoints: [3])) == nil)
        #expect(LiveDiffPair.latest(in: .init(base: nil, checkpoints: [])) == nil)
        #expect(LiveDiffPair.shown(picked: nil, in: Self.order) == LiveDiffPair.latest(in: Self.order))
    }

    /// A fork's first checkpoint is compared with the one it was forked from, which can only be
    /// `from`.
    @Test func theCheckpointForkedFromComesFirst() {
        let fork = LiveDiffPair.Order(base: 2, checkpoints: [7])
        #expect(LiveDiffPair.latest(in: fork) == LiveDiffPair(from: 2, to: 7, in: fork))
        #expect(LiveDiffPair(from: 7, to: 2, in: fork) == nil)
        let pair = LiveDiffPair(from: 2, to: 7, in: fork)
        #expect(pair?.toChoices(in: fork) == [7])
        #expect(pair?.fromChoices(in: fork) == [2])
    }

    @Test func thePickersOfferOnlyValidEnds() throws {
        let pair = try #require(LiveDiffPair(from: 5, to: 8, in: Self.order))
        #expect(pair.fromChoices(in: Self.order) == [3, 5])
        #expect(pair.toChoices(in: Self.order) == [8, 13])
        for from in pair.fromChoices(in: Self.order) {
            #expect(LiveDiffPair(from: from, to: pair.to, in: Self.order) != nil)
        }
        for to in pair.toChoices(in: Self.order) {
            #expect(LiveDiffPair(from: pair.from, to: to, in: Self.order) != nil)
        }
    }

    @Test func aPairKeepsItsEndsWhileTheyExist() throws {
        let pair = try #require(LiveDiffPair(from: 3, to: 8, in: Self.order))
        let added = LiveDiffPair.Order(base: nil, checkpoints: [3, 4, 5, 8, 13, 21])
        #expect(pair.reconciled(with: added) == pair)
        let otherDropped = LiveDiffPair.Order(base: nil, checkpoints: [3, 8])
        #expect(pair.reconciled(with: otherDropped) == pair)
    }

    @Test func aDroppedFromBecomesTheOneBeforeTo() throws {
        let pair = try #require(LiveDiffPair(from: 3, to: 8, in: Self.order))
        let dropped = LiveDiffPair.Order(base: nil, checkpoints: [5, 8, 13])
        #expect(pair.reconciled(with: dropped) == LiveDiffPair(from: 5, to: 8, in: dropped))
        let alone = LiveDiffPair.Order(base: nil, checkpoints: [8, 13])
        #expect(pair.reconciled(with: alone) == nil)
        #expect(LiveDiffPair.shown(picked: pair, in: alone) == LiveDiffPair(from: 8, to: 13, in: alone))
    }

    @Test func aDroppedToGoesBackToTheLatest() throws {
        let pair = try #require(LiveDiffPair(from: 3, to: 8, in: Self.order))
        let dropped = LiveDiffPair.Order(base: nil, checkpoints: [3, 5, 13])
        #expect(pair.reconciled(with: dropped) == nil)
        #expect(LiveDiffPair.shown(picked: pair, in: dropped) == LiveDiffPair(from: 5, to: 13, in: dropped))
    }

    @Test func aReorderedPairIsRepairedNeverReversed() throws {
        let pair = try #require(LiveDiffPair(from: 3, to: 8, in: Self.order))
        let reordered = LiveDiffPair.Order(base: nil, checkpoints: [5, 8, 3, 13])
        #expect(pair.reconciled(with: reordered) == LiveDiffPair(from: 5, to: 8, in: reordered))
        let toFirst = LiveDiffPair.Order(base: nil, checkpoints: [8, 3, 5, 13])
        #expect(pair.reconciled(with: toFirst) == nil)
        #expect(LiveDiffPair.shown(picked: pair, in: toFirst) == LiveDiffPair(from: 5, to: 13, in: toFirst))
    }

    /// Every pair any change of the checkpoints can leave is one the order allows.
    @Test func noChangeLeavesAnInvalidPair() {
        let orders: [[UInt64]] = [[], [1], [1, 2], [2, 1], [1, 2, 3], [3, 2, 1], [1, 3], [2, 3, 4], [4]]
        for before in orders {
            let old = LiveDiffPair.Order(base: nil, checkpoints: before)
            for from in before {
                for to in before {
                    guard let pair = LiveDiffPair(from: from, to: to, in: old) else { continue }
                    for after in orders {
                        let new = LiveDiffPair.Order(base: nil, checkpoints: after)
                        if let shown = LiveDiffPair.shown(picked: pair, in: new) {
                            let fromIndex = new.index(of: shown.from)
                            let toIndex = new.index(of: shown.to)
                            #expect(fromIndex != nil && toIndex != nil)
                            #expect((fromIndex ?? 0) < (toIndex ?? 0))
                        }
                    }
                }
            }
        }
    }

    @Test func theEngineSaysWhyWhenItCannotDiff() {
        #expect(DiffUnavailableCard.text("Diffs need engine 0.4.") == "Diffs need engine 0.4.")
        #expect(DiffUnavailableCard.text(nil) == "File diffs between checkpoints are not supported by this engine build yet.")
        #expect(DiffUnavailableCard.text("  ") == "File diffs between checkpoints are not supported by this engine build yet.")
    }
}

// ---------------------------------------------------------------------------------------------
// The list of computers
// ---------------------------------------------------------------------------------------------

struct SwitcherCursorTests {
    static let ids: [UInt64] = [10, 20, 30]

    @Test func upAndDownStepThroughTheComputersThenNewComputer() {
        var cursor: SwitcherCursor? = nil
        var seen: [SwitcherCursor] = []
        for _ in 0..<5 {
            cursor = SwitcherCursor.move(cursor, delta: 1, in: Self.ids)
            seen.append(cursor!)
        }
        #expect(seen == [.computer(10), .computer(20), .computer(30), .newComputer, .newComputer])
        #expect(SwitcherCursor.computer(10).move(delta: -1, in: Self.ids) == .computer(10))
        #expect(SwitcherCursor.newComputer.move(delta: -1, in: Self.ids) == .computer(30))
        #expect(SwitcherCursor.move(nil, delta: -1, in: Self.ids) == .newComputer)
    }

    @Test func withNoComputerOnlyNewComputerIsThere() {
        #expect(SwitcherCursor.move(nil, delta: 1, in: []) == .newComputer)
        #expect(SwitcherCursor.newComputer.move(delta: -1, in: []) == .newComputer)
    }

    /// A computer added or dropped above the one picked leaves the cursor on the one picked,
    /// where an index would have slid onto its neighbor.
    @Test func aChangeAboveKeepsTheComputerPicked() {
        let cursor = SwitcherCursor.computer(20)
        #expect(cursor.reconciled(with: [5, 10, 20, 30], previous: Self.ids) == .computer(20))
        #expect(cursor.reconciled(with: [20, 30], previous: Self.ids) == .computer(20))
        #expect(cursor.reconciled(with: [30, 20, 10], previous: Self.ids) == .computer(20))
        #expect(SwitcherCursor.newComputer.reconciled(with: [5], previous: Self.ids) == .newComputer)
    }

    @Test func droppingThePickedComputerFallsToItsNeighbor() {
        #expect(SwitcherCursor.computer(20).reconciled(with: [10, 30], previous: Self.ids) == .computer(30))
        #expect(SwitcherCursor.computer(30).reconciled(with: [10, 20], previous: Self.ids) == .computer(20))
        #expect(SwitcherCursor.computer(20).reconciled(with: [10], previous: Self.ids) == .computer(10))
        #expect(SwitcherCursor.computer(20).reconciled(with: [], previous: Self.ids) == .newComputer)
    }

    @Test func aStaleCursorMovesFromTheEnds() {
        #expect(SwitcherCursor.computer(99).move(delta: 1, in: Self.ids) == .computer(10))
        #expect(SwitcherCursor.computer(99).move(delta: -1, in: Self.ids) == .newComputer)
    }
}
