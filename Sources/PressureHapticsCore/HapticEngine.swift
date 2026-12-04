import Foundation

/// Associates playback with a mixer channel and determines arbitration priority.
public struct HapticChannel: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let ambient = Self(rawValue: "ambient")
    public static let effects = Self(rawValue: "effects")
    public static let interface = Self(rawValue: "interface")
}

/// Output settings applied to upcoming pulses in a channel.
public struct HapticChannelSettings: Sendable {
    public var intensity: Float = 1
    public var isMuted = false
    public var isSolo = false
    public var priority = 0
    /// Gain applied to this channel when another channel has a higher-priority pulse.
    public var ducking: Float = 1
    public init() {}
}

/// Controls playback and admission to the shared actuator queue.
public struct HapticPlaybackOptions: Sendable {
    public enum ConflictPolicy: Sendable { case mix, queue, interruptLowerPriority }
    /// Earliest send time on the engine clock. Nil begins on admission.
    public var startTime: TimeInterval?
    public var speed: Double = 1
    public var intensity: Float = 1
    /// Positive count of passes, or nil to repeat until the session expires.
    public var iterations: Int? = 1
    public var loopGap: TimeInterval = 0
    public var envelope: HapticEnvelope?
    public var channel: HapticChannel = .interface
    public var conflictPolicy: ConflictPolicy = .mix
    public init() {}
}

/// The state of an admitted playback.
public enum HapticPlaybackState: Sendable, Equatable {
    case queued, playing, paused, completed, cancelled, failed(HapticError)
}

/// Timing and acceptance of a scheduled command, measured in uptime seconds.
public struct HapticEventResult: Sendable {
    public enum Disposition: Sendable { case submitted, suppressed, dropped, rejected }

    public let playbackID: UUID
    public let eventIndex: Int
    public let scheduledTime: TimeInterval
    public let submittedTime: TimeInterval
    public let outcome: Result<Void, HapticError>
    public let disposition: Disposition
    /// Time spent in the synchronous output adapter, when a send was attempted.
    public let backendLatency: TimeInterval?
    public var lateness: TimeInterval { submittedTime - scheduledTime }
}

/// Schedules pulse events and arbitrates access to one shared actuator.
@MainActor
public final class HapticEngine {
    private struct Job {
        let id: UUID
        let order: UInt64
        let pattern: HapticPattern
        let options: HapticPlaybackOptions
        let outputGeneration: UInt64
        var origin: TimeInterval
        let requestedStart: TimeInterval
        var expires: TimeInterval
        var event = 0
        var iteration = 0
        var pauseTime: TimeInterval?
        var isQueued: Bool
        var intensity: Float
        var interval: TimeInterval
        var hasDispatched = false
        var completesAt: TimeInterval?
        var cancelledEvents: Set<Int> = []

        var deadline: TimeInterval { completesAt ?? (origin + pattern.events[event].time / options.speed) }
    }

    public let output: HapticOutput
    public let results: AsyncStream<HapticEventResult>
    private let resultContinuation: AsyncStream<HapticEventResult>.Continuation
    private let clock: any HapticClock
    private var jobs: [UUID: Job] = [:]
    private var terminal: [UUID: HapticPlaybackState] = [:]
    private var terminalOrder: [UUID] = []
    private var channels: [HapticChannel: HapticChannelSettings] = [:]
    private var task: Task<Void, Never>?
    private var sequence: UInt64 = 0
    private var nextSlot: TimeInterval = 0
    public private(set) var intensity: Float = 1
    public private(set) var limiter: Float = 1

