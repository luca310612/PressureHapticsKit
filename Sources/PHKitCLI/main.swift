import Foundation
import PHKit

@main
@MainActor
struct PHKitCLI {
    private static let stopNotification = Notification.Name("io.pressurehapticskit.cli.stop")

    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("phkit: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run(_ arguments: [String]) async throws {
        switch arguments.first {
        case "devices":
            if arguments == ["devices", "--live"] {
                for device in TrackpadConnectionMonitor().devices() {
                    print("\(device.id)\t\(device.name)\t\(device.transport ?? "unknown")")
                }
                return
            }
            guard arguments.count == 1 else { throw CLIError.usage }
            for device in TrackpadDevices.devices() {
                print([device.id, device.name, device.isBuiltIn ? "built-in" : "external",
                       device.isSelected ? "selected" : "", "Force Touch: \(device.forceTouch.rawValue)"]
                    .filter { !$0.isEmpty }.joined(separator: "\t"))
            }
        case "monitor":
            let seconds = try duration(arguments, default: 10)
            var statistics = PressureInputStatistics()
            try await observe(for: seconds) { frame in
                statistics.consume(frame)
                print("\(frame.timestamp)\tcontacts=\(frame.touches.count)\tmaxRaw=\(frame.touches.map(\.pressure).filter(\.isFinite).max() ?? 0)")
            }
            print("received=\(statistics.received) dropped=\(statistics.dropped) fps=\(statistics.samplesPerSecond ?? 0)")
        case "calibrate":
            let seconds = try duration(arguments, default: 3)
            let device = TrackpadDevices.devices().first(where: \.isSelected)
            var resting: [Float] = []
            var pressed: [Float] = []
            print("Rest a finger lightly on the trackpad.")
            try await observe(for: seconds) { frame in
                if let value = frame.touches.filter({ $0.phase.isTouching && $0.pressure.isFinite }).map(\.pressure).max() {
                    resting.append(value)
                }
            }
            print("Press and hold at your preferred maximum.")
            try await observe(for: seconds) { frame in
                if let value = frame.touches.filter({ $0.phase.isTouching && $0.pressure.isFinite }).map(\.pressure).max() {
                    pressed.append(value)
                }
            }
            let profile = try PressureCalibrationProfile.estimate(
                deviceID: device?.id ?? "", userID: NSUserName(), resting: resting, pressed: pressed
            )
            try printJSON(profile)
        case "play":
            guard (2...3).contains(arguments.count) else { throw CLIError.usage }
            let backend = arguments.count == 3 ? arguments[2] : "--appkit"
            let output: HapticOutput
            switch backend {
            case "--appkit": output = .appKit()
            case "--oms": output = .openMultitouchSupport()
            case "--mock": output = .init(backend: MockHapticBackend())
            default: throw CLIError.usage
            }
            let input = arguments[1]
            let pattern: HapticPattern
            if let preset = HapticPreset(rawValue: input) {
                pattern = preset.pattern
            } else {
                pattern = try JSONDecoder().decode(HapticPattern.self, from: read(input))
            }
            try await play(pattern, output: output)
        case "record":
            guard (2...3).contains(arguments.count) else { throw CLIError.usage }
            let seconds = try duration(Array(arguments.dropFirst()), default: 10)
            var frames: [PressureInputFrame] = []
            try await observe(for: seconds) { frame in
                guard frames.count < PressureRecording.maximumFrameCount,
                      frames.last.map({ $0.timestamp < frame.timestamp }) ?? true else { return }
                frames.append(frame)
            }
            let recording = try PressureRecording(frames: frames)
            try JSONEncoder().encode(recording).write(to: URL(fileURLWithPath: arguments[1]), options: .atomic)
            print("Saved \(frames.count) frames.")
        case "replay":
            guard (2...3).contains(arguments.count) else { throw CLIError.usage }
            let recording = try JSONDecoder().decode(PressureRecording.self, from: read(arguments[1]))
            if arguments.count == 3 {
                guard arguments[2] == "--csv" else { throw CLIError.usage }
                print(recording.csv(), terminator: "")
            } else {
                for try await frame in try recording.replay() { try printJSON(frame) }
            }
        case "benchmark":
            guard arguments.count == 1 else { throw CLIError.usage }
            let events: [HapticPattern.Event] = (0..<20).map { .pulse(at: Double($0) / 20, intensity: 0.5) }
            try await play(HapticPattern(events), output: .init(backend: MockHapticBackend()))
        case "stop":
            guard arguments.count == 1 else { throw CLIError.usage }
            DistributedNotificationCenter.default().postNotificationName(
                stopNotification, object: nil, userInfo: nil, deliverImmediately: true
            )
            print("Sent stop request to running phkit playback sessions.")
        case nil, "help", "--help", "-h":
            print(CLIError.usage)
        default:
            throw CLIError.usage
        }
    }

    private static func observe(
        for seconds: Double, _ receive: @escaping (PressureInputFrame) -> Void
    ) async throws {
        let listener = TrackpadPressureHaptics(calibration: .init(restingPressure: 0, maximumPressure: 1))
        listener.isAutomaticHapticsEnabled = false
        listener.onInputFrame = receive
        guard listener.start() else { throw listener.lastStartError ?? .listenerUnavailable }
        defer { listener.shutdown() }
        try await Task.sleep(for: .seconds(seconds))
    }

    private static func play(_ pattern: HapticPattern, output: HapticOutput) async throws {
        let engine = HapticEngine(output: output)
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: stopNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in engine.emergencyStop() }
        }
        defer {
            center.removeObserver(observer)
            engine.stop()
        }
        let id = try engine.play(pattern)
        var count = 0
        var maximum = 0.0
        var total = 0.0
        var firstError: HapticError?
        let metrics = Task { @MainActor in
            for await result in engine.results {
                count += 1
                maximum = max(maximum, result.lateness)
                total += result.lateness
                if case .failure(let error) = result.outcome { firstError = firstError ?? error }
            }
        }
        defer { metrics.cancel() }
        while engine.state(of: id) == .playing {
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .failed(let error) = engine.state(of: id) { throw error }
        if let firstError { throw firstError }
        let average = count > 0 ? 1000 * total / Double(count) : 0
        print("state=\(String(describing: engine.state(of: id))) events=\(count) meanLateMs=\(average) maxLateMs=\(1000 * maximum)")
    }

    private static func duration(_ arguments: [String], default fallback: Double) throws -> Double {
        guard (1...2).contains(arguments.count) else { throw CLIError.usage }
        if arguments.count == 1 { return fallback }
        guard let seconds = Double(arguments[1]), (0.1...60).contains(seconds) else { throw CLIError.usage }
        return seconds
    }

    private static func read(_ path: String) throws -> Data {
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }
        let limit = 64 * 1024 * 1024
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CLIError.fileTooLarge }
        return data
    }

    private static func printJSON(_ value: some Encodable) throws {
        print(String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }
}

private enum CLIError: Error, CustomStringConvertible {
    case usage, fileTooLarge

    var description: String {
        switch self {
        case .usage: """
            phkit devices [--live]
            phkit monitor [seconds]
            phkit calibrate [seconds-per-stage]
            phkit play <preset|pattern.json> [--appkit|--oms|--mock]
            phkit record <input.json> [seconds]
            phkit replay <input.json> [--csv]
            phkit benchmark
            phkit stop
            """
        case .fileTooLarge: "Input exceeds 64 MiB."
        }
    }
}
