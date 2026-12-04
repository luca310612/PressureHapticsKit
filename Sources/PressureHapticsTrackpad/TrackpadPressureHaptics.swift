import Combine
import Foundation
import PressureHapticsCore
import PressureHapticsMultitouch

public struct HapticTriggerResult: Sendable {
    public let level: Int
    public let succeeded: Bool
    public let error: HapticError?

    public init(level: Int, succeeded: Bool) {
        self.init(level: level, succeeded: succeeded, error: nil)
    }

    public init(level: Int, succeeded: Bool, error: HapticError?) {
        self.level = level
        self.succeeded = succeeded
        self.error = error
    }
}

public enum TrackpadPressureHapticsStartError: Error, Sendable, Equatable {
    case alreadyListening
    case listenerUnavailable
}

@MainActor
public final class TrackpadPressureHaptics {
    private let inputSource: any TrackpadInputSource
    private let hapticTrigger: (RawHapticCommand) throws -> Void
    private let output: HapticOutput?
    private let uptime: @Sendable () -> TimeInterval
    private var frameProcessor: PressureFrameProcessor
    private var listeningTask: Task<Void, Never>?
    private var inputObservation: AnyCancellable?
    private var frameBuffer: TrackpadFrameBuffer?
    private var listeningGeneration: UInt64 = 0
    private var profileGeneration: UInt64 = 0
    private var lastContactTokens: [Int32: UInt64] = [:]
    private var lastReleaseToken: UInt64?
    private var repeatingHapticTask: Task<Void, Never>?
    private var repeatingHapticLevel: Int?
    private var repeatingHapticGeneration: UInt64 = 0
    private var ownsListening = false
    private var minimumOutputFrameTime: TimeInterval = 0
    private var frameContinuation: AsyncStream<PressureInputFrame>.Continuation?
    package static weak var activeInstance: TrackpadPressureHaptics?
    /// Old pressure must never be replayed as current tactile feedback.
    static let maximumFrameAge: TimeInterval = 0.1

    /// Receives the maximum pressure among active contacts.
    public var onPressureSample: ((Float, Int) -> Void)?
    /// Receives the pressure selected by `selectionStrategy`.
    public var onSelectedPressureSample: ((Float?, Int) -> Void)?
    /// Delivers the timestamp and producer-side contact generations.
    public var onInputFrame: ((PressureInputFrame) -> Void)?
    public var onTouchFrame: (([TrackpadTouchSample]) -> Void)?
    public var onHapticTrigger: ((HapticTriggerResult) -> Void)?
    public private(set) var lastStartError: TrackpadPressureHapticsStartError?
    public var selectionStrategy: PressureSelectionStrategy = .maximum
    /// Pressure margin on either side of a level boundary, on the 0–10
    /// normalized scale.
    public var levelHysteresis: Float = 0.2 {
        didSet {
            guard levelHysteresis.isFinite,
                  PressureNormalization.range.contains(levelHysteresis) else {
                levelHysteresis = oldValue
                return
            }
            frameProcessor.levelHysteresis = levelHysteresis
        }
    }
    /// Disables only automatic pressure-to-haptic emissions. Touch frames and
    /// explicit `triggerHaptic(level:)` calls remain available to game code.
    public var isAutomaticHapticsEnabled = true {
        didSet {
            guard oldValue != isAutomaticHapticsEnabled else { return }
            frameProcessor.resetHaptics()
        }
    }
    /// Replacing the profile clears level selection state. If an input callback
    /// replaces it, automatic emission for that frame is skipped and the next
    /// frame uses the new thresholds. Repeating haptics stop when their level
    /// no longer exists.
    public var profile: PressureHapticProfile {
        didSet {
            guard oldValue != profile else { return }
            profileGeneration &+= 1
            frameProcessor.profile = profile
            if let level = repeatingHapticLevel,
               !profile.levels.indices.contains(level - 1) {
                stopHaptic()
            }
        }
    }
    public var rate: Double = 0 {
        didSet {
            if rate < 0 || !rate.isFinite {
                rate = oldValue
                return
            }

            guard oldValue != rate,
                  let level = repeatingHapticLevel else {
                return
            }

            stopHaptic()

            guard rate > 0 else { return }
            scheduleRepeatingHaptic(
                level: level,
                generation: repeatingHapticGeneration
            )
        }
    }

