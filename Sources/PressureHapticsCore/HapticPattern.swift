import Foundation

/// A validated pulse timeline, with time expressed in seconds.
public struct HapticPattern: Codable, Sendable, Hashable {
    /// An event at an offset from the beginning of a pattern.
    public struct Event: Codable, Sendable, Hashable {
        public let time: TimeInterval
        public let command: HapticCommand

        public init(at time: TimeInterval, command: HapticCommand) {
            self.time = time
            self.command = command
        }

        public static func pulse(
            at time: TimeInterval, intensity: Float,
            feedback: HapticFeedback = .generic, actuationID: Int32? = nil
        ) -> Self {
            .init(at: time, command: .pulse(intensity: intensity, feedback: feedback, actuationID: actuationID))
        }
    }

    public let events: [Event]
    public let duration: TimeInterval

    /// Equal timestamps keep their input order. Duration can include trailing silence.
    public init(_ events: [Event], duration: TimeInterval? = nil) throws {
        guard (1...4096).contains(events.count),
              events.allSatisfy({ (0...60).contains($0.time) }) else {
            throw HapticError.invalidConfiguration
        }
        for event in events { try event.command.validate() }
        let sorted = events.sorted { $0.time < $1.time }
        let last = sorted[sorted.count - 1].time
        let duration = duration ?? last
        guard (last...60).contains(duration) else { throw HapticError.invalidConfiguration }
        self.events = sorted
        self.duration = duration
    }

    private enum CodingKeys: String, CodingKey { case events, duration }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(values.decode([Event].self, forKey: .events),
                      duration: values.decodeIfPresent(TimeInterval.self, forKey: .duration))
    }

    /// Places another pattern after this one, with an optional gap.
    public func appending(_ next: Self, gap: TimeInterval = 0) throws -> Self {
        guard (0...60).contains(gap) else { throw HapticError.invalidConfiguration }
        let offset = duration + gap
        return try .init(events + next.events.map { .init(at: offset + $0.time, command: $0.command) },
                         duration: offset + next.duration)
    }
}

/// ADSR gain sampled at each pulse. The release ends at the pattern duration.
public struct HapticEnvelope: Codable, Sendable, Hashable {
    public let attack: TimeInterval
    public let decay: TimeInterval
    public let sustain: Float
    public let release: TimeInterval

    public init(attack: TimeInterval = 0, decay: TimeInterval = 0, sustain: Float = 1, release: TimeInterval = 0) {
        self.attack = attack
        self.decay = decay
        self.sustain = sustain
        self.release = release
    }

    func validate(duration: TimeInterval) throws {
        guard (0...duration).contains(attack), (0...duration).contains(decay),
              (0...duration).contains(release), attack + decay + release <= duration,
              (0...1).contains(sustain) else { throw HapticError.invalidConfiguration }
    }

    func gain(at time: TimeInterval, duration: TimeInterval) -> Float {
        if time < attack { return Float(time / attack) }
        if time < attack + decay { return 1 + (sustain - 1) * Float((time - attack) / decay) }
        if release > 0, time >= duration - release {
            return sustain * Float((duration - time) / release)
        }
        return sustain
    }
}

/// Built-in pulse patterns intended as starting points for interaction design.
public enum HapticPreset: String, CaseIterable, Sendable {
    case click, doubleClick, impact, collision, heartbeat, engine, explosion, notification, success, warning, error

    public var pattern: HapticPattern {
        let pulses: [(TimeInterval, Float)] = switch self {
        case .click: [(0, 0.55)]
        case .doubleClick: [(0, 0.55), (0.11, 0.55)]
        case .impact: [(0, 1)]
        case .collision: [(0, 1), (0.06, 0.4)]
        case .heartbeat: [(0, 0.8), (0.15, 0.45)]
        case .engine: [(0, 0.45), (0.08, 0.35), (0.16, 0.45)]
        case .explosion: [(0, 1), (0.05, 0.8), (0.10, 0.5), (0.18, 0.3)]
        case .notification: [(0, 0.45), (0.14, 0.7)]
        case .success: [(0, 0.3), (0.07, 0.55), (0.14, 0.85)]
        case .warning: [(0, 0.7), (0.2, 0.7)]
        case .error: [(0, 0.9), (0.08, 0.7), (0.24, 0.9)]
        }
        // The static table only contains already-validated pulse values.
        return try! HapticPattern(pulses.map { .pulse(at: $0.0, intensity: $0.1) },
                                  duration: (pulses.last?.0 ?? 0) + 0.06)
    }
}
