import Foundation
import AVFoundation
import PHKitTesting
import PressureHapticsCore
import PressureHapticsTrackpad
import Testing

@MainActor
private func eventually(_ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(1)
    while !condition(), clock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
    }
    #expect(condition())
}

struct PHKitSDKTests {
    @Test @MainActor
    func sharedOutputRateLimitAndEmergencyStop() throws {
        let clock = ManualHapticClock()
        let gate = HapticOutputGuard(clock: clock)
        let first = MockHapticBackend()
        let second = MockHapticBackend()
        let output = HapticOutput(backend: first, outputGuard: gate)
        let other = HapticOutput(backend: second, outputGuard: gate)
        try output.play(.pulse(intensity: 0.6))
        #expect(throws: HapticError.rateLimited) { try other.play(.pulse(intensity: 0.4)) }
        clock.advance(0.04)
        try other.play(.pulse(intensity: 0.4))
        #expect(first.commands.count == 1 && second.commands.count == 1)
        output.emergencyStop()
        #expect(first.stopCount == 1 && second.stopCount == 1)
        #expect(throws: HapticError.emergencyStopped) { try other.play(.pulse(intensity: 1)) }
        gate.resetEmergencyStop()
        clock.advance(0.04)
        try output.play(.pulse(intensity: 1))
        #expect(throws: HapticError.invalidCommand) { try output.play(.pulse(intensity: .nan)) }
    }

    @Test @MainActor
    func sustainedOutputEntersCooldown() throws {
        let clock = ManualHapticClock(now: 100)
        let output = HapticOutput(backend: MockHapticBackend(), outputGuard: .init(clock: clock))
        for _ in 0..<125 {
            try output.play(.pulse(intensity: 0.5))
            clock.advance(0.041)
            if clock.now >= 104.96 { break }
        }
        clock.advance(0.08)
        #expect(throws: HapticError.dutyCycleLimited) { try output.play(.pulse(intensity: 0.5)) }
        clock.advance(1.1)
        try output.play(.pulse(intensity: 0.5))
    }

    @Test @MainActor
    func priorityPauseResumeAndQueue() async throws {
        let clock = ManualHapticClock()
        let backend = MockHapticBackend()
        let engine = HapticEngine(output: .init(backend: backend, outputGuard: .init(clock: clock)), clock: clock)
        var settings = HapticChannelSettings()
        settings.priority = 10
        try engine.setChannel(.effects, settings: settings)
        let low = try HapticMixer(engine: engine).play(HapticPattern([.pulse(at: 0, intensity: 0.2)]), channel: .ambient)
        let high = try HapticMixer(engine: engine).play(
            HapticPattern([.pulse(at: 0, intensity: 1), .pulse(at: 0.05, intensity: 0.8)], duration: 0.12),
            channel: .effects
        )
        var options = HapticPlaybackOptions()
        options.conflictPolicy = .queue
        let queued = try engine.play(.pulse(intensity: 0.3), options: options)
        #expect(engine.state(of: queued) == .queued)
        try await eventually { backend.commands.count == 1 }
        #expect(backend.commands == [.pulse(intensity: 1)])
        engine.pause(high)
        clock.advance(0.04)
        try await eventually { engine.state(of: low) == .completed }
        #expect(engine.state(of: high) == .paused)
        engine.resume(high)
        clock.advance(0.055)
        try await eventually { backend.commands.count == 3 }
        #expect(backend.commands.last == .pulse(intensity: 0.8))
        #expect(engine.state(of: queued) == .queued)
        clock.advance(0.075)
        try await eventually { engine.state(of: queued) == .completed }
        #expect(engine.state(of: high) == .completed)
        #expect(backend.commands.last == .pulse(intensity: 0.3))
    }

    @Test @MainActor
    func resettingEmergencyStopDoesNotRevivePlayback() async throws {
        let clock = ManualHapticClock()
        let backend = MockHapticBackend()
        let output = HapticOutput(backend: backend, outputGuard: .init(clock: clock))
        let engine = HapticEngine(output: output, clock: clock)
        let id = try engine.startRepeating(.pulse(intensity: 0.7), frequency: 10)
        try await eventually { backend.commands.count == 1 }
        output.emergencyStop()
        output.outputGuard.resetEmergencyStop()
        clock.advance(0.2)
        #expect(engine.state(of: id) == .cancelled)
        #expect(backend.commands.count == 1)
    }