    public init(output: HapticOutput, clock: (any HapticClock)? = nil) {
        self.output = output
        self.clock = clock ?? output.outputGuard.clock
        (results, resultContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    deinit {
        task?.cancel()
        resultContinuation.finish()
    }

    public var capabilities: HapticCapabilities { output.capabilities }
    public var currentTime: TimeInterval { clock.now }

    public func setIntensity(_ intensity: Float) throws {
        guard (0...1).contains(intensity) else { throw HapticError.invalidConfiguration }
        self.intensity = intensity
    }

    /// Limits portable pulse intensity after applying all gains.
    public func setLimiter(_ limiter: Float) throws {
        guard (0...1).contains(limiter) else { throw HapticError.invalidConfiguration }
        self.limiter = limiter
    }

    public func setChannel(_ channel: HapticChannel, settings: HapticChannelSettings) throws {
        guard (0...1).contains(settings.intensity), (0...1).contains(settings.ducking),
              channels[channel] != nil || channels.count < 64 else { throw HapticError.invalidConfiguration }
        channels[channel] = settings
    }

    public func channelSettings(_ channel: HapticChannel) -> HapticChannelSettings {
        channels[channel] ?? .init()
    }

    /// Admits a pattern. Sessions are limited to 60 active seconds.
    @discardableResult
    public func play(_ pattern: HapticPattern, options: HapticPlaybackOptions = .init()) throws -> UUID {
        cleanInvalidJobs()
        guard !output.outputGuard.isEmergencyStopped else { throw HapticError.emergencyStopped }
        guard (0.1...10).contains(options.speed), (0...1).contains(options.intensity),
              options.iterations.map({ (1...4096).contains($0) }) ?? true,
              (0...60).contains(options.loopGap),
              pattern.duration / options.speed <= 60 else { throw HapticError.invalidConfiguration }
        try options.envelope?.validate(duration: pattern.duration)
        let now = clock.now
        guard now.isFinite, now >= 0,
              options.startTime.map({ (0...(now + 60)).contains($0) && $0 >= now - 0.1 }) ?? true else {
            throw HapticError.invalidTimestamp
        }
        let origin = options.startTime ?? now
        if options.conflictPolicy == .interruptLowerPriority {
            let priority = channelSettings(options.channel).priority
            for job in jobs.values where channelSettings(job.options.channel).priority < priority {
                finish(job.id, .cancelled)
            }
        }
        guard jobs.count < 64 else { throw HapticError.queueFull }
        let id = UUID()
        sequence &+= 1
        jobs[id] = Job(
            id: id, order: sequence, pattern: pattern, options: options,
            outputGeneration: output.outputGuard.stopGeneration, origin: origin,
            requestedStart: origin, expires: origin + 60,
            isQueued: options.conflictPolicy == .queue && !jobs.isEmpty,
            intensity: options.intensity,
            interval: max(output.outputGuard.minimumInterval, pattern.duration / options.speed + options.loopGap)
        )
        reschedule()
        return id
    }

    /// Schedules a single command through the same queue and budget.
    @discardableResult
    public func play(_ command: HapticCommand, options: HapticPlaybackOptions = .init()) throws -> UUID {
        try play(HapticPattern([.init(at: 0, command: command)]), options: options)
    }

    /// Starts timed repetition of a single pulse. Frequency specifies pulse cadence.
    @discardableResult
    public func startRepeating(_ command: HapticCommand, frequency: Double) throws -> UUID {
        let interval = try repeatInterval(frequency)
        var options = HapticPlaybackOptions()
        options.iterations = nil
        options.loopGap = interval
        return try play(command, options: options)
    }

    /// Updates future pulses for a single-pulse repeating playback.
    public func setFrequency(_ frequency: Double, for id: UUID) throws {
        let interval = try repeatInterval(frequency)
        guard var job = jobs[id], job.pattern.duration == 0, job.pattern.events.count == 1, job.options.iterations != 1 else {
            throw HapticError.invalidConfiguration
        }
        if job.iteration > 0 { job.origin += interval - job.interval }
        job.interval = interval
        jobs[id] = job
        reschedule()
    }

    private func repeatInterval(_ frequency: Double) throws -> TimeInterval {
        guard (1.0 / 60...1 / output.outputGuard.minimumInterval).contains(frequency) else {
            throw HapticError.invalidConfiguration
        }
        return 1 / frequency
    }

    public func setIntensity(_ intensity: Float, for id: UUID) throws {
        guard (0...1).contains(intensity), var job = jobs[id] else { throw HapticError.invalidConfiguration }
        job.intensity = intensity
        jobs[id] = job
    }

    public func state(of id: UUID) -> HapticPlaybackState? {
        guard let job = jobs[id] else { return terminal[id] }
        if job.outputGeneration != output.outputGuard.stopGeneration { return .cancelled }
        if job.pauseTime != nil { return .paused }
        return job.isQueued ? .queued : .playing
    }

    public func pause(_ id: UUID) {
        guard var job = jobs[id], job.pauseTime == nil else { return }
        job.pauseTime = clock.now
        jobs[id] = job
        reschedule()
    }

    public func resume(_ id: UUID) {
        guard var job = jobs[id], let pause = job.pauseTime else { return }
        let elapsed = max(0, clock.now - pause)
        job.origin += elapsed
        job.expires += elapsed
        if let completion = job.completesAt { job.completesAt = completion + elapsed }
        job.pauseTime = nil
        jobs[id] = job
        reschedule()
    }

    /// Suppresses one event by sorted timeline index for all remaining passes.
    public func cancelEvent(at index: Int, in id: UUID) {
        guard var job = jobs[id], job.pattern.events.indices.contains(index) else { return }
        job.cancelledEvents.insert(index)
        jobs[id] = job
    }

    public func cancel(_ id: UUID) {
        guard jobs[id] != nil else { return }
        finish(id, .cancelled)
        reschedule()
    }

    public func stop() {
        task?.cancel()
        task = nil
        for id in jobs.keys { finish(id, .cancelled) }
        output.stop()
    }

    public func emergencyStop() {
        output.emergencyStop()
        task?.cancel()
        task = nil
        for id in jobs.keys { finish(id, .cancelled) }
    }

    private func finish(_ id: UUID, _ state: HapticPlaybackState) {
        jobs.removeValue(forKey: id)
        terminal[id] = state
        terminalOrder.append(id)
        if terminalOrder.count > 256 { terminal.removeValue(forKey: terminalOrder.removeFirst()) }
    }

    private func cleanInvalidJobs() {
        let now = clock.now
        for job in jobs.values {
            if job.outputGeneration != output.outputGuard.stopGeneration {
                finish(job.id, .cancelled)
            } else if let completion = job.completesAt, job.pauseTime == nil, now >= completion {
                finish(job.id, .completed)
            } else if job.pauseTime == nil && !job.isQueued && now > job.expires {
                finish(job.id, .failed(.dutyCycleLimited))
            }
        }
    }

    private func reschedule() {
        task?.cancel()
        promoteQueuedJob()
        let clock = self.clock
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let deadline = self?.nextDeadline() else { return }
                do { try await clock.sleep(until: deadline) } catch {
                    if !Task.isCancelled { self?.failActiveJobs() }
                    return
                }
                guard !Task.isCancelled else { return }
                self?.sendNext()
            }
        }
    }

