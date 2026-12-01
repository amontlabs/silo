/// Where Overview draws a fork from: the checkpoint it was made from, on the lane of a computer
/// that holds it.
///
/// A fork names the computer it was forked from and that computer's checkpoint. The computer may
/// not hold the checkpoint itself: a fork made at a checkpoint its source inherited (`F1` forked
/// from `P` at `#5`, then `F2` from `F1` at `#5`, which `F1` never took) is drawn from the
/// computer up the line that took it.
public enum ForkSource {
    /// The first computer, walking up from `parentComputer` along `parentOf`, whose lane is
    /// `shown` and `holds` `parentCheckpoint`. nil when none does: the parent is not shown, its
    /// checkpoints are not read, or it was dropped.
    public static func lane(
        parentComputer: UInt64?, parentCheckpoint: UInt64?, of computer: UInt64, shown: Set<UInt64>,
        parentOf: (UInt64) -> UInt64?, holds: (_ lane: UInt64, _ checkpoint: UInt64) -> Bool
    ) -> UInt64? {
        guard let checkpoint = parentCheckpoint else { return nil }
        var seen: Set<UInt64> = [computer]
        var current = parentComputer
        while let c = current, seen.insert(c).inserted {
            if shown.contains(c), holds(c, checkpoint) { return c }
            current = parentOf(c)
        }
        return nil
    }

    /// What a fork's row says of where it came from when no line is drawn to it from that
    /// checkpoint: while its parent's checkpoints are read, when they could not be, or when no
    /// computer shown holds it. nil for a computer set up from nothing, or one a line is drawn to.
    public static func originLabel(parentCheckpoint: UInt64?, connected: Bool) -> String? {
        guard let parentCheckpoint, !connected else { return nil }
        return "from #\(parentCheckpoint)"
    }
}
