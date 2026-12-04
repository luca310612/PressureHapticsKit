import Foundation

/// A scalar filter whose time parameters use seconds and hertz.
public enum PressureFilter: Codable, Sendable, Hashable {
    case movingAverage(window: Int)
    case exponentialMovingAverage(alpha: Double)
    case lowPass(cutoff: Double)
    case median(window: Int)
    case oneEuro(minCutoff: Double, beta: Double, derivativeCutoff: Double)
    case kalman(processVariance: Double, measurementVariance: Double)
    case deadZone(threshold: Double)
    case hysteresis(width: Double)
    case rejectOutliers(maximumChange: Double)
    case debounce(threshold: Double, duration: TimeInterval)

    fileprivate var isValid: Bool {
        func positive(_ value: Double) -> Bool { value.isFinite && value > 0 }
        return switch self {
        case .movingAverage(let size), .median(let size): (1...256).contains(size)
        case .exponentialMovingAverage(let alpha): (Double.leastNonzeroMagnitude...1).contains(alpha)
        case .lowPass(let frequency): positive(frequency)
        case let .oneEuro(frequency, beta, derivative):
            positive(frequency) && beta.isFinite && beta >= 0 && positive(derivative)
        case let .kalman(process, measurement): positive(process) && positive(measurement)
        case .deadZone(let threshold), .hysteresis(let threshold), .rejectOutliers(let threshold):
            positive(threshold)
        case let .debounce(threshold, duration): positive(threshold) && positive(duration)
        }
    }
}

/// Applies a bounded, ordered chain. Each channel or contact owns its state.
public struct PressureFilterPipeline: Sendable {
    private struct Stage: Sendable {
        let filter: PressureFilter
        var last: Double?
        var lastInput: Double?
        var pendingSince: TimeInterval?
        var window: [Double] = []
        var filteredDerivative = 0.0
        var variance = 1.0

        mutating func apply(_ value: Double, time: TimeInterval, dt: TimeInterval) -> Double {
            let previous = last ?? value
            let lastInput = self.lastInput ?? value
            self.lastInput = value
            let next: Double
            switch filter {
            case .movingAverage(let size):
                push(value, size: size)
                next = window.reduce(0) { $0 + $1 / Double(window.count) }
            case .median(let size):
                push(value, size: size)
                let sorted = window.sorted()
                let middle = sorted.count / 2
                next = sorted.count.isMultiple(of: 2)
                    ? sorted[middle - 1] / 2 + sorted[middle] / 2 : sorted[middle]
            case .exponentialMovingAverage(let alpha):
                next = blend(previous, value, alpha: alpha)
            case .lowPass(let cutoff):
                next = blend(previous, value, alpha: coefficient(cutoff, dt: dt))
            case let .oneEuro(cutoff, beta, derivativeCutoff):
                let derivative = dt > 0 ? (value - lastInput) / dt : 0
                filteredDerivative = blend(filteredDerivative, derivative.isFinite ? derivative : 0,
                                           alpha: coefficient(derivativeCutoff, dt: dt))
                next = blend(previous, value, alpha: coefficient(cutoff + beta * abs(filteredDerivative), dt: dt))
            case let .kalman(process, measurement):
                let predicted = variance + process * dt
                let gain = 1 / (1 + measurement / predicted)
                next = blend(previous, value, alpha: gain)
                variance = measurement * gain
            case .deadZone(let threshold):
                next = abs(value) < threshold ? 0 : value
            case .hysteresis(let width):
                next = abs(value - previous) <= width ? previous : value
            case .rejectOutliers(let maximumChange):
                next = abs(value - lastInput) > maximumChange ? previous : value
            case let .debounce(threshold, duration):
                if abs(value - previous) < threshold {
                    pendingSince = nil
                    next = previous
                } else {
                    let start = pendingSince ?? time
                    pendingSince = start
                    next = time - start >= duration ? value : previous
                    if time - start >= duration { pendingSince = nil }
                }
            }
            let finite = next.isFinite ? next : value
            last = finite
            return finite
        }

        private mutating func push(_ value: Double, size: Int) {
            if window.count == size { window.removeFirst() }
            window.append(value)
        }

        private func coefficient(_ cutoff: Double, dt: TimeInterval) -> Double {
            dt > 0 ? 1 / (1 + 1 / (2 * .pi * cutoff * dt)) : 0
        }

        private func blend(_ previous: Double, _ next: Double, alpha: Double) -> Double {
            previous * (1 - alpha) + next * alpha
        }
    }

    private var stages: [Stage] = []
    private var lastTime: TimeInterval?
    public var filters: [PressureFilter] { stages.map(\.filter) }

    public init(_ filters: [PressureFilter] = []) throws {
        try replaceFilters(filters)
    }

    /// Changes configuration and starts fresh filter state.
    public mutating func replaceFilters(_ filters: [PressureFilter]) throws {
        guard filters.count <= 16, filters.allSatisfy(\.isValid) else {
            throw PressureFilterError.invalidConfiguration
        }
        stages = filters.map { Stage(filter: $0) }
        lastTime = nil
    }

    public mutating func reset() {
        stages = stages.map { Stage(filter: $0.filter) }
        lastTime = nil
    }

    /// Returns nil for invalid samples or repeated/backward timestamps.
    public mutating func consume(_ value: Double, timestamp: TimeInterval) -> Double? {
        guard value.isFinite, timestamp.isFinite, timestamp >= 0,
              lastTime.map({ timestamp > $0 }) ?? true else { return nil }
        let dt = lastTime.map { timestamp - $0 } ?? 0
        lastTime = timestamp
        var output = value
        for index in stages.indices {
            output = stages[index].apply(output, time: timestamp, dt: dt)
        }
        return output
    }
}

public enum PressureFilterError: Error, Sendable {
    case invalidConfiguration
}
