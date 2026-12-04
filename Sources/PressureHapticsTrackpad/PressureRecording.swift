import Foundation
import PressureHapticsCore

/// A versioned sequence of timestamped input frames suitable for replay.
public struct PressureRecording: Codable, Sendable {
    public let frames: [PressureInputFrame]
    public static let maximumFrameCount = 100_000

    public init(frames: [PressureInputFrame]) throws {
        guard frames.count <= Self.maximumFrameCount,
              frames.allSatisfy({ $0.timestamp.isFinite && $0.timestamp >= 0 }),
              zip(frames, frames.dropFirst()).allSatisfy({ $0.timestamp < $1.timestamp }) else {
            throw HapticError.invalidConfiguration
        }
        self.frames = frames
    }

    private enum CodingKeys: String, CodingKey { case version, frames }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .version) == 1 else {
            throw HapticError.invalidConfiguration
        }
        try self.init(frames: values.decode([PressureInputFrame].self, forKey: .frames))
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(1, forKey: .version)
        try values.encode(frames, forKey: .frames)
    }

    /// Replays one frame per iteration and preserves recorded timing. Consumer
    /// backpressure naturally prevents a backlog. Use nil speed for offline replay.
    public func replay(
        speed: Double? = 1,
        clock: any HapticClock = UptimeHapticClock()
    ) throws -> AsyncThrowingStream<PressureInputFrame, any Error> {
        guard speed.map({ (0.1...10).contains($0) }) ?? true else { throw HapticError.invalidConfiguration }
        let frames = self.frames
        let origin = clock.now
        let start = frames.first?.timestamp ?? 0
        let iterator = ReplayIterator(frames: frames, speed: speed, clock: clock, origin: origin, start: start)
        return AsyncThrowingStream(unfolding: iterator.next)
    }

    private actor ReplayIterator {
        let frames: [PressureInputFrame]
        let speed: Double?
        let clock: any HapticClock
        let origin: TimeInterval
        let start: TimeInterval
        var index = 0
        var isReading = false

        init(frames: [PressureInputFrame], speed: Double?, clock: any HapticClock, origin: TimeInterval, start: TimeInterval) {
            self.frames = frames
            self.speed = speed
            self.clock = clock
            self.origin = origin
            self.start = start
        }

        func next() async throws -> PressureInputFrame? {
            try Task.checkCancellation()
            guard !isReading else { throw HapticError.invalidConfiguration }
            guard frames.indices.contains(index) else { return nil }
            isReading = true
            defer { isReading = false }
            let frame = frames[index]
            if let speed { try await clock.sleep(until: origin + (frame.timestamp - start) / speed) }
            try Task.checkCancellation()
            index += 1
            return frame
        }
    }

    /// Exports one row per contact and an empty contact row for release frames.
    public func csv() -> String {
        var text = "timestamp,sequence,contactID,generation,x,y,rawPressure,phase\n"
        for frame in frames {
            let sequence = frame.sequence.map { String($0) } ?? ""
            let prefix = "\(frame.timestamp),\(sequence),"
            if frame.touches.isEmpty { text += prefix + ",,,,,\n" }
            for touch in frame.touches {
                let generation = frame.contactGenerations[touch.id].map { String($0) } ?? ""
                text += prefix + "\(touch.id),\(generation),\(touch.position.x),\(touch.position.y),\(touch.pressure),\(touch.phase.rawValue)\n"
            }
        }
        return text
    }
}
