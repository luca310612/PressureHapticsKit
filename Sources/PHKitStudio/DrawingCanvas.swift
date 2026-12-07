import PHKit
import SwiftUI

struct DrawingCanvas: View {
    @ObservedObject var model: StudioModel
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model.isListening ? "トラックパッドに指を置いた位置から描けます。" : "描画するには入力を開始してください。")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("消去", action: model.clearInk)
                    .disabled(model.inkStrokes.isEmpty)
            }
            Canvas { context, size in
                render(model.inkStrokes, into: context, size: size)
            }
            .aspectRatio(1.6, contentMode: .fit)
            .background(.background)
            .clipped()
            .padding(1)
            .background(.quaternary)
            .accessibilityLabel("筆圧描画キャンバス")
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onAppear { model.setDrawingActive(controlActiveState == .key) }
        .onChange(of: controlActiveState) { state in model.setDrawingActive(state == .key) }
        .onDisappear { model.setDrawingActive(false) }
    }

    private func render(_ strokes: [[TrackpadInkInput.Point]], into context: GraphicsContext, size: CGSize) {
        var dots = Path()
        var segments = Array(repeating: Path(), count: 10)
        for stroke in strokes {
            guard let first = stroke.first else { continue }
            let center = canvasPoint(first, in: size)
            let radius = (1 + 9 * first.pressure) / 2
            dots.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                       width: 2 * radius, height: 2 * radius))

            var previous = first
            for point in stroke.dropFirst() {
                let pressure = (previous.pressure + point.pressure) / 2
                let index = Int((9 * pressure).rounded())
                segments[index].move(to: canvasPoint(previous, in: size))
                segments[index].addLine(to: canvasPoint(point, in: size))
                previous = point
            }
        }
        context.fill(dots, with: .foreground)
        for (index, path) in segments.enumerated() where !path.isEmpty {
            context.stroke(path, with: .foreground,
                           style: StrokeStyle(lineWidth: CGFloat(index + 1), lineCap: .round))
        }
    }

    private func canvasPoint(_ point: TrackpadInkInput.Point, in size: CGSize) -> CGPoint {
        CGPoint(x: point.position.x * size.width, y: point.position.y * size.height)
    }
}
