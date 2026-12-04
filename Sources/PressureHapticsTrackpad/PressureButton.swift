import Foundation
import PressureHapticsCore

/// A pressure-driven button with independent activation and release thresholds.
@MainActor
public final class PressureButton {
    public enum Event: Sendable, Hashable {
        case pressed, released, stage(Int), hold, repeated, analog(Double)
    }

    public let activationThreshold: Double
    public let releaseThreshold: Double
    public let stages: [Double]
    public let clickPattern: HapticPattern?
    public let curve: PressureResponseCurve
    public let holdDuration: TimeInterval
    public let repeatInterval: TimeInterval?
    public private(set) var isPressed = false
    public var onPress: (() -> Void)?
    public var onEvent: ((Event) -> Void)?
    private let engine: HapticEngine?
    private var pressedAt: TimeInterval?
    private var nextRepeat: TimeInterval?
    private var lastTime: TimeInterval?
    private var stage = 0
    private var didHold = false

    public init(
        activationThreshold: Double, releaseThreshold: Double, clickIntensity: Float = 0.8,
        stages: [Double] = [], holdDuration: TimeInterval = 0.45, repeatInterval: TimeInterval? = nil,
        curve: PressureResponseCurve = .linear, clickPattern: HapticPattern? = nil, engine: HapticEngine? = nil
    ) throws {
        guard (0...10).contains(releaseThreshold), (0...10).contains(activationThreshold),
              releaseThreshold < activationThreshold, (0...1).contains(clickIntensity),
              (0.01...60).contains(holdDuration),
              repeatInterval.map({ (1.0 / 30...60).contains($0) }) ?? true,
              stages.allSatisfy({ $0 > activationThreshold && $0 <= 10 }),
              zip(stages, stages.dropFirst()).allSatisfy(<) else { throw HapticError.invalidConfiguration }
        try curve.validate()
        self.activationThreshold = activationThreshold
        self.releaseThreshold = releaseThreshold
        self.stages = stages
        self.holdDuration = holdDuration
        self.repeatInterval = repeatInterval
        self.curve = curve
        self.clickPattern = try clickPattern ?? HapticPattern([.pulse(at: 0, intensity: clickIntensity)])
        self.engine = engine
    }

    /// Pass nil on contact exit. Hold and repeat events follow the input clock.
    @discardableResult
    public func update(pressure: Double?, timestamp: TimeInterval) -> [Event] {
        guard timestamp.isFinite, timestamp >= 0, lastTime.map({ timestamp >= $0 }) ?? true,
              pressure.map(\.isFinite) ?? true else { return [] }
        lastTime = timestamp
        let level = min(10, max(0, pressure ?? 0))
        var events: [Event] = [.analog(curve.map(level / 10))]
        if isPressed, level <= releaseThreshold || pressure == nil {
            isPressed = false
            pressedAt = nil
            nextRepeat = nil
            stage = 0
            didHold = false
            events.append(.released)
        } else if !isPressed, level >= activationThreshold, pressure != nil {
            isPressed = true
            pressedAt = timestamp
            events.append(.pressed)
        }
        if let pressedAt {
            let target = 1 + stages.filter { level >= $0 }.count
            if target > stage {
                for newStage in (stage + 1)...target { events.append(.stage(newStage)) }
                stage = target
            } else if target < stage, level < stages[target - 1] - (activationThreshold - releaseThreshold) {
                stage = target
            }
            if !didHold, timestamp - pressedAt >= holdDuration {
                didHold = true
                events.append(.hold)
                nextRepeat = repeatInterval.map { pressedAt + holdDuration + $0 }
            }
            if let repeatInterval, let nextRepeat, timestamp >= nextRepeat {
                events.append(.repeated)
                self.nextRepeat = nextRepeat + (floor((timestamp - nextRepeat) / repeatInterval) + 1) * repeatInterval
            }
        }
        let shouldClick = events.contains {
            if case .stage = $0 { return true }
            return $0 == .repeated
        }
        if shouldClick, let engine, let clickPattern {
            // The engine publishes acceptance and errors through its result stream.
            _ = try? engine.play(clickPattern)
        }
        for event in events {
            if event == .pressed { onPress?() }
            onEvent?(event)
        }
        return events
    }

    /// Clears input time and button state before starting a new input session.
    public func reset() {
        lastTime = nil
        isPressed = false
        pressedAt = nil
        nextRepeat = nil
        stage = 0
        didHold = false
    }
}
