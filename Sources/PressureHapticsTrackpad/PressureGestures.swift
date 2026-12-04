import Foundation

/// A recognized touch gesture within a contact or a two-contact pair.
public enum TrackpadGesture: Sendable, Hashable {
    case tap(Int32), doubleTap(Int32), longPress(Int32)
    case swipe(Int32, SIMD2<Double>)
    case pinch(Double), rotation(Double)
    case lightPress(Int32), hardPress(Int32), deepPress(Int32)
    case doublePress(Int32), pressureHold(Int32), rapidPress(Int32), gradualPress(Int32)
    case pressureRelease(Int32), pressureSwipe(Int32)
    case multiFingerPress([Int32])
    case custom(String)
}

/// A stateful recognizer fed by pressure analyses on a monotonic clock.
public struct PressureGestureRecognizer: Sendable {
    /// Thresholds use normalized pressure, seconds, and normalized travel.
    public struct Configuration: Sendable {
        public var light = 2.0
        public var hard = 5.0
        public var deep = 8.0
        public var release = 1.0
        public var holdDuration: TimeInterval = 0.45
        public var doubleInterval: TimeInterval = 0.28
        public var rapidVelocity = 24.0
        public var swipeDistance = 0.12
        public init() {}

        fileprivate var isValid: Bool {
            release >= 0 && release < light && light < hard && hard < deep && deep <= 10 &&
                (0.01...10).contains(holdDuration) && (0.01...2).contains(doubleInterval) &&
                (0...1000).contains(rapidVelocity) && (0.001...2).contains(swipeDistance)
        }
    }

    private struct State: Sendable {
        var pressedAt: TimeInterval?
        var highest = 0
        var didHold = false
        var didSwipe = false
        var didPressureSwipe = false
        var didLongPress = false
    }

    private let configuration: Configuration
    private var states: [Int32: State] = [:]
    private var lastTap: (TimeInterval, SIMD2<Float>)?
    private var lastPress: (TimeInterval, SIMD2<Float>)?
    private var pair: (Int32, Int32, Double, Double)?
    private var wasMultiPress = false
    private var custom: [String: @Sendable (PressureAnalysis) -> Bool] = [:]
    private var activeCustom: Set<String> = []

    public init(configuration: Configuration = .init()) {
        self.configuration = configuration.isValid ? configuration : .init()
    }

    /// Custom conditions fire at the transition from false to true.
    public mutating func setCondition(
        _ name: String, matches: @escaping @Sendable (PressureAnalysis) -> Bool
    ) {
        custom[name] = matches
        activeCustom.remove(name)
    }

    public mutating func reset() {
        states.removeAll()
        activeCustom.removeAll()
        lastTap = nil
        lastPress = nil
        pair = nil
        wasMultiPress = false
    }

    public mutating func consume(_ frame: PressureAnalysis) -> [TrackpadGesture] {
        var gestures: [TrackpadGesture] = []
        let time = frame.timestamp
        let endedIDs = Set(frame.ended.map { $0.sample.id })
        if let (a, b, _, _) = pair, endedIDs.contains(a) || endedIDs.contains(b) { pair = nil }
        for contact in frame.ended {
            let id = contact.sample.id
            let state = states.removeValue(forKey: id)
            if state?.pressedAt != nil { gestures.append(.pressureRelease(id)) }
            if !frame.cancelled.contains(id), contact.duration < 0.23, contact.distance < 0.03 {
                gestures.append(.tap(id))
                if isDouble(lastTap, time: time, position: contact.sample.position) {
                    gestures.append(.doubleTap(id))
                    lastTap = nil
                } else {
                    lastTap = (time, contact.sample.position)
                }
            }
        }

        for contact in frame.contacts {
            let id = contact.sample.id
            let pressure = contact.normalizedPressure
            var state = states[id] ?? State()
            if pressure <= configuration.release, state.pressedAt != nil {
                gestures.append(.pressureRelease(id))
                state = State(didSwipe: state.didSwipe, didLongPress: state.didLongPress)
            }
            if pressure >= configuration.light, state.pressedAt == nil {
                gestures.append(.lightPress(id))
                state.pressedAt = time
                state.highest = 1
                if isDouble(lastPress, time: time, position: contact.sample.position) {
                    gestures.append(.doublePress(id))
                    lastPress = nil
                } else {
                    lastPress = (time, contact.sample.position)
                }
                if contact.velocity >= configuration.rapidVelocity { gestures.append(.rapidPress(id)) }
            }
            if pressure >= configuration.hard, state.highest < 2 {
                gestures.append(.hardPress(id))
                if let start = state.pressedAt, time - start >= 0.15 {
                    gestures.append(.gradualPress(id))
                }
                state.highest = 2
            }
            if pressure >= configuration.deep, state.highest < 3 {
                gestures.append(.deepPress(id))
                state.highest = 3
            }
            if let start = state.pressedAt, !state.didHold, time - start >= configuration.holdDuration {
                gestures.append(.pressureHold(id))
                state.didHold = true
            }
            if !state.didLongPress, contact.duration >= configuration.holdDuration, contact.distance < 0.03 {
                gestures.append(.longPress(id))
                state.didLongPress = true
            }
            let movement = hypot(contact.displacement.x, contact.displacement.y)
            if !state.didSwipe, movement >= configuration.swipeDistance {
                gestures.append(.swipe(id, contact.displacement / movement))
                state.didSwipe = true
            }
            if !state.didPressureSwipe, movement >= configuration.swipeDistance, pressure >= configuration.hard {
                gestures.append(.pressureSwipe(id))
                state.didPressureSwipe = true
            }
            states[id] = state
        }

        let pressing = frame.contacts.filter { $0.normalizedPressure >= configuration.hard }.map { $0.sample.id }.sorted()
        if pressing.count > 1, !wasMultiPress { gestures.append(.multiFingerPress(pressing)) }
        wasMultiPress = pressing.count > 1
        addPairGestures(frame.contacts, to: &gestures)
        for key in custom.keys.sorted() {
            if custom[key]?(frame) == true {
                if activeCustom.insert(key).inserted { gestures.append(.custom(key)) }
            } else {
                activeCustom.remove(key)
            }
        }
        return gestures
    }

    private func isDouble(_ previous: (TimeInterval, SIMD2<Float>)?, time: TimeInterval, position: SIMD2<Float>) -> Bool {
        guard let (firstTime, firstPosition) = previous else { return false }
        let difference = SIMD2<Double>(position) - SIMD2<Double>(firstPosition)
        return time - firstTime >= 0.015 && time - firstTime <= configuration.doubleInterval &&
            hypot(difference.x, difference.y) < 0.12
    }

    private mutating func addPairGestures(_ contacts: [PressureContact], to gestures: inout [TrackpadGesture]) {
        let contacts = contacts.sorted { $0.sample.id < $1.sample.id }
        guard contacts.count == 2 else { pair = nil; return }
        let a = contacts[0].sample
        let b = contacts[1].sample
        let difference = SIMD2<Double>(b.position) - SIMD2<Double>(a.position)
        let distance = hypot(difference.x, difference.y)
        let angle = atan2(difference.y, difference.x)
        if let (first, second, oldDistance, oldAngle) = pair, first == a.id, second == b.id,
           oldDistance > 0.001, distance > 0.001 {
            if distance != oldDistance { gestures.append(.pinch(distance / oldDistance)) }
            let delta = angle - oldAngle
            if delta != 0 { gestures.append(.rotation(atan2(sin(delta), cos(delta)))) }
        }
        pair = (a.id, b.id, distance, angle)
    }
}
