import PressureHapticsTrackpad
import Testing

struct TrackpadInkInputTests {
    @Test(arguments: [
        SIMD2<Float>(0, 0), SIMD2<Float>(0, 1),
        SIMD2<Float>(1, 0), SIMD2<Float>(1, 1),
        SIMD2<Float>(0.25, 0.75)
    ])
    func startsAtTheAbsoluteContactPosition(_ position: SIMD2<Float>) throws {
        var input = try makeAnalyzer()
        var ink = TrackpadInkInput()
        let analysis = input.consume(frame(0, contacts: [touch(at: position, phase: .making)]))
        guard case let .began(point) = ink.consume(try #require(analysis)) else {
            Issue.record("The first contact should begin a stroke.")
            return
        }
        #expect(point.position == SIMD2(Double(position.x), 1 - Double(position.y)))
        #expect(point.pressure == 0.2)
    }

    @Test
    func followsOneFingerAndRestartsAtTheNewContact() throws {
        var input = try makeAnalyzer()
        var ink = TrackpadInkInput()
        let left = touch(at: SIMD2(0.125, 0.25))
        let right = touch(2, at: SIMD2(0.875, 0.75))
        let first = input.consume(frame(0, contacts: [left]))
        _ = ink.consume(try #require(first))

        let next = input.consume(frame(0.01, contacts: [
            right, touch(at: SIMD2(0.25, 0.25), pressure: 8)
        ]))
        guard case let .moved(point) = ink.consume(try #require(next)) else {
            Issue.record("The original finger should remain in control.")
            return
        }
        #expect(point.position == SIMD2(0.25, 0.75))
        #expect(point.pressure == 0.8)

        let released = input.consume(frame(0.02, contacts: [right]))
        #expect(ink.consume(try #require(released)) == nil)
        let retouched = input.consume(frame(0.03, contacts: [right, touch(at: SIMD2(0.75, 0.5))]))
        guard case let .began(restart) = ink.consume(try #require(retouched)) else {
            Issue.record("A fresh contact should begin a separate stroke.")
            return
        }
        #expect(restart.position == SIMD2(0.75, 0.5))
    }

    @Test
    func skipsHoverAndSplitsTheStrokeWhenAContactIDIsReused() throws {
        var input = try makeAnalyzer()
        var ink = TrackpadInkInput()
        let hover = input.consume(frame(0, contacts: [touch(at: .zero, phase: .hovering)]))
        #expect(ink.consume(try #require(hover)) == nil)

        let down = input.consume(frame(0.01, contacts: [touch(at: .zero)]))
        guard case .began = ink.consume(try #require(down)) else {
            Issue.record("Entering physical contact should begin the stroke.")
            return
        }
        let reuse = input.consume(frame(0.02, contacts: [touch(at: SIMD2(repeating: 1))], generation: 2))
        guard case let .began(restart) = ink.consume(try #require(reuse)) else {
            Issue.record("A reused input ID should begin a separate stroke.")
            return
        }
        #expect(restart.position == SIMD2(1, 0))
    }

    private func makeAnalyzer() throws -> PressureInputEngine {
        try .init(calibration: .init(restingPressure: 0, maximumPressure: 10))
    }

    private func touch(
        _ id: Int32 = 1, at point: SIMD2<Float>, pressure: Float = 2, phase: TrackpadTouchPhase = .touching
    ) -> TrackpadTouchSample {
        .init(id: id, position: point, pressure: pressure, phase: phase)
    }

    private func frame(
        _ time: Double, contacts: [TrackpadTouchSample], generation: UInt64 = 1
    ) -> PressureInputFrame {
        .init(touches: contacts, timestamp: time,
              contactGenerations: Dictionary(uniqueKeysWithValues: contacts.map { ($0.id, generation) }))
    }
}