    @Test
    func serializationAndEnvelopeValidation() throws {
        let pattern = try HapticPreset.click.pattern.appending(HapticPreset.impact.pattern, gap: 0.2)
        let decoder = JSONDecoder()
        #expect(try decoder.decode(HapticPattern.self, from: JSONEncoder().encode(pattern)) == pattern)
        #expect(throws: HapticError.invalidConfiguration) {
            try HapticPattern([.pulse(at: -.infinity, intensity: 0.5)])
        }
        #expect(throws: HapticError.invalidConfiguration) {
            try decoder.decode(HapticPattern.self, from: Data(#"{"events":[],"duration":0}"#.utf8))
        }
    }

    @Test
    func variableTimeDerivativeAndReusedID() throws {
        var input = try PressureInputEngine(calibration: .init(restingPressure: 0, maximumPressure: 10))
        _ = input.consume(frame(time: 0, pressure: 1, sequence: 1))
        let secondValue = input.consume(frame(time: 0.02, pressure: 2, sequence: 2))?.contacts.first
        let second = try #require(secondValue)
        #expect(abs(second.velocity - 50) < 0.001)
        let thirdValue = input.consume(frame(time: 0.06, pressure: 4, sequence: 4))
        let third = try #require(thirdValue)
        let contact = try #require(third.contacts.first)
        #expect(abs(contact.acceleration) < 0.001)
        #expect(abs(contact.pressureIntegral - 0.15) < 0.00001)
        #expect(third.droppedFrames == 1)
        #expect(input.consume(frame(time: 0.06, pressure: 7, sequence: 5)) == nil)
        let reusedValue = input.consume(frame(time: 0.08, pressure: 9, generation: 2, sequence: 6))
        let reused = try #require(reusedValue)
        #expect(reused.ended.first?.generation == 1)
        #expect(reused.began == [1])
        #expect(reused.contacts.first?.velocity == 0)
        let gapValue = input.consume(frame(time: 0.5, pressure: 9, generation: 2, sequence: 7))
        let gap = try #require(gapValue)
        #expect(gap.cancelled == [1])
    }

