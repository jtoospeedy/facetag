import Darwin

/// A point on the phone's monotonic clock (`CLOCK_UPTIME_RAW`, the same base as
/// `mach_absolute_time` and OSSignposter).
///
/// Frames and motion samples are both stamped with this when they *arrive on the
/// phone*. The glasses' own clocks are not used for alignment, because the SDK does
/// not document how the video and motion clocks relate (Phase 0 answer 15). A tunable
/// offset lives in `FOVCalibration`.
public struct MonotonicTime: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let nanoseconds: UInt64

    public init(nanoseconds: UInt64) {
        self.nanoseconds = nanoseconds
    }

    /// The current time on the phone's monotonic clock.
    public static func now() -> MonotonicTime {
        MonotonicTime(nanoseconds: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
    }

    /// Signed interval `self - earlier`, in milliseconds.
    public func milliseconds(since earlier: MonotonicTime) -> Double {
        (Double(nanoseconds) - Double(earlier.nanoseconds)) / 1_000_000
    }

    /// Signed interval `self - earlier`, in seconds.
    public func seconds(since earlier: MonotonicTime) -> Double {
        milliseconds(since: earlier) / 1_000
    }

    /// This time shifted by a signed number of seconds (clamped at zero).
    public func adding(seconds: Double) -> MonotonicTime {
        let shifted = Double(nanoseconds) + seconds * 1_000_000_000
        return MonotonicTime(nanoseconds: UInt64(max(0, shifted.rounded())))
    }

    public static func < (lhs: MonotonicTime, rhs: MonotonicTime) -> Bool {
        lhs.nanoseconds < rhs.nanoseconds
    }

    public var description: String {
        String(format: "t=%.3fs", Double(nanoseconds) / 1_000_000_000)
    }
}
