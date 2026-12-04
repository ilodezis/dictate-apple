import Foundation

public enum Limits {
    /// A take stops by itself after ten minutes and goes out like any other: at 48 kHz it holds
    /// about 11.5 MB of memory a minute.
    public static let maxRecordingSeconds: TimeInterval = 600

    public static func isOver(since start: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(start) >= maxRecordingSeconds
    }
}

/// Coming back to the screen from the background turns the microphone on again. Coming back from a pulled-down
/// Control Center or a system alert (inactive, never background) leaves a manual "off" alone.
public struct ForegroundGate {
    private var fromBackground = true  // the first activation is the launch

    public init() {}

    public mutating func backgrounded() {
        fromBackground = true
    }

    /// True when this activation follows the background or the launch.
    public mutating func activated() -> Bool {
        defer { fromBackground = false }
        return fromBackground
    }
}

/// Hands out results in the order their work started, whatever order the work finishes in:
/// two quick takes are pasted in the order they were spoken, even when the second one is shorter.
@MainActor
public final class InOrder {
    private var last: Task<Void, Never>?

    public init() {}

    /// Starts `work` now, alongside earlier work; `deliver` waits until every earlier result has been delivered.
    public func run<T: Sendable>(_ work: @escaping @MainActor () async -> T, then deliver: @escaping @MainActor (T) -> Void) {
        let previous = last
        let job = Task { await work() }
        last = Task {
            let value = await job.value
            await previous?.value
            deliver(value)
        }
    }

    /// Returns once everything started so far has been delivered.
    public func idle() async {
        while let current = last {
            await current.value
            if last == current { return }
        }
    }
}
