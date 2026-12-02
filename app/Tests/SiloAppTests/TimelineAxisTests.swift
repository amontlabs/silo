import Foundation
import Testing

@testable import SiloAppUI

/// The time axis of Overview's timeline, from checkpoint times as the engine sends them.
@Suite struct TimelineAxisTests {
    /// Two checkpoint times more than an `Int64` of nanoseconds apart, about 292 years, as a
    /// corrupt engine can send them: the axis places both, in order, and a moment between them
    /// between them, without trapping.
    @Test func timesFurtherApartThanAnInt64HoldsArePlaced() {
        let times: [Int64] = [-6_000_000_000_000_000_000, 6_000_000_000_000_000_000]
        let axis = TimelineAxis(times: times, viewportWidth: 800)
        #expect(axis.positions.count == 2)
        #expect(axis.positions[0] < axis.positions[1])
        let middle = axis.x(0, endX: axis.width)
        #expect(middle > axis.positions[0] && middle < axis.positions[1])
        #expect(TimelineAxis.span(Int64.min, Int64.max) > 0)
        #expect(TimelineAxis.span(1_000, 3_000) == 2_000)
    }
}
