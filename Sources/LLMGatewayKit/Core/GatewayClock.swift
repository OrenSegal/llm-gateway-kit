import Foundation

/// The time source for breakers, retries and hedging. Production code uses
/// `SystemClock`. Tests and the benchmark inject their own, so time-dependent
/// behavior is reproducible.
public protocol GatewayClock: Sendable {
    func now() -> Date
    /// Suspends for `seconds`. Throws `CancellationError` when the task is cancelled.
    func sleep(seconds: TimeInterval) async throws
}

/// Wall-clock time and `Task.sleep`.
public struct SystemClock: GatewayClock {
    public init() {}

    public func now() -> Date { Date() }

    public func sleep(seconds: TimeInterval) async throws {
        guard seconds > 0 else { return try Task.checkCancellation() }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
