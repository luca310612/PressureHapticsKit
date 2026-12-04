import Foundation

/// Maps a normalized 0–1 input to a 0–1 response.
public enum PressureResponseCurve: Codable, Sendable, Hashable {
    public struct Point: Codable, Sendable, Hashable {
        public let input: Double
        public let output: Double
        public init(input: Double, output: Double) {
            self.input = input
            self.output = output
        }
    }

    case linear
    case exponential(power: Double)
    case logarithmic(factor: Double)
    case sigmoid(steepness: Double)
    case custom([Point])

    public func validate() throws {
        switch self {
        case .linear: break
        case .exponential(let value), .logarithmic(let value), .sigmoid(let value):
            guard (0.001...100).contains(value) else { throw PressureCalibrationError.invalidRange }
        case .custom(let points):
            guard (2...256).contains(points.count), points.first?.input == 0, points.last?.input == 1,
                  points.allSatisfy({ (0...1).contains($0.input) && (0...1).contains($0.output) }),
                  zip(points, points.dropFirst()).allSatisfy({ $0.input < $1.input }) else {
                throw PressureCalibrationError.invalidRange
            }
        }
    }

    public func map(_ input: Double) -> Double {
        guard input.isFinite, (try? validate()) != nil else { return 0 }
        let x = min(1, max(0, input))
        switch self {
        case .linear: return x
        case .exponential(let power): return pow(x, power)
        case .logarithmic(let factor): return log1p(x * factor) / log1p(factor)
        case .sigmoid(let steepness):
            func sigmoid(_ value: Double) -> Double { 1 / (1 + exp(-steepness * (value - 0.5))) }
            return (sigmoid(x) - sigmoid(0)) / (sigmoid(1) - sigmoid(0))
        case .custom(let points):
            for (a, b) in zip(points, points.dropFirst()) where x <= b.input {
                return a.output + (x - a.input) / (b.input - a.input) * (b.output - a.output)
            }
            return points.last?.output ?? x
        }
    }
}

/// A persistable calibration tied to a device and a user.
public struct PressureCalibrationProfile: Codable, Sendable, Hashable {
    public let deviceID: String
    public let userID: String
    public let calibration: PressureCalibration
    public let curve: PressureResponseCurve
    public let baselineOffset: Float

    public init(
        deviceID: String, userID: String, calibration: PressureCalibration,
        curve: PressureResponseCurve = .linear, baselineOffset: Float = 0
    ) throws {
        try calibration.validate()
        try curve.validate()
        guard baselineOffset.isFinite else { throw PressureCalibrationError.invalidRange }
        self.deviceID = deviceID
        self.userID = userID
        self.calibration = calibration
        self.curve = curve
        self.baselineOffset = baselineOffset
    }

    private enum CodingKeys: String, CodingKey { case deviceID, userID, calibration, curve, baselineOffset }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(deviceID: values.decode(String.self, forKey: .deviceID),
                      userID: values.decode(String.self, forKey: .userID),
                      calibration: values.decode(PressureCalibration.self, forKey: .calibration),
                      curve: values.decodeIfPresent(PressureResponseCurve.self, forKey: .curve) ?? .linear,
                      baselineOffset: values.decodeIfPresent(Float.self, forKey: .baselineOffset) ?? 0)
    }

    /// Estimates endpoints using the median resting and upper percentiles.
    public static func estimate(
        deviceID: String, userID: String, resting: [Float], pressed: [Float]
    ) throws -> Self {
        let baseline = resting.filter(\.isFinite).sorted()
        let upper = pressed.filter(\.isFinite).sorted()
        guard !baseline.isEmpty, !upper.isEmpty else { throw PressureCalibrationError.invalidRange }
        return try .init(deviceID: deviceID, userID: userID, calibration: .init(
            restingPressure: baseline[baseline.count / 2],
            maximumPressure: upper[Int(0.9 * Double(upper.count - 1))]
        ))
    }

    public func normalize(_ rawPressure: Float) -> Float {
        guard rawPressure.isFinite else { return 0 }
        return Float(curve.map(Double(calibration.normalize(corrected(rawPressure))) / 10) * 10)
    }

    public func grams(for rawPressure: Float) -> Float? {
        calibration.grams(for: corrected(rawPressure))
    }

    private func corrected(_ rawPressure: Float) -> Float {
        guard rawPressure.isFinite else { return .nan }
        let limit = Double(Float.greatestFiniteMagnitude)
        return Float(min(limit, max(-limit, Double(rawPressure) - Double(baselineOffset))))
    }
}

/// Tracks resting baseline drift using only explicitly supplied reference samples.
public struct PressureBaselineTracker: Sendable {
    public let profile: PressureCalibrationProfile
    public let maximumOffset: Double
    public let timeConstant: TimeInterval
    public private(set) var offset: Double
    private var lastTime: TimeInterval?

    public init(profile: PressureCalibrationProfile, maximumOffset: Double, timeConstant: TimeInterval = 2) throws {
        guard maximumOffset.isFinite, maximumOffset >= 0,
              (0.001...3600).contains(timeConstant) else { throw PressureCalibrationError.invalidRange }
        self.profile = profile
        self.maximumOffset = maximumOffset
        self.timeConstant = timeConstant
        offset = Double(profile.baselineOffset)
    }

    /// Updates the drift estimate after an application identifies a resting sample.
    public mutating func observeResting(_ rawPressure: Float, timestamp: TimeInterval) {
        guard rawPressure.isFinite, timestamp.isFinite, timestamp >= 0,
              lastTime.map({ timestamp > $0 }) ?? true else { return }
        let dt = lastTime.map { timestamp - $0 } ?? 0
        lastTime = timestamp
        let base = Double(profile.baselineOffset)
        let measured = Double(rawPressure) - Double(profile.calibration.restingPressure)
        let target = min(base + maximumOffset, max(base - maximumOffset, measured))
        offset += (target - offset) * (1 - exp(-dt / timeConstant))
    }

    /// Produces a profile that can be saved or used to initialize an input engine.
    public func calibratedProfile() throws -> PressureCalibrationProfile {
        let limit = Double(Float.greatestFiniteMagnitude)
        return try .init(deviceID: profile.deviceID, userID: profile.userID, calibration: profile.calibration,
                         curve: profile.curve, baselineOffset: Float(min(limit, max(-limit, offset))))
    }
}
