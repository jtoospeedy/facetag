import os

/// A one-value mailbox: the core of the frame-drop discipline.
///
/// A producer `put`s values; if the consumer hasn't taken the previous one yet, it is
/// replaced and counted as dropped. The consumer always gets the newest value. At most
/// one value is ever pending, so a slow consumer can never build a queue.
///
/// Single consumer only: one `next()` call may be waiting at a time.
public final class LatestValueSlot<Value: Sendable>: Sendable {
    private struct State: Sendable {
        var pending: Value?
        var waiter: CheckedContinuation<Value?, Never>?
        var droppedCount: UInt64 = 0
        var deliveredCount: UInt64 = 0
        var isFinished = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Offers a value. Returns true if it replaced an older value nobody had taken yet.
    @discardableResult
    public func put(_ value: Value) -> Bool {
        let (waiter, replaced) = state.withLock { s -> (CheckedContinuation<Value?, Never>?, Bool) in
            if s.isFinished { return (nil, false) }
            if let waiter = s.waiter {
                s.waiter = nil
                s.deliveredCount += 1
                return (waiter, false)
            }
            let replaced = s.pending != nil
            if replaced { s.droppedCount += 1 }
            s.pending = value
            return (nil, replaced)
        }
        waiter?.resume(returning: value)
        return replaced
    }

    /// Waits for the next value. Returns nil once `finish()` has been called and nothing is pending.
    public func next() async -> Value? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            let immediate: Value?? = state.withLock { s in
                if let pending = s.pending {
                    s.pending = nil
                    s.deliveredCount += 1
                    return .some(pending)
                }
                if s.isFinished { return .some(nil) }
                precondition(s.waiter == nil, "LatestValueSlot supports a single consumer")
                s.waiter = continuation
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
    }

    /// Ends the slot. A waiting consumer gets nil; later `put`s are ignored.
    public func finish() {
        let waiter = state.withLock { s -> CheckedContinuation<Value?, Never>? in
            s.isFinished = true
            let waiter = s.waiter
            s.waiter = nil
            return waiter
        }
        waiter?.resume(returning: nil)
    }

    /// Values replaced before anyone took them.
    public var droppedCount: UInt64 { state.withLock { $0.droppedCount } }
    /// Values handed to the consumer.
    public var deliveredCount: UInt64 { state.withLock { $0.deliveredCount } }
    /// Whether a value is waiting right now (0 or 1 pending, never more).
    public var hasPending: Bool { state.withLock { $0.pending != nil } }
}
