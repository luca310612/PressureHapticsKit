import Foundation
import os

struct TrackpadInputFrame: Sendable {
    struct Release: Sendable {
        let token: UInt64
        let touches: [TrackpadTouchSample]
        let timestamp: TimeInterval
        let sequence: UInt64
    }

    let touches: [TrackpadTouchSample]
    let timestamp: TimeInterval
    let sequence: UInt64
    let touchOrder: [Int32]
    /// Tokens distinguish a continuing contact from a reused contact ID.
    let contactTokens: [Int32: UInt64]
    let latestRelease: Release?
}

/// Tracks contact lifetimes on the producer thread and keeps only the latest
/// pending frame and the most recent transition to no active contacts.
final class TrackpadFrameBuffer: Sendable {
    let stream: AsyncStream<TrackpadInputFrame>
    private let continuation: AsyncStream<TrackpadInputFrame>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var touchOrder: [Int32] = []
        var contactTokens: [Int32: UInt64] = [:]
        var nextToken: UInt64 = 0
        var sequence: UInt64 = 0
        var latestRelease: TrackpadInputFrame.Release?
        var isFinished = false
    }

    init() {
        let (stream, continuation) = AsyncStream<TrackpadInputFrame>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        self.stream = stream
        self.continuation = continuation
    }

    func receive(_ touches: [TrackpadTouchSample], timestamp: TimeInterval) {
        state.withLock { state in
            guard !state.isFinished else { return }
            state.sequence &+= 1
            let activeTouches = touches.filter { $0.phase.isTouching && $0.pressure.isFinite }
            let activeIDs = Set(activeTouches.map(\.id))
            if activeIDs.isEmpty && !state.contactTokens.isEmpty {
                // A new contact gets a new token before any subsequent release.
                state.latestRelease = .init(token: state.nextToken, touches: touches, timestamp: timestamp, sequence: state.sequence)
            }
            state.touchOrder.removeAll { !activeIDs.contains($0) }
            state.contactTokens = state.contactTokens.filter { activeIDs.contains($0.key) }
            for touch in activeTouches where state.contactTokens[touch.id] == nil {
                state.nextToken &+= 1
                state.contactTokens[touch.id] = state.nextToken
                state.touchOrder.append(touch.id)
            }
            continuation.yield(TrackpadInputFrame(
                touches: touches,
                timestamp: timestamp,
                sequence: state.sequence,
                touchOrder: state.touchOrder,
                contactTokens: state.contactTokens,
                latestRelease: state.latestRelease
            ))
        }
    }

    func resetContacts() {
        state.withLock { state in
            state.touchOrder.removeAll(keepingCapacity: true)
            state.contactTokens.removeAll(keepingCapacity: true)
            state.latestRelease = nil
        }
    }

    func finish() {
        state.withLock { state in
            state.isFinished = true
            continuation.finish()
        }
    }
}