    private func failActiveJobs() {
        for id in jobs.keys { finish(id, .failed(.invalidTimestamp)) }
    }

    private func promoteQueuedJob() {
        guard !jobs.values.contains(where: { !$0.isQueued }),
              var next = jobs.values.filter({ $0.isQueued && $0.pauseTime == nil })
                .min(by: { $0.order < $1.order }) else { return }
        next.origin = max(clock.now, next.requestedStart)
        next.expires = next.origin + 60
        next.isQueued = false
        jobs[next.id] = next
    }

    private func nextDeadline() -> TimeInterval? {
        cleanInvalidJobs()
        promoteQueuedJob()
        return jobs.values.filter { !$0.isQueued && $0.pauseTime == nil }
            .map { job in
                let deadline = job.completesAt ?? max(job.deadline, nextSlot)
                return min(deadline, job.expires + 0.000_001)
            }.min()
    }

    private func sendNext() {
        cleanInvalidJobs()
        let now = clock.now
        let due = jobs.values.filter {
            !$0.isQueued && $0.pauseTime == nil && $0.completesAt == nil && $0.deadline <= now
        }
        guard now >= nextSlot, var job = due.min(by: precedes) else { return }
        let scheduled = job.deadline
        let event = job.pattern.events[job.event]
        let settings = channelSettings(job.options.channel)
        let wasTimeLimited = now - scheduled > 0.1
        let solo = channels.values.contains { $0.isSolo }
        let isAudible = !settings.isMuted && (settings.isSolo || !solo) &&
            !job.cancelledEvents.contains(job.event) && !wasTimeLimited
        var outcome: Result<Void, HapticError> = wasTimeLimited ? .failure(.rateLimited) : .success(())
        var disposition: HapticEventResult.Disposition = wasTimeLimited ? .dropped : .suppressed
        var backendLatency: TimeInterval?
        var submittedAt = now
        if isAudible {
            let otherPriority = jobs.values.contains {
                let other = channelSettings($0.options.channel)
                return $0.id != job.id && !$0.isQueued && $0.pauseTime == nil &&
                    $0.hasDispatched && $0.options.channel != job.options.channel &&
                    other.priority > settings.priority && !other.isMuted && (other.isSolo || !solo)
            }
            let gain = intensity * job.intensity * settings.intensity * (otherPriority ? settings.ducking : 1)
            var command = event.command
            if case let .pulse(level, feedback, id) = command {
                let envelope = job.options.envelope?.gain(at: event.time, duration: job.pattern.duration) ?? 1
                command = .pulse(intensity: min(limiter, level * gain * envelope), feedback: feedback, actuationID: id)
            }
            if case .pulse(0, _, _) = command {
                // A silent event still advances its timeline.
            } else {
                submittedAt = clock.now
                do {
                    try output.play(command)
                    disposition = .submitted
                    nextSlot = max(now + output.outputGuard.minimumInterval, output.outputGuard.nextAttemptTime)
                    job.hasDispatched = true
                } catch {
                    let failure = error as? HapticError ?? .backendRejected
                    outcome = .failure(failure)
                    nextSlot = now + output.outputGuard.minimumInterval
                    if failure == .rateLimited { return }
                    disposition = .rejected
                }
                backendLatency = max(0, clock.now - submittedAt)
            }
        }
        resultContinuation.yield(.init(
            playbackID: job.id, eventIndex: job.event, scheduledTime: scheduled, submittedTime: submittedAt,
            outcome: outcome, disposition: disposition, backendLatency: backendLatency
        ))
        // A custom backend can synchronously cancel or stop during a send.
        guard let current = jobs[job.id], current.origin == job.origin else { return }
        job.pauseTime = current.pauseTime
        job.intensity = current.intensity
        job.interval = current.interval
        job.cancelledEvents = current.cancelledEvents
        if case let .failure(error) = outcome, error != .rateLimited {
            finish(job.id, .failed(error))
        } else {
            advance(job, now: now)
        }
    }

