/// A fixed-size window of the most recent samples with percentile queries.
///
/// Percentiles use the nearest-rank method on the samples currently in the window,
/// so p50 and p95 are always values that were actually observed.
public struct RollingPercentiles: Sendable, Equatable {
    public let capacity: Int
    private var buffer: [Double]
    private var nextIndex = 0
    /// Total samples ever added (not just those still in the window).
    public private(set) var totalCount = 0

    public init(capacity: Int) {
        precondition(capacity > 0, "capacity must be positive")
        self.capacity = capacity
        self.buffer = []
        self.buffer.reserveCapacity(capacity)
    }

    /// Samples currently in the window.
    public var count: Int { buffer.count }
    public var isEmpty: Bool { buffer.isEmpty }

    /// The most recently added sample.
    public private(set) var last: Double?

    public mutating func add(_ value: Double) {
        guard value.isFinite else { return }
        if buffer.count < capacity {
            buffer.append(value)
        } else {
            buffer[nextIndex] = value
        }
        nextIndex = (nextIndex + 1) % capacity
        totalCount += 1
        last = value
    }

    /// Nearest-rank percentile, `p` in 0…100. Nil when the window is empty.
    public func percentile(_ p: Double) -> Double? {
        guard !buffer.isEmpty else { return nil }
        let sorted = buffer.sorted()
        let clamped = min(max(p, 0), 100)
        // Nearest rank: ceil(p/100 * N), 1-based; p = 0 → first element.
        let rank = max(1, Int((clamped / 100 * Double(sorted.count)).rounded(.up)))
        return sorted[min(rank, sorted.count) - 1]
    }

    public var p50: Double? { percentile(50) }
    public var p95: Double? { percentile(95) }

    public mutating func removeAll() {
        buffer.removeAll(keepingCapacity: true)
        nextIndex = 0
        totalCount = 0
        last = nil
    }
}
