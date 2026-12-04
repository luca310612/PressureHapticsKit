import Foundation

/// An AppKit feedback kind, also usable as a portable pattern event.
public enum HapticFeedback: String, Codable, Sendable, Hashable {
    case generic, alignment, levelChange
}

/// A command submitted to a selected backend.
public enum HapticCommand: Codable, Sendable, Hashable {
    case pulse(intensity: Float, feedback: HapticFeedback = .generic, actuationID: Int32? = nil)
    case raw(RawHapticCommand)

    /// Checks portable command fields before backend-specific validation.
    public func validate() throws {
        switch self {
        case let .pulse(intensity, _, id):
            guard (0...1).contains(intensity), id.map({ $0 > 0 }) ?? true else {
                throw HapticError.invalidCommand
            }
        case let .raw(command):
            guard command.actuationID > 0, command.rawParameter2.isFinite,
                  command.rawParameter3.isFinite else {
                throw HapticError.invalidCommand
            }
        }
    }
}

/// Features supported by the API path. Availability may be hardware-dependent.
public struct HapticCapabilities: Sendable, Hashable {
    public enum Availability: String, Codable, Sendable, Hashable {
        case available, unavailable, unknown
    }

    public let availability: Availability
    public let supportsIntensityParameter: Bool
    public let supportsActuationID: Bool
    public let supportsRawCommands: Bool
    public let supportsHardwareStop: Bool

    public init(
        availability: Availability = .unknown,
        supportsIntensityParameter: Bool = false,
        supportsActuationID: Bool = false,
        supportsRawCommands: Bool = false,
        supportsHardwareStop: Bool = false
    ) {
        self.availability = availability
        self.supportsIntensityParameter = supportsIntensityParameter
        self.supportsActuationID = supportsActuationID
        self.supportsRawCommands = supportsRawCommands
        self.supportsHardwareStop = supportsHardwareStop
    }
}

/// Errors from validation, scheduling, and output.
public enum HapticError: Error, Sendable, Equatable {
    case invalidCommand
    case invalidConfiguration
    case invalidTimestamp
    case unsupportedCommand
    case deviceUnavailable
    case backendRejected
    case rateLimited
    case dutyCycleLimited
    case emergencyStopped
    case queueFull
}

/// An injectable monotonic time source measured in seconds.
public protocol HapticClock: Sendable {
    var now: TimeInterval { get }
    func sleep(until deadline: TimeInterval) async throws
}

/// The default clock uses system uptime, matching trackpad frame timestamps.
public struct UptimeHapticClock: HapticClock {
    public init() {}
    public var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    public func sleep(until deadline: TimeInterval) async throws {
        let delay = deadline - now
        guard delay.isFinite, delay <= 86_400 else { throw HapticError.invalidTimestamp }
        try await Task.sleep(for: .seconds(max(0, delay)))
    }
}

/// A synchronous output adapter. Main-actor isolation also supports AppKit.
@MainActor
public protocol HapticBackend: AnyObject {
    var capabilities: HapticCapabilities { get }
    func play(_ command: HapticCommand) throws
    func stop()
}

extension HapticBackend {
    public func stop() {}
}

/// Shared output budget for adapters targeting the same physical actuator.
@MainActor
public final class HapticOutputGuard {
    package static let trackpad = HapticOutputGuard()

    public let minimumInterval: TimeInterval
    public private(set) var isEmergencyStopped = false
    package private(set) var stopGeneration: UInt64 = 0
    private var isSuspended = false
    let clock: any HapticClock
    private var lastAttempt: TimeInterval?
    private var burstStart: TimeInterval?
    private var cooldownUntil: TimeInterval?
    private var backends: [WeakBackend] = []

    private struct WeakBackend {
        weak var value: (any HapticBackend)?
    }

    public init(clock: any HapticClock = UptimeHapticClock()) {
        self.clock = clock
        minimumInterval = 1.0 / 30
    }