    private func advance(_ previous: Job, now: TimeInterval) {
        var job = previous
        job.event += 1
        if job.event == job.pattern.events.count {
            job.event = 0
            job.iteration += 1
            if job.options.iterations.map({ job.iteration >= $0 }) == true {
                let completion = job.origin + job.pattern.duration / job.options.speed
                if now < completion {
                    job.completesAt = completion
                    jobs[job.id] = job
                } else {
                    finish(job.id, .completed)
                }
                return
            }
            job.origin += job.interval
            if job.origin < now - 0.1 {
                let skipped = Int((now - job.origin) / job.interval)
                job.iteration += skipped
                job.origin += Double(skipped) * job.interval
            }
            if job.options.iterations.map({ job.iteration >= $0 }) == true {
                finish(job.id, .completed)
                return
            }
        }
        jobs[job.id] = job
    }

    private func precedes(_ lhs: Job, _ rhs: Job) -> Bool {
        let left = channelSettings(lhs.options.channel).priority
        let right = channelSettings(rhs.options.channel).priority
        if left != right { return left > right }
        if lhs.deadline != rhs.deadline { return lhs.deadline < rhs.deadline }
        return lhs.order < rhs.order
    }
}

/// Channel-oriented access to the engine's time-division mixer.
@MainActor
public struct HapticMixer {
    public let engine: HapticEngine

    public init(engine: HapticEngine) { self.engine = engine }

    @discardableResult
    public func play(_ preset: HapticPreset, channel: HapticChannel) throws -> UUID {
        try play(preset.pattern, channel: channel)
    }

    @discardableResult
    public func play(_ pattern: HapticPattern, channel: HapticChannel) throws -> UUID {
        var options = HapticPlaybackOptions()
        options.channel = channel
        return try engine.play(pattern, options: options)
    }

    public func setIntensity(_ intensity: Float, channel: HapticChannel) throws {
        var settings = engine.channelSettings(channel)
        settings.intensity = intensity
        try engine.setChannel(channel, settings: settings)
    }

    /// Suppresses one event by sorted timeline index for all remaining passes.
    public func cancelEvent(at index: Int, in id: UUID) {
        engine.cancelEvent(at: index, in: id)
    }

    public func cancel(_ id: UUID) { engine.cancel(id) }
}
