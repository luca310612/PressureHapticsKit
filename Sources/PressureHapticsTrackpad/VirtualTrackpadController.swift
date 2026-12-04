import Foundation
import PressureHapticsCore

/// A region in normalized trackpad coordinates.
public enum TrackpadRegionShape: Sendable {
    case rectangle(minimum: SIMD2<Double>, maximum: SIMD2<Double>)
    case circle(center: SIMD2<Double>, radius: Double)
    case polygon([SIMD2<Double>])
    case custom(@Sendable (SIMD2<Double>) -> Bool)

    public func contains(_ point: SIMD2<Double>) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        switch self {
        case let .rectangle(minimum, maximum):
            return point.x >= minimum.x && point.x <= maximum.x && point.y >= minimum.y && point.y <= maximum.y
        case let .circle(center, radius):
            return radius.isFinite && hypot(point.x - center.x, point.y - center.y) <= radius
        case .polygon(let vertices):
            guard vertices.count >= 3, let first = vertices.last else { return false }
            var inside = false
            var previous = first
            for vertex in vertices {
                if (vertex.y > point.y) != (previous.y > point.y),
                   point.x < (previous.x - vertex.x) * (point.y - vertex.y) / (previous.y - vertex.y) + vertex.x {
                    inside.toggle()
                }
                previous = vertex
            }
            return inside
        case .custom(let test):
            return test(point)
        }
    }
}

/// Maps simultaneous contacts to application-local virtual controls.
@MainActor
public final class VirtualTrackpadController {
    public enum Control: Sendable {
        case joystick(relative: Bool)
        case dPad
        case button
        case trigger
        case slider(vertical: Bool)
        case dial
        case scrollWheel(vertical: Bool)
    }

    public struct Region: Sendable {
        public let id: String
        public let shape: TrackpadRegionShape
        public let control: Control
        public let haptic: HapticPattern?
        /// Converts a trackpad position into 0–1 region-local coordinates.
        public let remap: @Sendable (SIMD2<Double>) -> SIMD2<Double>

        public init(id: String, shape: TrackpadRegionShape, control: Control, haptic: HapticPattern? = nil,
                    remap: @escaping @Sendable (SIMD2<Double>) -> SIMD2<Double> = { $0 }) {
            self.id = id
            self.shape = shape
            self.control = control
            self.haptic = haptic
            self.remap = remap
        }
    }

    public struct Event: Sendable, Hashable {
        public enum Value: Sendable, Hashable {
            case entered, exited, axes(SIMD2<Double>), scalar(Double), button(Bool)
        }

        public let regionID: String
        public let contactID: Int32
        public let value: Value
    }

    private struct Key: Hashable {
        let region: String
        let contact: Int32
    }

    private struct State {
        let origin: SIMD2<Double>
        var previous: SIMD2<Double>
        var pressed = false
    }

    public let regions: [Region]
    private let engine: HapticEngine?
    private var states: [Key: State] = [:]

    /// Regions may overlap, and each region ID must be unique.
    public init(regions: [Region], engine: HapticEngine? = nil) throws {
        guard regions.count <= 128, Set(regions.map(\.id)).count == regions.count else {
            throw HapticError.invalidConfiguration
        }
        self.regions = regions
        self.engine = engine
    }

    public func consume(_ frame: PressureAnalysis) -> [Event] {
        var events: [Event] = []
        var seen: Set<Key> = []
        let ended = Set(frame.ended.map { $0.sample.id })
        for region in regions {
            for key in states.keys.filter({ $0.region == region.id && ended.contains($0.contact) }) {
                exit(key, events: &events)
            }
            for contact in frame.contacts {
                let point = SIMD2<Double>(contact.sample.position)
                guard region.shape.contains(point) else { continue }
                let local = region.remap(point)
                guard local.x.isFinite, local.y.isFinite else { continue }
                let position = SIMD2(min(1, max(0, local.x)), min(1, max(0, local.y)))
                let key = Key(region: region.id, contact: contact.sample.id)
                seen.insert(key)
                var state = states[key] ?? State(origin: position, previous: position)
                if states[key] == nil {
                    events.append(.init(regionID: key.region, contactID: key.contact, value: .entered))
                }
                if let value = controlValue(region.control, position: position, state: &state, pressure: contact.normalizedPressure) {
                    events.append(.init(regionID: key.region, contactID: key.contact, value: value))
                    if case .button(true) = value, let pattern = region.haptic, let engine { _ = try? engine.play(pattern) }
                }
                if states[key] == nil, let pattern = region.haptic, let engine {
                    if case .button = region.control {} else { _ = try? engine.play(pattern) }
                }
                state.previous = position
                states[key] = state
            }
        }
        for key in states.keys.filter({ !seen.contains($0) }).sorted(by: {
            ($0.region, $0.contact) < ($1.region, $1.contact)
        }) {
            exit(key, events: &events)
        }
        return events
    }

    public func reset() -> [Event] {
        var events: [Event] = []
        for key in states.keys.sorted(by: { ($0.region, $0.contact) < ($1.region, $1.contact) }) {
            exit(key, events: &events)
        }
        return events
    }

    private func exit(_ key: Key, events: inout [Event]) {
        if states.removeValue(forKey: key)?.pressed == true {
            events.append(.init(regionID: key.region, contactID: key.contact, value: .button(false)))
        }
        events.append(.init(regionID: key.region, contactID: key.contact, value: .exited))
    }

    private func controlValue(_ control: Control, position: SIMD2<Double>, state: inout State, pressure: Double) -> Event.Value? {
        let center = SIMD2<Double>(repeating: 0.5)
        let axes = (position - center) * 2
        switch control {
        case .joystick(let relative):
            let offset = relative ? (position - state.origin) * 2 : axes
            return .axes(offset / max(1, hypot(offset.x, offset.y)))
        case .dPad:
            guard hypot(axes.x, axes.y) >= 0.25 else { return .axes(.zero) }
            let angle = (atan2(axes.y, axes.x) / (.pi / 4)).rounded() * (.pi / 4)
            return .axes(SIMD2(cos(angle).rounded(), sin(angle).rounded()))
        case .button:
            let pressed = state.pressed ? pressure > 1.5 : pressure >= 3
            guard pressed != state.pressed else { return nil }
            state.pressed = pressed
            return .button(pressed)
        case .trigger:
            return .scalar(pressure / 10)
        case .slider(let vertical):
            return .scalar(vertical ? position.y : position.x)
        case .dial:
            let previous = state.previous - center
            guard hypot(axes.x, axes.y) >= 0.05, hypot(previous.x, previous.y) >= 0.025 else { return .scalar(0) }
            let angle = atan2(axes.y, axes.x) - atan2(previous.y, previous.x)
            return .scalar(atan2(sin(angle), cos(angle)) / (2 * .pi))
        case .scrollWheel(let vertical):
            return .scalar(vertical ? position.y - state.previous.y : position.x - state.previous.x)
        }
    }
}
