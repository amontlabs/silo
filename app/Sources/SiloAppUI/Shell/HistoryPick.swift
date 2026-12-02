/// A pick a person made among things the engine numbers, kept with the history it was made in.
///
/// A rebuilt engine numbers its computers, secrets and checkpoints from 1 again, so a pick of
/// one history names another thing in the next, even where the numbers match. Read in any other
/// history, the pick is no pick: a view that keeps its state across a new history cannot act on
/// what was picked in the one before.
struct HistoryPick<Value: Equatable>: Equatable {
    private struct Held: Equatable {
        let value: Value
        let history: String
    }

    private var held: Held?

    init() {}

    /// What was picked, when it was picked in `history`; nil otherwise.
    func value(in history: String?) -> Value? {
        guard let held, held.history == history else { return nil }
        return held.value
    }

    /// Picks `value` in `history`. Nil, or no history shown, leaves nothing picked.
    mutating func set(_ value: Value?, in history: String?) {
        if let value, let history {
            held = Held(value: value, history: history)
        } else {
            held = nil
        }
    }
}
