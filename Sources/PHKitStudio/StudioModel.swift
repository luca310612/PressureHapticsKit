import AppKit
import PHKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class StudioModel: ObservableObject {
    struct Point: Identifiable {
        let id: UInt64
        let time: TimeInterval
        let pressure: Double
        let velocity: Double
    }

    struct Pulse: Identifiable {
        let id = UUID()
        var time: Double
        var intensity: Float
        var feedback: HapticFeedback = .generic
        var actuationID: Int32?
    }

    @Published var isListening = false
    @Published var devices: [TrackpadDevice] = []
    @Published var selectedDevice = ""
    @Published var minimumDuration = 0.0
    @Published var points: [Point] = []
    @Published var contacts: [PressureContact] = []
    @Published private(set) var inkStrokes: [[TrackpadInkInput.Point]] = []
    @Published var heat = Array(repeating: UInt16.zero, count: 256)
    @Published var statistics = PressureInputStatistics()
    @Published var errors: [String] = []
    @Published var timing: [Double] = []
    @Published var pulses: [Pulse] = [.init(time: 0, intensity: 0.6), .init(time: 0.12, intensity: 0.85)]
    @Published var intensity: Float = 0.7
    @Published var frequency: Double = 8
    @Published var useOMS = false
    @Published var texture = HapticTextureSettings()
    @Published var textureEnabled = false
    @Published var regionWidth = 0.5
    @Published var controllerEnabled = false
    @Published var regionControl = "Trigger"
    @Published var controllerFeedback = HapticPreset.click
    @Published var controlEvents = ""
    @Published var calibrationStage = "休止圧力と最大圧力を順番に測定します"
    @Published var isRecording = false
    @Published var isReplaying = false
    @Published var recordedCount = 0

    private let listener = TrackpadPressureHaptics(calibration: .init(restingPressure: 100, maximumPressure: 600))
    private let appKitEngine = HapticEngine(output: .appKit())
    private let omsEngine = HapticEngine(output: .openMultitouchSupport())
    private var analysis = try! PressureInputEngine(calibration: .init(restingPressure: 100, maximumPressure: 600),
                                                    filters: [.lowPass(cutoff: 24)])
    private var textureEngine = HapticTextureEngine()
    private var inkInput = TrackpadInkInput()
    private var isDrawingActive = false
    private var controller: VirtualTrackpadController?
    private var recording: [PressureInputFrame] = []
    private var origin: TimeInterval?
    private var sequence: UInt64 = 0
    private var resultTasks: [Task<Void, Never>] = []
    private var replayTask: Task<Void, Never>?
    private var calibrationTask: Task<Void, Never>?
    private var samples: [Float]?
    private var repeatingID: UUID?

    private var engine: HapticEngine { useOMS ? omsEngine : appKitEngine }

    init() {
        listener.isAutomaticHapticsEnabled = false
        listener.onInputFrame = { [weak self] frame in self?.consume(frame) }
        refreshDevices()
        configureController()
        resultTasks = [appKitEngine, omsEngine].map { engine in
            Task { [weak self, results = engine.results] in
                for await result in results { self?.handle(result) }
            }
        }
    }

    deinit {
        for task in resultTasks { task.cancel() }
        replayTask?.cancel()
        calibrationTask?.cancel()
    }

    func refreshDevices() {
        devices = TrackpadDevices.devices()
        selectedDevice = devices.first(where: \.isSelected)?.id ?? ""
    }

    func start() {
        guard !isListening, !isReplaying else { return }
        resetInput()
        if !selectedDevice.isEmpty {
            do { try TrackpadDevices.selectInput(id: selectedDevice) }
            catch { report(error); return }
        }
        isListening = listener.start()
        if let error = listener.lastStartError { report(error) }
    }

    func stop() {
        listener.stop()
        appKitEngine.stop()
        omsEngine.stop()
        replayTask?.cancel()
        calibrationTask?.cancel()
        isListening = false
        isRecording = false
        repeatingID = nil
        contacts = []
        inkInput.reset()
    }

    func emergencyStop() {
        appKitEngine.emergencyStop()
        omsEngine.stop()
        repeatingID = nil
    }

    func resetEmergencyStop() {
        appKitEngine.output.outputGuard.resetEmergencyStop()
    }

    func backendChanged() {
        appKitEngine.stop()
        omsEngine.stop()
        repeatingID = nil
        configureController()
    }

    func playTimeline() {
        do {
            try engine.play(makePattern())
        } catch { report(error) }
    }

    func importPattern() {
        do {
            guard let data = try open(.json) else { return }
            let pattern = try JSONDecoder().decode(HapticPattern.self, from: data)
            pulses = try pattern.events.map {
                guard case let .pulse(intensity, feedback, actuationID) = $0.command else {
                    throw HapticError.unsupportedCommand
                }
                return .init(time: $0.time, intensity: intensity, feedback: feedback, actuationID: actuationID)
            }
            minimumDuration = pattern.duration
        } catch { report(error) }
    }

    func exportPattern() {
        do {
            try save(JSONEncoder().encode(makePattern()), name: "pattern.json", type: .json)
        } catch { report(error) }
    }

    func copySwift() {
        do {
            let pattern = try makePattern()
            let lines = pulses.map { pulse in
                let id = pulse.actuationID.map { ", actuationID: \($0)" } ?? ""
                return "    .pulse(at: \(pulse.time), intensity: \(pulse.intensity), feedback: .\(pulse.feedback.rawValue)\(id))"
            }
            let code = "import PHKit\n\nlet pattern = try HapticPattern([\n" +
                lines.joined(separator: ",\n") + "\n], duration: \(pattern.duration))"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        } catch { report(error) }
    }

    private func makePattern() throws -> HapticPattern {
        guard minimumDuration.isFinite, minimumDuration >= 0 else { throw HapticError.invalidConfiguration }
        return try HapticPattern(
            pulses.map { .pulse(at: $0.time, intensity: $0.intensity, feedback: $0.feedback, actuationID: $0.actuationID) },
            duration: max(minimumDuration, pulses.map(\.time).max() ?? 0)
        )
    }

    func trigger(id: Int32? = nil) {
        do { try engine.play(.pulse(intensity: intensity, actuationID: id)) } catch { report(error) }
    }

    func triggerRaw(id: Int32, first: UInt32, second: Float, third: Float) {
        do {
            try omsEngine.play(.raw(.init(actuationID: id, rawParameter1: first,
                                          rawParameter2: second, rawParameter3: third)))
        } catch { report(error) }
    }

    func startRepeating() {
        stopRepeating()
        do { repeatingID = try engine.startRepeating(.pulse(intensity: 1), frequency: frequency) }
        catch { report(error) }
        adjustOutput()
    }

    func stopRepeating() {
        if let repeatingID { engine.cancel(repeatingID) }
        repeatingID = nil
    }

    func adjustOutput() {
        guard let repeatingID, engine.state(of: repeatingID) == .playing else { return }
        do {
            try engine.setIntensity(intensity, for: repeatingID)
            try engine.setFrequency(frequency, for: repeatingID)
        } catch { report(error) }
    }

    func configureController() {
        let control: VirtualTrackpadController.Control = switch regionControl {
        case "Joystick": .joystick(relative: false)
        case "D-pad": .dPad
        case "Button": .button
        case "Slider": .slider(vertical: false)
        case "Dial": .dial
        case "Scroll": .scrollWheel(vertical: true)
        default: .trigger
        }
        let width = regionWidth
        controller = try? VirtualTrackpadController(regions: [
            .init(id: "left", shape: .rectangle(minimum: .zero, maximum: SIMD2(width, 1)),
                  control: control, haptic: controllerFeedback.pattern, remap: { SIMD2($0.x / width, $0.y) }),
            .init(id: "right", shape: .rectangle(minimum: SIMD2(width, 0), maximum: .init(repeating: 1)),
                  control: .joystick(relative: true), remap: { SIMD2(($0.x - width) / (1 - width), $0.y) })
        ], engine: engine)
    }

    func toggleRecording() {
        if !isRecording {
            if !isListening { start() }
            guard isListening else { return }
            recording.removeAll(keepingCapacity: true)
            recordedCount = 0
        }
        isRecording.toggle()
    }

    func exportRecording(csv: Bool) {
        do {
            let recording = try PressureRecording(frames: recording)
            let data = csv ? Data(recording.csv().utf8) : try JSONEncoder().encode(recording)
            try save(data, name: csv ? "input.csv" : "input.json", type: csv ? .commaSeparatedText : .json)
        } catch { report(error) }
    }

    func loadRecording() {
        do {
            guard let data = try open(.json) else { return }
            recording = try JSONDecoder().decode(PressureRecording.self, from: data).frames
            recordedCount = recording.count
        } catch { report(error) }
    }

    func replay() {
        guard !recording.isEmpty, !isReplaying else { return }
        stop()
        resetInput()
        isReplaying = true
        replayTask = Task { [weak self, recording] in
            do {
                for try await frame in try PressureRecording(frames: recording).replay() {
                    self?.consume(frame, recorded: true)
                }
            } catch is CancellationError {} catch { self?.report(error) }
            self?.isReplaying = false
        }
    }

    func calibrate() {
        guard calibrationTask == nil else { return }
        if !isListening { start() }
        guard isListening else { return }
        calibrationTask = Task { [weak self] in
            self?.samples = []
            self?.calibrationStage = "指を軽く置いてください（3秒）"
            do {
                try await Task.sleep(for: .seconds(3))
                let resting = self?.samples ?? []
                self?.samples = []
                self?.calibrationStage = "普段使う最大の強さで押してください（3秒）"
                try await Task.sleep(for: .seconds(3))
                guard let self else { return }
                let profile = try PressureCalibrationProfile.estimate(deviceID: selectedDevice, userID: NSUserName(),
                                                                       resting: resting, pressed: samples ?? [])
                analysis = try .init(profile: profile, filters: [.lowPass(cutoff: 24)])
                calibrationStage = "校正完了"
                samples = nil
                calibrationTask = nil
                try save(JSONEncoder().encode(profile), name: "calibration.json", type: .json)
            } catch {
                self?.samples = nil
                self?.calibrationTask = nil
                self?.calibrationStage = "校正を終了しました"
                if !(error is CancellationError) { self?.report(error) }
            }
        }
    }

    private func resetInput() {
        analysis.reset()
        textureEngine.reset()
        inkInput.reset()
        _ = controller?.reset()
        statistics = .init()
        points = []
        heat = Array(repeating: 0, count: 256)
        origin = nil
    }

    private func consume(_ frame: PressureInputFrame, recorded: Bool = false) {
        guard let result = analysis.consume(frame) else { return }
        if isDrawingActive, !recorded, let event = inkInput.consume(result) {
            appendInk(event)
        }
        statistics.consume(frame)
        contacts = result.contacts
        let peak = result.contacts.max(by: { $0.normalizedPressure < $1.normalizedPressure })
        if let peak, samples != nil { samples?.append(peak.rawPressure) }
        let start = origin ?? frame.timestamp
        origin = start
        sequence &+= 1
        points.append(.init(id: sequence, time: frame.timestamp - start, pressure: peak?.normalizedPressure ?? 0,
                            velocity: peak?.velocity ?? 0))
        if points.count > 240 { points.removeFirst() }
        for contact in result.contacts {
            let position = contact.sample.position
            let x = Int(min(15, max(0, position.x * 16)))
            let y = Int(min(15, max(0, position.y * 16)))
            let index = y * 16 + x
            if heat[index] < .max { heat[index] += 1 }
        }
        if isRecording {
            recording.append(frame)
            recordedCount = recording.count
            if recording.count >= PressureRecording.maximumFrameCount { isRecording = false }
        }
        if controllerEnabled, !recorded, let controller {
            let events = controller.consume(result)
            controlEvents = events.suffix(3).map { "\($0.regionID) · \($0.contactID) · \($0.value)" }.joined(separator: "\n")
        }
        if textureEnabled, !recorded {
            textureEngine.settings = texture
            for command in textureEngine.consume(result) {
                do { try engine.play(command) } catch { report(error) }
            }
        }
    }

    func setDrawingActive(_ active: Bool) {
        guard active != isDrawingActive else { return }
        isDrawingActive = active
        inkInput.reset(ignoring: contacts)
    }

    func clearInk() {
        inkInput.reset(ignoring: contacts)
        inkStrokes.removeAll()
    }

    private func appendInk(_ event: TrackpadInkInput.Event) {
        switch event {
        case .began(let point):
            inkStrokes.append([point])
        case .moved(let point):
            guard let index = inkStrokes.indices.last, inkStrokes[index].last != point else { return }
            inkStrokes[index].append(point)
        }
    }

    private func handle(_ result: HapticEventResult) {
        timing.append(result.lateness * 1000)
        if timing.count > 120 { timing.removeFirst() }
        if case .failure(let error) = result.outcome { report(error) }
    }

    private func report(_ error: any Error) {
        errors.append(String(describing: error))
        if errors.count > 20 { errors.removeFirst() }
    }

    private func open(_ type: UTType) throws -> Data? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [type]
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return try Data(contentsOf: url)
    }

    private func save(_ data: Data, name: String, type: UTType) throws {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        if panel.runModal() == .OK, let url = panel.url { try data.write(to: url, options: .atomic) }
    }
}
