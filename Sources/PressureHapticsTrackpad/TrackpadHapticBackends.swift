import AppKit
import PressureHapticsCore
import PressureHapticsMultitouch

extension HapticOutput {
    /// Public AppKit route. Positive intensities request the selected system
    /// pattern at its system-defined strength. Hardware availability is unknown.
    public static func appKit() -> HapticOutput {
        TrackpadPower.observe()
        return .init(backend: AppKitHapticBackend(), outputGuard: .trackpad)
    }

    /// Uses the OMS built-in actuator route and conservatively limits raw commands
    /// to the parameter family used by the existing seven-stage profile.
    public static func openMultitouchSupport() -> HapticOutput {
        TrackpadPower.observe()
        return .init(backend: OMSHapticBackend(manager: .shared), outputGuard: .trackpad)
    }
}

@MainActor
private final class AppKitHapticBackend: HapticBackend {
    var capabilities: HapticCapabilities { .init() }

    func play(_ command: HapticCommand) throws {
        guard case let .pulse(_, feedback, nil) = command else {
            throw HapticError.unsupportedCommand
        }
        let pattern: NSHapticFeedbackManager.FeedbackPattern = switch feedback {
        case .generic: .generic
        case .alignment: .alignment
        case .levelChange: .levelChange
        }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}

@MainActor
private final class OMSHapticBackend: HapticBackend {
    let manager: OMSManager

    init(manager: OMSManager) { self.manager = manager }

    var capabilities: HapticCapabilities {
        .init(
            availability: manager.currentDevice?.isBuiltIn == true ? .unknown : .unavailable,
            supportsIntensityParameter: true,
            supportsActuationID: true,
            supportsRawCommands: true
        )
    }

    func play(_ command: HapticCommand) throws {
        let raw: RawHapticCommand
        switch command {
        case let .raw(value):
            raw = value
        case let .pulse(intensity, _, id):
            let native = max(0.5, intensity * 2)
            let defaultID = PressureHapticProfile.sevenStage.levels.min {
                abs($0.command.rawParameter2 - native) < abs($1.command.rawParameter2 - native)
            }?.command.actuationID ?? 3
            raw = .init(
                actuationID: id ?? defaultID, rawParameter1: 0,
                rawParameter2: native, rawParameter3: 2
            )
        }
        guard [3, 4, 6].contains(raw.actuationID), raw.rawParameter1 == 0,
              (0.5...2).contains(raw.rawParameter2), raw.rawParameter3 == 2 else {
            throw HapticError.unsupportedCommand
        }
        guard manager.triggerRawHaptic(
            actuationID: raw.actuationID, unknown1: raw.rawParameter1,
            unknown2: raw.rawParameter2, unknown3: raw.rawParameter3
        ) else {
            throw HapticError.backendRejected
        }
    }
}
