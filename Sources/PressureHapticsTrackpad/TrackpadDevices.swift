import Foundation
import PressureHapticsCore
import PressureHapticsMultitouch

/// An OMS device as seen during enumeration of a process-local session.
public struct TrackpadDevice: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let isBuiltIn: Bool
    public let isSelected: Bool
    public let forceTouch: HapticCapabilities.Availability
    public let haptics: HapticCapabilities.Availability
}

/// Access to the device snapshot exposed by the current OMS dependency.
@MainActor
public enum TrackpadDevices {
    /// Returns OMS's initial discovery snapshot. Its labels can be inferred
    /// by upstream from device family and dimensions.
    public static func devices() -> [TrackpadDevice] {
        let manager = OMSManager.shared
        let current = manager.currentDevice?.deviceID
        return manager.availableDevices.filter { $0.deviceName.localizedCaseInsensitiveContains("trackpad") }.map {
            .init(id: $0.deviceID, name: $0.deviceName, isBuiltIn: $0.isBuiltIn,
                  isSelected: $0.deviceID == current, forceTouch: .unknown, haptics: .unknown)
        }
    }

    /// Selects the OMS input device before starting the listener.
    public static func selectInput(id: String) throws {
        let manager = OMSManager.shared
        guard TrackpadPressureHaptics.activeInstance == nil, !manager.isListening else {
            throw TrackpadPressureHapticsStartError.alreadyListening
        }
        guard let device = manager.availableDevices.first(where: {
            $0.deviceID == id && id != "Unknown" && $0.deviceName.localizedCaseInsensitiveContains("trackpad")
        }) else { throw HapticError.deviceUnavailable }
        HapticOutputGuard.trackpad.invalidatePendingOutput()
        guard manager.selectDevice(device) else { throw HapticError.deviceUnavailable }
    }
}

/// Estimates producer callback rate and coalescing loss over a measurement interval.
public struct PressureInputStatistics: Sendable {
    public private(set) var received: UInt64 = 0
    public private(set) var dropped: UInt64 = 0
    private var firstTime: TimeInterval?
    private var lastTime: TimeInterval?
    private var lastSequence: UInt64?

    public init() {}
    public var elapsed: TimeInterval { (lastTime ?? 0) - (firstTime ?? 0) }
    public var samplesPerSecond: Double? {
        guard elapsed > 0, received > 1 else { return nil }
        return (Double(received - 1) + Double(dropped)) / elapsed
    }
    public var dropFraction: Double? {
        guard received > 1 else { return nil }
        return Double(dropped) / (Double(received - 1) + Double(dropped))
    }

    public mutating func consume(_ frame: PressureInputFrame) {
        guard frame.timestamp.isFinite, lastTime.map({ frame.timestamp > $0 }) ?? true else { return }
        if let previous = lastSequence, let sequence = frame.sequence {
            guard sequence > previous else { return }
            dropped &+= sequence - previous - 1
        }
        received &+= 1
        firstTime = firstTime ?? frame.timestamp
        lastTime = frame.timestamp
        lastSequence = frame.sequence
    }
}