    public var isListening: Bool {
        ownsListening && inputSource.isListening && listeningTask != nil
    }

    private func scheduleRepeatingHaptic(
        level: Int,
        generation: UInt64
    ) {
        let repeatDelayNanoseconds = Self.repeatDelayNanoseconds(
            for: output.map { min(rate, 1 / $0.outputGuard.minimumInterval) } ?? rate
        )
        let stopGeneration = output?.outputGuard.stopGeneration
        repeatingHapticLevel = level
        let task = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(
                        nanoseconds: repeatDelayNanoseconds
                    )
                } catch {
                    return
                }

                guard !Task.isCancelled else {
                    return
                }
                guard let self,
                      self.repeatingHapticGeneration == generation else {
                    return
                }
                guard self.output?.outputGuard.stopGeneration == stopGeneration else {
                    self.stopHaptic()
                    return
                }
                self.performHapticTrigger(level: level)
            }
        }
        replaceRepeatingHapticTask(with: task)
    }

    public convenience init(
        calibration: PressureCalibration,
        profile: PressureHapticProfile = .sevenStage
    ) {
        self.init(calibration: calibration, profile: profile, output: .openMultitouchSupport())
    }

    /// Connects the legacy pressure profile to an injectable command output.
    public convenience init(
        calibration: PressureCalibration,
        profile: PressureHapticProfile = .sevenStage,
        output: HapticOutput
    ) {
        self.init(calibration: calibration, profile: profile, output: output,
                  inputSource: OMSTrackpadInputSource(manager: .shared))
    }

    /// Uses the same frame lifecycle as native input with a custom input source.
    public convenience init(
        calibration: PressureCalibration,
        profile: PressureHapticProfile = .sevenStage,
        output: HapticOutput,
        inputSource: any TrackpadInputSource,
        clock: any HapticClock = UptimeHapticClock()
    ) {
        self.init(calibration: calibration, profile: profile,
                  inputSource: inputSource, uptime: { clock.now }, output: output) {
            try output.play(.raw($0))
        }
    }

    convenience init(
        calibration: PressureCalibration,
        profile: PressureHapticProfile = .sevenStage,
        inputSource: any TrackpadInputSource = OMSTrackpadInputSource(manager: .shared),
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        hapticTrigger: @escaping (RawHapticCommand) -> Bool
    ) {
        self.init(calibration: calibration, profile: profile, inputSource: inputSource, uptime: uptime, output: nil) {
            guard hapticTrigger($0) else { throw HapticError.backendRejected }
        }
    }

    private init(
        calibration: PressureCalibration,
        profile: PressureHapticProfile,
        inputSource: any TrackpadInputSource,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        output: HapticOutput?,
        hapticTrigger: @escaping (RawHapticCommand) throws -> Void
    ) {
        self.inputSource = inputSource
        self.profile = profile
        self.uptime = uptime
        self.output = output
        self.hapticTrigger = hapticTrigger
        frameProcessor = PressureFrameProcessor(calibration: calibration, profile: profile)
    }

    deinit {
        listeningTask?.cancel()
        inputObservation?.cancel()
        frameBuffer?.finish()
        repeatingHapticTask?.cancel()
        frameContinuation?.finish()
        if ownsListening {
            inputSource.stopListening()
        }
    }

    @discardableResult
    public func start() -> Bool {
        if listeningTask != nil {
            guard ownsListening && inputSource.isListening else {
                stop()
                lastStartError = .listenerUnavailable
                return false
            }
            return true
        }

        guard Self.activeInstance == nil || Self.activeInstance === self else {
            lastStartError = .alreadyListening
            return false
        }

        guard !inputSource.isListening else {
            lastStartError = .alreadyListening
            return false
        }

        // Subscribe before opening the device so its first frame cannot be lost.
        let buffer = TrackpadFrameBuffer()
        let observation = inputSource.observe { touches, timestamp in
            buffer.receive(touches, timestamp: timestamp)
        }
        let started = inputSource.startListening()
        guard started && inputSource.isListening else {
            observation.cancel()
            buffer.finish()
            if started { inputSource.stopListening() }
            lastStartError = .listenerUnavailable
            return false
        }
        listeningGeneration &+= 1
        let generation = listeningGeneration
        inputObservation = observation
        frameBuffer = buffer
        lastContactTokens = [:]
        lastReleaseToken = nil
        ownsListening = true
        Self.activeInstance = self
        lastStartError = nil
        frameProcessor.reset()
        listeningTask = Task { [weak self] in
            for await frame in buffer.stream {
                guard !Task.isCancelled,
                      let self,
                      self.listeningGeneration == generation else {
                    return
                }

                self.consume(frame)
            }
        }
        return true
    }

    public func stop() {
        listeningGeneration &+= 1
        listeningTask?.cancel()
        listeningTask = nil
        inputObservation?.cancel()
        inputObservation = nil
        frameBuffer?.finish()
        frameBuffer = nil
        frameContinuation?.finish()
        frameContinuation = nil
        lastContactTokens = [:]
        lastReleaseToken = nil
        stopHaptic()
        frameProcessor.reset()
        if ownsListening {
            inputSource.stopListening()
            ownsListening = false
        }
        if Self.activeInstance === self {
            Self.activeInstance = nil
        }
    }

    /// Stops all activity and releases callbacks so captured objects can be
    /// deallocated even if a callback captured this instance strongly.
    public func shutdown() {
        stop()
        onPressureSample = nil
        onSelectedPressureSample = nil
        onTouchFrame = nil
        onInputFrame = nil
        onHapticTrigger = nil
    }

    /// Begins a newest-only stream of timestamped contacts from this listener.
    /// Opening another stream replaces the previous stream. A stop ends it.
    public func inputFrames() -> AsyncStream<PressureInputFrame> {
        frameContinuation?.finish()
        let (stream, continuation) = AsyncStream<PressureInputFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        frameContinuation = continuation
        return stream
    }

    public func triggerHaptic(level: Int) {
        performHapticTrigger(level: level)
    }

    public func startHaptic(level: Int) {
        stopHaptic()
        let generation = repeatingHapticGeneration
        performHapticTrigger(level: level)

        guard repeatingHapticGeneration == generation,
              rate > 0,
              (1...profile.levels.count).contains(level) else {
            return
        }

        scheduleRepeatingHaptic(level: level, generation: generation)
    }

    static func repeatDelayNanoseconds(for rate: Double) -> UInt64 {
        guard rate.isFinite, rate > 0 else {
            return .max
        }

        let nanoseconds = 1_000_000_000 / rate
        guard nanoseconds.isFinite,
              nanoseconds < Double(UInt64.max) else {
            return .max
        }

        return max(UInt64(nanoseconds), 1)
    }

    /// Stops local repeats and latches the budget shared by hardware outputs.
    public func emergencyStop() {
        stopHaptic()
        output?.emergencyStop()
    }

    /// Clears a previous emergency stop before issuing new commands.
    public func resetEmergencyStop() { output?.outputGuard.resetEmergencyStop() }

    public func stopHaptic() {
        repeatingHapticGeneration &+= 1
        repeatingHapticLevel = nil
        replaceRepeatingHapticTask(with: nil)
    }

    package func resetForHardwareTransition() {
        minimumOutputFrameTime = uptime()
        stopHaptic()
        frameBuffer?.resetContacts()
        lastContactTokens.removeAll(keepingCapacity: true)
        lastReleaseToken = nil
        frameProcessor.reset()
    }

    private func consume(_ frame: TrackpadInputFrame) {
        if let release = frame.latestRelease, release.token != lastReleaseToken {
            lastReleaseToken = release.token
            if !lastContactTokens.isEmpty && !frame.contactTokens.isEmpty {
                // The release was coalesced after a contact we already delivered.
                let generation = listeningGeneration
                lastContactTokens.removeAll(keepingCapacity: true)
                publish(.init(touches: release.touches, timestamp: release.timestamp, sequence: release.sequence))
                guard listeningGeneration == generation else { return }
                consume(release.touches, timestamp: release.timestamp)
                guard listeningGeneration == generation else { return }
            }
        }

        let continuingContacts = frame.contactTokens.filter {
            lastContactTokens[$0.key] == $0.value
        }
        let selectedContactEnded: Bool
        if case let .touch(id) = selectionStrategy {
            selectedContactEnded = lastContactTokens[id] != nil
                && lastContactTokens[id] != frame.contactTokens[id]
        } else {
            selectedContactEnded = !lastContactTokens.isEmpty && continuingContacts.isEmpty
        }
        if selectedContactEnded { frameProcessor.resetHaptics() }
        lastContactTokens = frame.contactTokens
        frameProcessor.restoreTouchOrder(frame.touchOrder)

        let generation = listeningGeneration
        publish(.init(touches: frame.touches, timestamp: frame.timestamp,
                      contactGenerations: frame.contactTokens, sequence: frame.sequence))
        guard listeningGeneration == generation else { return }
        let uptime = self.uptime
        let minimumOutputFrameTime = self.minimumOutputFrameTime
        consume(
            frame.touches,
            timestamp: frame.timestamp,
            isFresh: {
                let age = uptime() - frame.timestamp
                return frame.timestamp >= minimumOutputFrameTime &&
                    age.isFinite && age >= 0 && age <= Self.maximumFrameAge
            }
        )
    }

    private func publish(_ frame: PressureInputFrame) {
        frameContinuation?.yield(frame)
        onInputFrame?(frame)
    }

    func consume(
        _ touches: [TrackpadTouchSample],
        timestamp: TimeInterval,
        isFresh: () -> Bool = { true }
    ) {
        let generation = listeningGeneration
        let sampledProfileGeneration = profileGeneration
        let callbackTouches = touches.filter {
            !$0.phase.isTouching || $0.pressure.isFinite
        }
        onTouchFrame?(callbackTouches)
        guard listeningGeneration == generation else { return }

        let sample = frameProcessor.sample(
            touches,
            selectionStrategy: selectionStrategy
        )
        onPressureSample?(sample.maximumPressure, sample.activeTouchCount)
        guard listeningGeneration == generation else { return }
        onSelectedPressureSample?(
            sample.selectedPressure,
            sample.activeTouchCount
        )

        guard listeningGeneration == generation,
              profileGeneration == sampledProfileGeneration else {
            return
        }
        guard let pressure = sample.selectedPressure else {
            frameProcessor.resetHaptics()
            return
        }

        // Callbacks can delay the frame. Only a fresh sample can advance the
        // emission state of a continuing contact.
        guard isFresh(), isAutomaticHapticsEnabled else { return }

        // At rate zero, only a successful command should suppress the next
        // attempt at the same level. Positive rates still pace failed attempts.
        let retryState = rate == 0 ? frameProcessor : nil
        guard let emission = frameProcessor.hapticEmission(
            for: pressure,
            timestamp: timestamp,
            rate: rate
        ) else {
            return
        }

        performHapticTrigger(level: emission.levelIndex + 1, command: emission.command) {
            if let retryState { frameProcessor = retryState }
        }
    }

    private func performHapticTrigger(level: Int) {
        guard (1...profile.levels.count).contains(level) else {
            onHapticTrigger?(.init(level: level, succeeded: false, error: .invalidCommand))
            return
        }

        performHapticTrigger(level: level, command: profile.levels[level - 1].command)
    }

    private func performHapticTrigger(
        level: Int,
        command: RawHapticCommand,
        onFailure: () -> Void = {}
    ) {
        do {
            try hapticTrigger(command)
            onHapticTrigger?(.init(level: level, succeeded: true))
        } catch {
            onFailure()
            let failure = error as? HapticError ?? .backendRejected
            if failure == .deviceUnavailable || failure == .emergencyStopped || failure == .dutyCycleLimited {
                stopHaptic()
            }
            onHapticTrigger?(.init(level: level, succeeded: false, error: failure))
        }
    }

    private func replaceRepeatingHapticTask(
        with task: Task<Void, Never>?
    ) {
        repeatingHapticTask?.cancel()
        repeatingHapticTask = task
    }
}

@available(*, deprecated, renamed: "TrackpadPressureHaptics")
public typealias TrackWeightPressureHaptics = TrackpadPressureHaptics
