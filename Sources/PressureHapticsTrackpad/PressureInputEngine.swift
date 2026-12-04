import Foundation
import PressureHapticsCore

/// A full contact snapshot timed at arrival on a monotonic clock.
public struct PressureInputFrame: Codable, Sendable, Hashable {
    public let touches: [TrackpadTouchSample]
    public let timestamp: TimeInterval
    /// Producer-side IDs for lifetimes that can span dropped frames.
    public let contactGenerations: [Int32: UInt64]
    /// Monotonic producer sequence within a listening session, when available.
    public let sequence: UInt64?

    /// Arrival-to-consumer latency in seconds on the source's monotonic clock.
    public func age(at uptime: TimeInterval) -> TimeInterval? {
        let age = uptime - timestamp
        return age.isFinite && age >= 0 ? age : nil
    }

    public init(
        touches: [TrackpadTouchSample], timestamp: TimeInterval,
        contactGenerations: [Int32: UInt64] = [:], sequence: UInt64? = nil
    ) {
        self.touches = touches
        self.timestamp = timestamp
        self.contactGenerations = contactGenerations
        self.sequence = sequence
    }
}

/// Pressure and motion measurements within one contact lifetime.
public struct PressureContact: Sendable, Hashable {
    public let sample: TrackpadTouchSample
    public let generation: UInt64?
    public let rawPressure: Float
    public let normalizedPressure: Double
    public let delta: Double
    public let velocity: Double
    public let acceleration: Double
    public let maximumPressure: Double
    public let averagePressure: Double
    public let pressureIntegral: Double
    public let duration: TimeInterval
    public let peak: Double?
    public let displacement: SIMD2<Double>
    public let movementVelocity: SIMD2<Double>
    public let movementAcceleration: SIMD2<Double>
    public let distance: Double

    /// Elliptical area using native axes as reported widths, in device units.
    public var contactArea: Double? {
        let axes = sample.axis
        guard axes.x.isFinite, axes.y.isFinite, axes.x > 0, axes.y > 0 else { return nil }
        return .pi * Double(axes.x) * Double(axes.y) / 4
    }

    /// Direction of motion in radians, when there is movement.
    public var direction: Double? {
        movementVelocity == .zero ? nil : atan2(movementVelocity.y, movementVelocity.x)
    }
}

/// Results for one accepted frame. Terminations precede new contacts in this frame.
public struct PressureAnalysis: Sendable {
    public let timestamp: TimeInterval
    public let contacts: [PressureContact]
    public let began: [Int32]
    public let ended: [PressureContact]
    /// Lifetimes cancelled by a gap or palm rejection.
    public let cancelled: Set<Int32>
    public let droppedFrames: UInt64

    public var centroid: SIMD2<Double>? {
        guard !contacts.isEmpty else { return nil }
        return contacts.reduce(.zero) { $0 + SIMD2<Double>($1.sample.position) } / Double(contacts.count)
    }

    public var pressureWeightedCentroid: SIMD2<Double>? {
        let total = contacts.reduce(0) { $0 + $1.normalizedPressure }
        guard total > 0 else { return nil }
        return contacts.reduce(.zero) { $0 + SIMD2<Double>($1.sample.position) * $1.normalizedPressure } / total
    }

    public func distance(between first: Int32, and second: Int32) -> Double? {
        guard let a = contacts.first(where: { $0.sample.id == first }),
              let b = contacts.first(where: { $0.sample.id == second }) else { return nil }
        let offset = SIMD2<Double>(a.sample.position) - SIMD2<Double>(b.sample.position)
        return hypot(offset.x, offset.y)
    }
}

/// Analyzes full-frame input and resets contact history after large gaps.
/// Pressure derivatives are based on filtered values and actual elapsed time.
public struct PressureInputEngine: Sendable {
    private struct ContactState: Sendable {
        var filters: PressureFilterPipeline
        let startPosition: SIMD2<Double>
        var measurement: PressureContact
        var previousDelta: Double
        var previousInterval: TimeInterval
    }

    private let normalize: @Sendable (Float) -> Float
    private var defaultFilters: PressureFilterPipeline
    private var states: [Int32: ContactState] = [:]
    private var lastTime: TimeInterval?
    private var lastSequence: UInt64?
    private let maximumGap: TimeInterval
    private let palmArea: Double?

    public init(
        calibration: PressureCalibration,
        filters: [PressureFilter] = [],
        maximumGap: TimeInterval = 0.1,
        palmArea: Double? = nil
    ) throws {
        try self.init(filters: filters, maximumGap: maximumGap, palmArea: palmArea, normalize: calibration.normalize)
        try calibration.validate()
    }

    public init(
        profile: PressureCalibrationProfile,
        filters: [PressureFilter] = [],
        maximumGap: TimeInterval = 0.1,
        palmArea: Double? = nil
    ) throws {
        try self.init(filters: filters, maximumGap: maximumGap, palmArea: palmArea, normalize: profile.normalize)
    }