    @Test
    func filterCompositionAndReset() throws {
        var filters = try PressureFilterPipeline([.median(window: 3), .exponentialMovingAverage(alpha: 0.5)])
        #expect(filters.consume(2, timestamp: 0) == 2)
        #expect(filters.consume(10, timestamp: 0.05) == 4)
        #expect(filters.consume(.nan, timestamp: 0.07) == nil)
        #expect(filters.consume(2, timestamp: 0.1) == 3)
        filters.reset()
        #expect(filters.consume(1, timestamp: 0) == 1)
        #expect(throws: PressureFilterError.invalidConfiguration) {
            try filters.replaceFilters([.movingAverage(window: 0)])
        }
    }

    @Test
    func profileRoundTripAndRecordingReplay() async throws {
        let profile = try PressureCalibrationProfile.estimate(
            deviceID: "test", userID: "user", resting: [0, 1, 1], pressed: [8, 9, 9, 10]
        )
        #expect(profile.normalize(5) == 5)
        let decoded = try JSONDecoder().decode(PressureCalibrationProfile.self, from: JSONEncoder().encode(profile))
        #expect(decoded == profile)
        let frames = [frame(time: 1, pressure: 4), frame(time: 1.05, pressure: 6)]
        let recording = try PressureRecording(frames: frames)
        var received: [PressureInputFrame] = []
        for try await value in try recording.replay(speed: nil) { received.append(value) }
        #expect(received == frames)
        #expect(recording.csv().split(separator: "\n").count == 3)
    }

    @Test @MainActor
    func buttonHysteresisAndRegionExitOnReusedID() throws {
        let button = try PressureButton(activationThreshold: 3, releaseThreshold: 1.5, stages: [6])
        #expect(button.update(pressure: 3, timestamp: 0).contains(.pressed))
        #expect(button.update(pressure: 6, timestamp: 0.02).contains(.stage(2)))
        #expect(!button.update(pressure: 2, timestamp: 0.03).contains(.released))
        #expect(button.update(pressure: 1, timestamp: 0.04).contains(.released))

        let controller = try VirtualTrackpadController(regions: [
            .init(id: "action", shape: .rectangle(minimum: .zero, maximum: .init(repeating: 1)), control: .button)
        ])
        var input = try PressureInputEngine(calibration: .init(restingPressure: 0, maximumPressure: 10))
        let initialValue = input.consume(frame(time: 1, pressure: 5))
        let initial = try #require(initialValue)
        #expect(controller.consume(initial).map(\.value) == [.entered, .button(true)])
        let reuseValue = input.consume(frame(time: 1.02, pressure: 5, generation: 2))
        let reuse = try #require(reuseValue)
        #expect(controller.consume(reuse).map(\.value) == [.button(false), .exited, .entered, .button(true)])
    }

    @Test
    func seededTexturesAreRepeatable() throws {
        var input = try PressureInputEngine(calibration: .init(restingPressure: 0, maximumPressure: 10))
        var first = HapticTextureEngine()
        var second = HapticTextureEngine()
        let initialValue = input.consume(frame(time: 1, pressure: 5))
        let initial = try #require(initialValue)
        #expect(first.consume(initial).isEmpty)
        #expect(second.consume(initial).isEmpty)
        let movingValue = input.consume(frame(time: 1.05, pressure: 5, x: 0.15))
        let moving = try #require(movingValue)
        let expected = first.consume(moving)
        #expect(expected.count == 1)
        #expect(second.consume(moving) == expected)
    }

    @Test @MainActor
    func publicMockInputUsesTheSameOutputLimiter() async throws {
        let clock = ManualHapticClock()
        let backend = MockHapticBackend()
        let source = MockPressureInputSource()
        let output = HapticOutput(backend: backend, outputGuard: .init(clock: clock))
        let listener = TrackpadPressureHaptics(
            calibration: .init(restingPressure: 0, maximumPressure: 10),
            output: output, inputSource: source, clock: clock
        )
        defer { listener.shutdown() }
        var results: [HapticTriggerResult] = []
        listener.onHapticTrigger = { results.append($0) }
        #expect(listener.start())
        source.send(frame(time: clock.now, pressure: 8))
        try await eventually { backend.commands.count == 1 }
        listener.triggerHaptic(level: 1)
        #expect(results.last?.error == .rateLimited)
        clock.advance(0.04)
        listener.triggerHaptic(level: 1)
        #expect(backend.commands.count == 2)
    }

    @Test
    func fftFindsBassAndNoiseGateKeepsSilence() throws {
        let analyzer = try AudioHaptics(frameCount: 1024)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_384, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        buffer.frameLength = 1024
        let channels = try #require(buffer.floatChannelData)
        for i in 0..<1024 {
            let sample = Float(0.5 * sin(2 * Double.pi * 128 * Double(i) / 16_384))
            channels[0][i] = sample
            channels[1][i] = sample
        }
        let bass = try analyzer.consume(buffer, timestamp: 1)
        #expect(bass.bands[0] > bass.bands[1] * 20)
        #expect(abs(bass.rms - 0.35355) < 0.001)
        #expect(bass.isBeat)
        #expect(bass.pulse != nil)
        let silence = try analyzer.consume(samples: Array(repeating: 0, count: 1024), sampleRate: 16_384, timestamp: 1.1)
        #expect(silence.pulse == nil)
    }

    @Test
    func irregularTraceKeepsFiniteAndBoundedStatistics() throws {
        var input = try PressureInputEngine(
            calibration: .init(restingPressure: 100, maximumPressure: 600),
            filters: [.oneEuro(minCutoff: 2, beta: 0.3, derivativeCutoff: 1),
                      .kalman(processVariance: 0.5, measurementVariance: 0.05)]
        )
        var seed = UInt64(7)
        var time = 0.0
        for index in 0..<12_000 {
            seed = seed &* 2_862_933_555_777_941_757 &+ 3_037_000_493
            time += 0.001 + Double(seed % 200) / 10_000
            let value = Float(seed % 10_000) / 8 - 200
            let analysis = input.consume(frame(time: time, pressure: value, generation: UInt64(index / 200)))
            let contact = try #require(analysis?.contacts.first)
            #expect((0...10).contains(contact.normalizedPressure))
            #expect((0...10).contains(contact.averagePressure))
            #expect(contact.velocity.isFinite && contact.acceleration.isFinite)
            #expect(contact.pressureIntegral.isFinite)
        }
    }

    @Test @MainActor
    func concurrentSubmissionsAreBoundedAndDisconnectionFailsPlayback() async throws {
        let clock = ManualHapticClock()
        let backend = MockHapticBackend()
        let engine = HapticEngine(output: .init(backend: backend, outputGuard: .init(clock: clock)))
        let results = await withTaskGroup(of: UUID?.self, returning: [UUID].self) { group in
            for _ in 0..<80 {
                group.addTask {
                    var options = HapticPlaybackOptions()
                    options.startTime = clock.now + 1
                    return try? await engine.play(.pulse(intensity: 1), options: options)
                }
            }
            var ids: [UUID] = []
            for await id in group {
                if let id { ids.append(id) }
            }
            return ids
        }
        #expect(results.count == 64)
        backend.error = .deviceUnavailable
        clock.advance(1)
        try await eventually { results.contains { engine.state(of: $0) == .failed(.deviceUnavailable) } }
        engine.stop()
        #expect(backend.commands.isEmpty)
    }

    @Test @MainActor
    func cancellingAnEventKeepsOtherEventsOnTheTimeline() async throws {
        let clock = ManualHapticClock()
        let backend = MockHapticBackend()
        let engine = HapticEngine(output: .init(backend: backend, outputGuard: .init(clock: clock)))
        let id = try engine.play(HapticPattern([.pulse(at: 0.05, intensity: 0.4), .pulse(at: 0.1, intensity: 0.9)]))
        engine.cancelEvent(at: 0, in: id)
        clock.advance(0.05)
        var results = engine.results.makeAsyncIterator()
        let suppressed = await results.next()
        #expect(suppressed?.disposition == .suppressed)
        #expect(backend.commands.isEmpty)
        clock.advance(0.05)
        try await eventually { backend.commands.count == 1 }
        #expect(backend.commands == [.pulse(intensity: 0.9)])
    }

    @Test @MainActor
    func higherPriorityInterruptsAndEnvelopeAppliesToFuturePulses() async throws {
        let clock = ManualHapticClock()
        let backend = MockHapticBackend()
        let engine = HapticEngine(output: .init(backend: backend, outputGuard: .init(clock: clock)))
        var effect = HapticChannelSettings()
        effect.priority = 10
        try engine.setChannel(.effects, settings: effect)
        var low = HapticPlaybackOptions()
        low.channel = .ambient
        low.startTime = 0.02
        let previous = try engine.play(.pulse(intensity: 0.8), options: low)
        var high = HapticPlaybackOptions()
        high.channel = .effects
        high.conflictPolicy = .interruptLowerPriority
        high.envelope = HapticEnvelope(attack: 0.1)
        let pattern = try HapticPattern([.pulse(at: 0.05, intensity: 1), .pulse(at: 0.1, intensity: 1)], duration: 0.2)
        try engine.setIntensity(0.5)
        let active = try engine.play(pattern, options: high)
        #expect(engine.state(of: previous) == .cancelled)
        clock.advance(0.05)
        try await eventually { backend.commands.count == 1 }
        #expect(backend.commands.first == .pulse(intensity: 0.25))
        try engine.setIntensity(0.25, for: active)
        clock.advance(0.05)
        try await eventually { backend.commands.count == 2 }
        #expect(backend.commands.last == .pulse(intensity: 0.125))
    }

    private func frame(
        time: Double, pressure: Float, generation: UInt64 = 1, sequence: UInt64? = nil, x: Float = 0
    ) -> PressureInputFrame {
        .init(touches: [.init(id: 1, position: SIMD2(x, 0.2), pressure: pressure, phase: .touching)],
              timestamp: time, contactGenerations: [1: generation], sequence: sequence)
    }
}