    package func register(_ backend: any HapticBackend) {
        backends.removeAll { $0.value == nil }
        if !backends.contains(where: { $0.value === backend }) {
            backends.append(WeakBackend(value: backend))
        }
    }

    /// Latches the stop across every output that shares this guard.
    public func emergencyStop() {
        isEmergencyStopped = true
        invalidatePendingOutput()
    }

    package func setSuspended(_ suspended: Bool) {
        isSuspended = suspended
        invalidatePendingOutput()
    }

    package func invalidatePendingOutput() {
        stopGeneration &+= 1
        for backend in backends { backend.value?.stop() }
    }

    /// Permits new requests. Existing queues retain their cancelled generation.
    public func resetEmergencyStop() {
        isEmergencyStopped = false
    }

    var nextAttemptTime: TimeInterval {
        (lastAttempt ?? -minimumInterval) + minimumInterval
    }

    fileprivate func reserve() throws {
        guard !isEmergencyStopped else { throw HapticError.emergencyStopped }
        guard !isSuspended else { throw HapticError.deviceUnavailable }
        let now = clock.now
        guard now.isFinite, now >= 0 else { throw HapticError.invalidTimestamp }
        if let lastAttempt {
            guard now >= lastAttempt else { throw HapticError.invalidTimestamp }
            guard now >= nextAttemptTime else { throw HapticError.rateLimited }
        }
        if let cooldownUntil, now < cooldownUntil { throw HapticError.dutyCycleLimited }
        if lastAttempt.map({ now - $0 >= 0.25 }) ?? true { burstStart = now }
        if let burstStart, now - burstStart >= 5 {
            cooldownUntil = now + 1
            lastAttempt = now
            self.burstStart = nil
            throw HapticError.dutyCycleLimited
        }
        lastAttempt = now
    }
}

/// Validates and limits every send to a backend. A successful send reports
/// backend acceptance, while tactile perception depends on the device.
@MainActor
public final class HapticOutput {
    private let backend: any HapticBackend
    public let outputGuard: HapticOutputGuard

    public init(backend: any HapticBackend, outputGuard: HapticOutputGuard = .init()) {
        self.backend = backend
        self.outputGuard = outputGuard
        outputGuard.register(backend)
    }

    public var capabilities: HapticCapabilities { backend.capabilities }

    /// Sends a command immediately. A zero-intensity pulse is silent.
    public func play(_ command: HapticCommand) throws {
        try command.validate()
        guard !outputGuard.isEmergencyStopped else { throw HapticError.emergencyStopped }
        if case .pulse(0, _, _) = command { return }
        let capabilities = backend.capabilities
        guard capabilities.availability != .unavailable else { throw HapticError.deviceUnavailable }
        switch command {
        case .pulse(_, _, let id) where id != nil && !capabilities.supportsActuationID:
            throw HapticError.unsupportedCommand
        case .raw where !capabilities.supportsRawCommands:
            throw HapticError.unsupportedCommand
        default:
            break
        }
        try outputGuard.reserve()
        try backend.play(command)
    }

    /// Requests a hardware stop when the selected backend offers one.
    public func stop() { backend.stop() }

    /// Stops and latches the budget shared by outputs for this actuator.
    public func emergencyStop() { outputGuard.emergencyStop() }
}

/// In-memory backend for tests and diagnostics.
@MainActor
public final class MockHapticBackend: HapticBackend {
    public let capabilities = HapticCapabilities(
        availability: .available,
        supportsIntensityParameter: true,
        supportsActuationID: true,
        supportsRawCommands: true,
        supportsHardwareStop: true
    )
    public private(set) var commands: [HapticCommand] = []
    public private(set) var stopCount = 0
    public var error: HapticError?
    private let capacity: Int

    public init(capacity: Int = 4096) { self.capacity = max(0, capacity) }

    public func play(_ command: HapticCommand) throws {
        if let error { throw error }
        guard commands.count < capacity else { throw HapticError.queueFull }
        commands.append(command)
    }

    public func stop() { stopCount += 1 }
}