    private init(
        filters: [PressureFilter], maximumGap: TimeInterval, palmArea: Double?,
        normalize: @escaping @Sendable (Float) -> Float
    ) throws {
        guard (0.001...10).contains(maximumGap),
              palmArea.map({ $0.isFinite && $0 > 0 }) ?? true else {
            throw PressureFilterError.invalidConfiguration
        }
        self.normalize = normalize
        self.maximumGap = maximumGap
        self.palmArea = palmArea
        defaultFilters = try .init(filters)
    }

    public mutating func replaceFilters(_ filters: [PressureFilter]) throws {
        try defaultFilters.replaceFilters(filters)
        for id in states.keys {
            states[id]?.filters = defaultFilters
            states[id]?.previousInterval = 0
        }
    }

    public mutating func reset() {
        states.removeAll(keepingCapacity: true)
        lastTime = nil
        lastSequence = nil
    }

    /// Rejects invalid, duplicate or out-of-order time and sequence values.
    public mutating func consume(_ frame: PressureInputFrame) -> PressureAnalysis? {
        let time = frame.timestamp
        let dt = lastTime.map { time - $0 } ?? 0
        guard time.isFinite, time >= 0,
              lastTime == nil || dt >= 0.0001 else { return nil }
        let dropped: UInt64
        if let sequence = frame.sequence, let lastSequence {
            guard sequence > lastSequence else { return nil }
            dropped = sequence - lastSequence - 1
        } else {
            dropped = 0
        }
        lastTime = time
        lastSequence = frame.sequence

        var samples: [Int32: TrackpadTouchSample] = [:]
        var order: [Int32] = []
        var palms: Set<Int32> = []
        for sample in frame.touches where sample.phase.isTouching && sample.pressure.isFinite &&
            sample.position.x.isFinite && sample.position.y.isFinite {
            if let palmArea, sample.axis.x > 0, sample.axis.y > 0,
               .pi * Double(sample.axis.x) * Double(sample.axis.y) / 4 >= palmArea {
                palms.insert(sample.id)
                continue
            }
            if samples.updateValue(sample, forKey: sample.id) == nil { order.append(sample.id) }
        }

        var ended: [PressureContact] = []
        var cancelled = palms
        for id in states.keys.sorted() {
            guard let state = states[id] else { continue }
            if dt > maximumGap || samples[id] == nil || state.measurement.generation != frame.contactGenerations[id] {
                ended.append(state.measurement)
                if dt > maximumGap { cancelled.insert(id) }
                states.removeValue(forKey: id)
            }
        }

        var contacts: [PressureContact] = []
        var began: [Int32] = []
        for id in order {
            guard let sample = samples[id] else { continue }
            let previous = states[id]
            var filter = previous?.filters ?? defaultFilters
            let normalized = Double(normalize(sample.pressure))
            let pressure = min(10, max(0, filter.consume(normalized, timestamp: time) ?? normalized))
            let position = SIMD2<Double>(sample.position)
            let startPosition = previous?.startPosition ?? position
            let last = previous?.measurement
            let delta = last.map { pressure - $0.normalizedPressure } ?? 0
            let velocity = last != nil ? delta / dt : 0
            let motion = last.map { (position - SIMD2<Double>($0.sample.position)) / dt } ?? .zero
            let derivativeInterval = ((previous?.previousInterval ?? 0) + dt) / 2
            let hasDerivative = (previous?.previousInterval ?? 0) > 0
            let duration = last.map { $0.duration + dt } ?? 0
            let integral = last.map { $0.pressureIntegral + ($0.normalizedPressure + pressure) * dt / 2 } ?? 0
            let peak = previous.flatMap { $0.previousDelta > 0 && delta < 0 ? $0.measurement.normalizedPressure : nil }
            let result = PressureContact(
                sample: sample, generation: frame.contactGenerations[id], rawPressure: sample.pressure,
                normalizedPressure: pressure, delta: delta, velocity: velocity,
                acceleration: hasDerivative ? (velocity - (last?.velocity ?? 0)) / derivativeInterval : 0,
                maximumPressure: max(pressure, last?.maximumPressure ?? 0),
                averagePressure: duration > 0 ? integral / duration : pressure, pressureIntegral: integral,
                duration: duration, peak: peak, displacement: position - startPosition, movementVelocity: motion,
                movementAcceleration: hasDerivative ? (motion - (last?.movementVelocity ?? .zero)) / derivativeInterval : .zero,
                distance: last.map { $0.distance + hypot(motion.x, motion.y) * dt } ?? 0
            )
            if previous == nil { began.append(id) }
            states[id] = .init(filters: filter, startPosition: startPosition, measurement: result,
                               previousDelta: delta, previousInterval: previous != nil ? dt : 0)
            contacts.append(result)
        }
        return .init(timestamp: time, contacts: contacts, began: began, ended: ended, cancelled: cancelled, droppedFrames: dropped)
    }
}
