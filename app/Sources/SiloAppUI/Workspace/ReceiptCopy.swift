import SiloAppCore

/// The Copy button of the receipt strip: idle, copying one receipt, or showing that it copied
/// one. Each copy has its own round, so an export that ends after the strip moved to another
/// receipt, or after a newer copy started, writes nothing to the clipboard.
struct ReceiptCopy: Equatable {
    enum Phase: Equatable {
        case idle
        case copying(ReceiptKey, round: UInt64)
        case copied(ReceiptKey, round: UInt64)
    }

    private(set) var phase: Phase = .idle
    private var lastRound: UInt64 = 0

    var isCopying: Bool {
        if case .copying = phase { return true }
        return false
    }

    var showsCopied: Bool {
        if case .copied = phase { return true }
        return false
    }

    /// Starts a copy of `key`, unless one is under way. Returns its round.
    mutating func begin(_ key: ReceiptKey) -> UInt64? {
        guard !isCopying else { return nil }
        lastRound += 1
        phase = .copying(key, round: lastRound)
        return lastRound
    }

    /// The strip moved to another receipt or went away: a copy under way is forgotten.
    mutating func reset() {
        phase = .idle
    }

    /// The export of copy `round` of `key` ended with `text`, nil when it failed. The text goes
    /// to `write` only while that copy is still the one under way and its task was not
    /// cancelled. True when it was written.
    @discardableResult
    mutating func deliver(
        _ text: String?, key: ReceiptKey, round: UInt64, cancelled: Bool, write: (String) -> Void
    ) -> Bool {
        guard !cancelled, phase == .copying(key, round: round) else { return false }
        guard let text else {
            phase = .idle
            return false
        }
        write(text)
        phase = .copied(key, round: round)
        return true
    }

    /// The "Copied" mark of copy `round` has shown long enough.
    mutating func settle(round: UInt64) {
        if case .copied(_, let shown) = phase, shown == round { phase = .idle }
    }
}
