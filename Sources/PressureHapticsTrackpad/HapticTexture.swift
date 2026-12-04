import Foundation
import PressureHapticsCore

/// A pulse texture. Cadence describes discrete events on the shared actuator.
public enum HapticTexture: String, CaseIterable, Codable, Sendable {
    case smooth, rough, gravel, metal, wood, rubber, sand, fabric, ice, water, grid, gear, spring

    fileprivate var profile: (spacing: Double, roughness: Double, intensity: Double) {
        switch self {
        case .smooth: (0.08, 0.08, 0.18)
        case .rough: (0.025, 0.75, 0.8)
        case .gravel: (0.032, 0.9, 1)
        case .metal: (0.05, 0.2, 0.85)
        case .wood: (0.041, 0.45, 0.62)
        case .rubber: (0.062, 0.28, 0.47)
        case .sand: (0.019, 0.55, 0.53)
        case .fabric: (0.028, 0.27, 0.37)
        case .ice: (0.075, 0.12, 0.32)
        case .water: (0.048, 0.34, 0.46)
        case .grid: (0.05, 0.05, 0.66)
        case .gear: (0.045, 0.37, 0.88)
        case .spring: (0.055, 0.25, 0.72)
        }
    }
}

/// Parameters for mapping motion and pressure to pulses.
public struct HapticTextureSettings: Sendable, Codable, Hashable {
    public enum Cadence: String, Codable, Sendable { case distance, time }
    public var texture: HapticTexture = .gravel
    public var cadence: Cadence = .distance
    public var intensity = 0.7
    public var scale = 1.0
    public var density = 1.0
    public var roughness = 1.0
    public var spacing = 1.0
    public var randomness = 0.5
    public var pressureSensitivity = 0.8
    public var velocitySensitivity = 0.25
    public var randomSeed: UInt64 = 1
    public init() {}

    fileprivate var isValid: Bool {
        (0...1).contains(intensity) && (0.01...100).contains(scale) &&
            (0.01...100).contains(density) && (0...1).contains(roughness) &&
            (0.01...100).contains(spacing) && (0...1).contains(randomness) &&
            (0...1).contains(pressureSensitivity) && (0...1).contains(velocitySensitivity)
    }
}

/// Position-dependent textures. Later regions take precedence on overlap.
public struct HapticMap: Sendable {
    public struct Region: Sendable {
        public let shape: TrackpadRegionShape
        public let texture: HapticTextureSettings
        public init(shape: TrackpadRegionShape, texture: HapticTextureSettings) {
            self.shape = shape
            self.texture = texture
        }
    }

    public let regions: [Region]
    public init(regions: [Region]) { self.regions = regions }

    public func texture(at position: SIMD2<Double>) -> HapticTextureSettings? {
        regions.last(where: { $0.shape.contains(position) })?.texture
    }
}

/// Generates reproducible, bounded pulse requests as contacts move.
public struct HapticTextureEngine: Sendable {
    private struct State: Sendable {
        var settings: HapticTextureSettings
        var lastPulseDistance: Double
        var lastPulseTime: TimeInterval
        var seed: UInt64
    }

    public var settings: HapticTextureSettings
    public var map: HapticMap?
    private var states: [Int32: State] = [:]

    public init(settings: HapticTextureSettings = .init(), map: HapticMap? = nil) {
        self.settings = settings
        self.map = map
    }

    public mutating func reset() { states.removeAll(keepingCapacity: true) }

    /// Returns at most one current pulse request per contact per analysis.
    public mutating func consume(_ frame: PressureAnalysis) -> [HapticCommand] {
        for contact in frame.ended { states.removeValue(forKey: contact.sample.id) }
        var commands: [HapticCommand] = []
        for contact in frame.contacts {
            let id = contact.sample.id
            let config = map?.texture(at: SIMD2<Double>(contact.sample.position)) ?? settings
            guard config.isValid else { states.removeValue(forKey: id); continue }
            let profile = config.texture.profile
            let step = max(0.001, profile.spacing * config.spacing / (config.scale * config.density))
            var state = states[id] ?? State(settings: config,
                                           lastPulseDistance: contact.distance, lastPulseTime: frame.timestamp,
                                           seed: config.randomSeed &+ UInt64(bitPattern: Int64(id)))
            if state.settings != config {
                state = .init(settings: config,
                              lastPulseDistance: contact.distance, lastPulseTime: frame.timestamp,
                              seed: config.randomSeed &+ UInt64(bitPattern: Int64(id)))
            }
            let ready = config.cadence == .distance
                ? contact.distance - state.lastPulseDistance >= step
                : frame.timestamp - state.lastPulseTime >= max(1.0 / 30, step)
            if ready {
                state.lastPulseDistance = contact.distance
                state.lastPulseTime = frame.timestamp
                state.seed = state.seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let random = Double(state.seed >> 11) / 9_007_199_254_740_992
                let pressure = 1 - config.pressureSensitivity * (1 - contact.normalizedPressure / 10)
                let speed = min(1, hypot(contact.movementVelocity.x, contact.movementVelocity.y))
                let velocity = 1 - config.velocitySensitivity * (1 - speed)
                let grain = 1 - config.roughness * profile.roughness * config.randomness * random
                let strength = Float(config.intensity * profile.intensity * pressure * velocity * grain)
                commands.append(.pulse(intensity: strength))
            }
            states[id] = state
        }
        return commands
    }
}
