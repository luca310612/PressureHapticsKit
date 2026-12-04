import AppKit
import Foundation
import PHKit
import PHKitTesting

@main
@MainActor
struct PHKitSamples {
    private static let calibration = PressureCalibration(restingPressure: 0, maximumPressure: 10)

    static func main() async throws {
        switch CommandLine.arguments.dropFirst().first {
        case "game": try game()
        case "controller": try controller()
        case "texture": try texture()
        case "music": try await music()
        case "scale": try scale()
        case "draw": try draw()
        default: print("phkit-samples game | controller | texture | music | scale | draw [output.png]")
        }
    }

    private static func game() throws {
        var analyzer = try PressureInputEngine(calibration: calibration)
        var gestures = PressureGestureRecognizer()
        let output = HapticOutput(backend: MockHapticBackend())
        var score = 0
        for (index, pressure) in [1, 3, 6, 9, 1].enumerated() {
            guard let result = analyzer.consume(frame(index, pressure: Float(pressure))) else { continue }
            for gesture in gestures.consume(result) {
                if case .deepPress = gesture {
                    score += 1
                    try output.play(.pulse(intensity: 0.8))
                }
            }
        }
        print("Score: \(score)")
    }

    private static func controller() throws {
        var analyzer = try PressureInputEngine(calibration: calibration)
        let controller = try VirtualTrackpadController(regions: [
            .init(id: "steer", shape: .rectangle(minimum: .zero, maximum: SIMD2(0.5, 1)),
                  control: .joystick(relative: true)),
            .init(id: "throttle", shape: .rectangle(minimum: SIMD2(0.5, 0), maximum: .init(repeating: 1)),
                  control: .trigger)
        ])
        for index in 0..<4 {
            let touch = frame(index, pressure: 3, x: 0.2 + Float(index) * 0.04)
            let simultaneous = PressureInputFrame(
                touches: touch.touches + [.init(id: 2, position: SIMD2(0.8, 0.5),
                                               pressure: Float(index + 1) * 2, phase: .touching)],
                timestamp: touch.timestamp
            )
            if let result = analyzer.consume(simultaneous) {
                for event in controller.consume(result) { print(event.regionID, event.value) }
            }
        }
    }

    private static func texture() throws {
        var analyzer = try PressureInputEngine(calibration: calibration)
        var metal = HapticTextureSettings()
        metal.texture = .metal
        var texture = HapticTextureEngine(map: .init(regions: [
            .init(shape: .rectangle(minimum: SIMD2(0.5, 0), maximum: .init(repeating: 1)), texture: metal)
        ]))
        let clock = ManualHapticClock()
        let backend = MockHapticBackend()
        let output = HapticOutput(backend: backend, outputGuard: .init(clock: clock))
        for index in 0..<10 {
            if let result = analyzer.consume(frame(index, pressure: 7, x: Float(index) / 10)),
               let pulse = texture.consume(result).first {
                try output.play(pulse)
            }
            clock.advance(0.05)
        }
        print("Gravel and metal pulses: \(backend.commands)")
    }

    private static func music() async throws {
        let analyzer = try AudioHaptics(frameCount: 1024)
        let time = UptimeHapticClock().now
        let samplingRate = 16_384.0
        let pcm = (0..<1024).map { Float(0.5 * sin(2 * .pi * 128 * Double($0) / samplingRate)) }
        let analysis = try analyzer.consume(samples: pcm, sampleRate: samplingRate, timestamp: time)
        let backend = MockHapticBackend()
        let engine = HapticEngine(output: .init(backend: backend))
        defer { engine.stop() }
        try engine.play(analysis, presentationTime: time + 0.03)
        var results = engine.results.makeAsyncIterator()
        if let result = await results.next() {
            print("Band strengths: \(analysis.bands) · Beat: \(analysis.isBeat) · \(result.disposition)")
        }
    }

    private static func scale() throws {
        let calibration = try PressureCalibration(validatingRestingPressure: 100, maximumPressure: 600, massPoints: [
            .init(pressure: 100, grams: 0), .init(pressure: 300, grams: 50), .init(pressure: 600, grams: 100)
        ])
        var meter = PressureWeightMeter(calibration: calibration)
        meter.tare(rawPressure: 100)
        if let grams = meter.update(rawPressure: 450) { print("Estimated mass for the sample: \(grams) g") }
    }

    private static func draw() throws {
        var analyzer = try PressureInputEngine(calibration: calibration)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 320, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CocoaError(.fileWriteUnknown) }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 640, height: 320)).fill()
        NSColor.systemBlue.setFill()
        for index in 0..<100 {
            let progress = Double(index) / 100
            let pressure = 5 + 4 * sin(progress * 2 * .pi)
            guard let analysis = analyzer.consume(frame(index, pressure: Float(pressure), x: Float(0.1 + 0.8 * progress))),
                  let contact = analysis.contacts.first else { continue }
            let radius = 2 + contact.normalizedPressure
            let x = Double(contact.sample.position.x) * 640
            let y = 160 + 60 * sin(progress * 2 * .pi)
            NSBezierPath(ovalIn: NSRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)).fill()
        }
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        let destination = CommandLine.arguments.dropFirst(2).first ?? "pressure-stroke.png"
        try data.write(to: URL(fileURLWithPath: destination), options: .atomic)
        print(destination)
    }

    private static func frame(_ index: Int, pressure: Float, x: Float = 0.5) -> PressureInputFrame {
        .init(touches: [.init(id: 1, position: SIMD2(x, 0.5), pressure: pressure, phase: .touching)],
              timestamp: Double(index) * 0.05)
    }
}
