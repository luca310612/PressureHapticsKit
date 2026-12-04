import Foundation
import os
import PHKit

/// A deterministic monotonic clock advanced explicitly by the test.
public final class ManualHapticClock: HapticClock {
    private struct State {
        var now: TimeInterval
        var sleepers: [UUID: (TimeInterval, CheckedContinuation<Void, any Error>)] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>
    public init(now: TimeInterval = 0) {
        state = OSAllocatedUnfairLock(initialState: State(now: now.isFinite ? max(0, now) : 0))
    }
    public var now: TimeInterval { state.withLock { $0.now } }

    public func sleep(until deadline: TimeInterval) async throws {
        guard deadline.isFinite else { throw HapticError.invalidTimestamp }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = state.withLock { state -> Bool in
                    guard !Task.isCancelled, state.now < deadline else { return true }
                    state.sleepers[id] = (deadline, continuation)
                    return false
                }
                if immediate {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { continuation.resume() }
                }
            }
        } onCancel: {
            let continuation = state.withLock { $0.sleepers.removeValue(forKey: id)?.1 }
            continuation?.resume(throwing: CancellationError())
        }
    }

    public func advance(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0 else { return }
        let sleepers = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            let next = state.now + seconds
            guard next.isFinite else { return [] }
            state.now = next
            let ready = state.sleepers.filter { $0.value.0 <= state.now }
            for id in ready.keys { state.sleepers.removeValue(forKey: id) }
            return ready.values.map { $0.1 }
        }
        for sleeper in sleepers { sleeper.resume() }
    }
}
