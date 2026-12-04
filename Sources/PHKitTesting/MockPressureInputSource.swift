import Combine
import Foundation
import os
import PHKit

/// A synchronous, manually driven source compatible with live frame buffering.
public final class MockPressureInputSource: TrackpadInputSource, Sendable {
    public typealias Receiver = @Sendable ([TrackpadTouchSample], TimeInterval) -> Void
    private struct State {
        var isListening = false
        var observers: [UUID: Receiver] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let allowsStart: Bool

    public init(allowsStart: Bool = true) { self.allowsStart = allowsStart }
    public var isListening: Bool { state.withLock(\.isListening) }

    public func startListening() -> Bool {
        state.withLock {
            guard allowsStart, !$0.isListening else { return false }
            $0.isListening = true
            return true
        }
    }

    public func stopListening() { state.withLock { $0.isListening = false } }

    public func observe(_ receive: @escaping Receiver) -> AnyCancellable {
        let id = UUID()
        state.withLock { $0.observers[id] = receive }
        return AnyCancellable { [weak self] in
            self?.state.withLock { $0.observers[id] = nil }
        }
    }

    /// Sends a frame through the normal listener path. The listener owns contact generations.
    public func send(_ frame: PressureInputFrame) {
        let observers = state.withLock { $0.isListening ? Array($0.observers.values) : [] }
        for receive in observers { receive(frame.touches, frame.timestamp) }
    }
}

/// Compares outgoing commands with a recorded sequence during replay tests.
@MainActor
public final class ReplayHapticBackend: HapticBackend {
    public let capabilities: HapticCapabilities
    public private(set) var consumed = 0
    private let expected: [HapticCommand]

    public init(expected: [HapticCommand], capabilities: HapticCapabilities = .init(
        availability: .available, supportsIntensityParameter: true,
        supportsActuationID: true, supportsRawCommands: true
    )) {
        self.expected = expected
        self.capabilities = capabilities
    }

    public var isComplete: Bool { consumed == expected.count }

    public func play(_ command: HapticCommand) throws {
        guard expected.indices.contains(consumed), expected[consumed] == command else {
            throw HapticError.backendRejected
        }
        consumed += 1
    }
}
