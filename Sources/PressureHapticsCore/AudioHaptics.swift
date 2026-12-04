import Accelerate
import AVFoundation
import Foundation

/// A frequency band and its relative gain in the pulse mapping.
public struct AudioHapticBand: Sendable, Hashable {
    public let frequencies: Range<Double>
    public let gain: Double

    public init(frequencies: Range<Double>, gain: Double = 1) {
        self.frequencies = frequencies
        self.gain = gain
    }
}

/// Analysis of one audio window at its caller-supplied monotonic timestamp.
public struct AudioHapticFrame: Sendable, Hashable {
    public let timestamp: TimeInterval
    public let rms: Double
    public let envelope: Double
    public let bands: [Double]
    public let isBeat: Bool
    public let pulse: HapticCommand?
}

/// Analyzes a single sequence of PCM windows using a Hann-windowed FFT.
/// Give each audio stream its own analyzer and call it serially.
public final class AudioHaptics {
    public let frameCount: Int
    public let bands: [AudioHapticBand]
    public let gain: Double
    public let noiseGate: Double
    private let setup: OpaquePointer
    private let window: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var input: [Float]
    private let zero: [Float]
    private var lastTime: TimeInterval?
    private var lastBeat: TimeInterval?
    private var envelope = 0.0
    private var previousBass = 0.0
    private var averageBass = 0.0

    public init(
        frameCount: Int = 1024,
        bands: [AudioHapticBand] = [
            .init(frequencies: 20..<200, gain: 1),
            .init(frequencies: 200..<1000, gain: 0.6),
            .init(frequencies: 1000..<5000, gain: 0.25)
        ],
        gain: Double = 1, noiseGate: Double = 0.015
    ) throws {
        guard (64...8192).contains(frameCount), frameCount.nonzeroBitCount == 1,
              (1...16).contains(bands.count),
              bands.allSatisfy({ $0.frequencies.lowerBound >= 0 &&
                  $0.frequencies.upperBound.isFinite && !$0.frequencies.isEmpty && (0...10).contains($0.gain) }),
              (0...10).contains(gain), (0...1).contains(noiseGate),
              let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(frameCount), .FORWARD) else {
            throw HapticError.invalidConfiguration
        }
        self.frameCount = frameCount
        self.bands = bands
        self.gain = gain
        self.noiseGate = noiseGate
        self.setup = setup
        var window = Array(repeating: Float.zero, count: frameCount)
        vDSP_hann_window(&window, vDSP_Length(frameCount), Int32(vDSP_HANN_NORM))
        self.window = window
        zero = Array(repeating: 0, count: frameCount)
        real = zero
        imaginary = zero
        input = zero
    }

    deinit { vDSP_DFT_DestroySetup(setup) }

    public func reset() {
        lastTime = nil
        lastBeat = nil
        envelope = 0
        previousBass = 0
        averageBass = 0
    }

    /// Analyzes a normalized mono Float32 PCM window.
    public func consume(samples: [Float], sampleRate: Double, timestamp: TimeInterval) throws -> AudioHapticFrame {
        guard samples.count == frameCount, samples.allSatisfy({ (-1...1).contains($0) }),
              (1_000...384_000).contains(sampleRate) else { throw HapticError.invalidConfiguration }
        guard timestamp.isFinite, timestamp >= 0, lastTime.map({ timestamp > $0 }) ?? true else {
            throw HapticError.invalidTimestamp
        }
        let dt = lastTime.map { timestamp - $0 } ?? Double(frameCount) / sampleRate
        lastTime = timestamp
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(frameCount))
        vDSP_vmul(samples, 1, window, 1, &input, 1, vDSP_Length(frameCount))
        vDSP_DFT_Execute(setup, input, zero, &real, &imaginary)
        let binWidth = sampleRate / Double(frameCount)
        let energies = bands.map { band in
            let lower = Int(min(Double(frameCount / 2), max(1, ceil(band.frequencies.lowerBound / binWidth))))
            let upper = Int(min(Double(frameCount / 2), max(1, ceil(band.frequencies.upperBound / binWidth))))
            let power = (lower..<upper).reduce(0.0) { total, bin in
                let x = Double(real[bin])
                let y = Double(imaginary[bin])
                return total + x * x + y * y
            }
            return sqrt(power) * 2 / Double(frameCount)
        }
        let raw = Double(rms)
        let source = raw >= noiseGate ? raw : 0
        let smoothing = source > envelope ? 0.015 : 0.12
        envelope += (source - envelope) * (1 - exp(-dt / smoothing))
        let bass = energies.first ?? 0
        let isBeat = source > 0 && bass >= max(0.02, averageBass * 1.5) &&
            bass - previousBass > 0.025 && (lastBeat.map { timestamp - $0 >= 0.15 } ?? true)
        if isBeat { lastBeat = timestamp }
        averageBass += (bass - averageBass) * (1 - exp(-dt / 0.35))
        previousBass = bass
        let mapping = zip(energies, bands).reduce(0.0) { $0 + $1.0 * $1.1.gain }
        let intensity = min(1, gain * (envelope * 0.45 + mapping + (isBeat ? 0.2 : 0)))
        let pulse: HapticCommand? = source > 0 && intensity > 0 ? .pulse(intensity: Float(intensity)) : nil
        return .init(timestamp: timestamp, rms: raw, envelope: envelope,
                     bands: energies, isBeat: isBeat, pulse: pulse)
    }

    /// Mixes one Float32, Int16, or Int32 AVFoundation PCM window to mono.
    public func consume(_ buffer: AVAudioPCMBuffer, timestamp: TimeInterval) throws -> AudioHapticFrame {
        let channels = Int(buffer.format.channelCount)
        guard buffer.frameLength == frameCount, channels > 0, channels <= 32 else {
            throw HapticError.invalidConfiguration
        }
        let stride = buffer.stride
        let interleaved = buffer.format.isInterleaved
        var mono = Array(repeating: Float.zero, count: frameCount)
        for channel in 0..<channels {
            let pointer = interleaved ? 0 : channel
            let offset = interleaved ? channel : 0
            if let data = buffer.floatChannelData {
                for i in mono.indices { mono[i] += data[pointer][i * stride + offset] / Float(channels) }
            } else if let data = buffer.int16ChannelData {
                for i in mono.indices { mono[i] += Float(data[pointer][i * stride + offset]) / (32768 * Float(channels)) }
            } else if let data = buffer.int32ChannelData {
                for i in mono.indices { mono[i] += Float(data[pointer][i * stride + offset]) / (2147483648 * Float(channels)) }
            } else {
                throw HapticError.invalidConfiguration
            }
        }
        return try consume(samples: mono, sampleRate: buffer.format.sampleRate, timestamp: timestamp)
    }
}

extension HapticEngine {
    /// Schedules an audio-mapped pulse on the engine clock.
    /// Supply the corresponding audio presentation time in uptime seconds.
    @discardableResult
    public func play(_ frame: AudioHapticFrame, presentationTime: TimeInterval? = nil) throws -> UUID? {
        guard let command = frame.pulse else { return nil }
        var options = HapticPlaybackOptions()
        options.startTime = presentationTime ?? frame.timestamp
        return try play(command, options: options)
    }
}
