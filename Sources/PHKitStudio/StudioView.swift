import Charts
import PHKit
import SwiftUI

struct StudioView: View {
    @StateObject private var model = StudioModel()
    @State private var selection: Page = .input
    @State private var rawID: Int32 = 3
    @State private var rawFirst: UInt32 = 0
    @State private var rawSecond: Float = 0.7
    @State private var rawThird: Float = 2

    private enum Page: String, CaseIterable, Identifiable {
        case input = "入力", drawing = "描画", timeline = "タイムライン", texture = "テクスチャ"
        case controller = "コントローラー", calibration = "校正", recording = "記録・再生", diagnostics = "診断"
        var id: Self { self }
    }

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: $selection) { page in Text(page.rawValue).tag(page) }
                .navigationSplitViewColumnWidth(min: 150, ideal: 180)
        } detail: {
            if selection == .drawing {
                detail
            } else {
                ScrollView { detail }
            }
        }
        .frame(minWidth: 770, minHeight: 530)
        .toolbar {
            Button(model.isListening ? "入力停止" : "入力開始") {
                if model.isListening { model.stop() } else { model.start() }
            }
            Button("緊急停止", role: .destructive, action: model.emergencyStop)
            Button("停止解除", action: model.resetEmergencyStop)
        }
        .onDisappear { model.stop() }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text(selection.rawValue).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: 850, alignment: .leading)
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var content: some View {
        switch selection {
        case .input:
            Picker("入力機器", selection: $model.selectedDevice) {
                Text("既定").tag("")
                ForEach(model.devices) { device in Text(device.name + " · " + device.id).tag(device.id) }
            }.disabled(model.isListening)
            GroupBox("正規化圧力（0〜10）") {
                Chart(model.points) { LineMark(x: .value("秒", $0.time), y: .value("圧力", $0.pressure)) }
                    .chartYScale(domain: 0...10).frame(height: 125)
            }
            GroupBox("圧力変化速度（正規化単位/秒）") {
                Chart(model.points) {
                    LineMark(x: .value("秒", $0.time), y: .value("変化速度", $0.velocity)).foregroundStyle(.orange)
                }.frame(height: 125)
            }
            touchMap
        case .drawing:
            DrawingCanvas(model: model)
        case .timeline:
            Toggle("OMS内蔵アクチュエータを使用", isOn: $model.useOMS).onChange(of: model.useOMS) { _ in model.backendChanged() }
            HStack {
                Button("再生", action: model.playTimeline)
                Button("パルス追加") { model.pulses.append(.init(time: (model.pulses.last?.time ?? 0) + 0.1, intensity: 0.5)) }
                    .disabled(model.pulses.count >= 4096)
                Button("JSONを開く", action: model.importPattern)
                Button("JSON保存", action: model.exportPattern)
                Button("Swiftコードをコピー", action: model.copySwift)
            }
            TextField("最小再生時間（秒）", value: $model.minimumDuration, format: .number)
            GroupBox("パルス") {
                ForEach($model.pulses) { $pulse in
                    HStack {
                        TextField("時刻（秒）", value: $pulse.time, format: .number).frame(width: 135)
                        Slider(value: $pulse.intensity, in: 0...1) { Text("強度") }
                        Text(pulse.intensity.formatted(.number.precision(.fractionLength(2)))).monospacedDigit()
                        Picker("種類", selection: $pulse.feedback) {
                            Text("Generic").tag(HapticFeedback.generic)
                            Text("Alignment").tag(HapticFeedback.alignment)
                            Text("Level Change").tag(HapticFeedback.levelChange)
                        }
                        if let id = pulse.actuationID { Text("ID \(id)").monospacedDigit() }
                        Button("削除") { model.pulses.removeAll { $0.id == pulse.id } }
                    }
                }
            }
            GroupBox("テスト出力") {
                Slider(value: $model.intensity, in: 0...1) { Text("強度") }.onChange(of: model.intensity) { _ in model.adjustOutput() }
                Slider(value: $model.frequency, in: 1...30) { Text("パルス頻度（Hz）") }.onChange(of: model.frequency) { _ in model.adjustOutput() }
                HStack {
                    Button("単発") { model.trigger() }
                    Button("反復", action: model.startRepeating)
                    Button("反復停止", action: model.stopRepeating)
                }
            }
            GroupBox("OMS Rawコマンド") {
                HStack {
                    TextField("Actuation ID", value: $rawID, format: .number)
                    TextField("Parameter 1", value: $rawFirst, format: .number)
                    TextField("Parameter 2", value: $rawSecond, format: .number)
                    TextField("Parameter 3", value: $rawThird, format: .number)
                    Button("IDテスト") { model.trigger(id: rawID) }.disabled(!model.useOMS)
                    Button("Raw送信") { model.triggerRaw(id: rawID, first: rawFirst, second: rawSecond, third: rawThird) }
                        .disabled(!model.useOMS)
                }
            }
        case .texture:
            Toggle("入力にテクスチャを適用", isOn: $model.textureEnabled)
            Picker("材質", selection: $model.texture.texture) {
                ForEach(HapticTexture.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }
            Picker("発火基準", selection: $model.texture.cadence) {
                Text("距離").tag(HapticTextureSettings.Cadence.distance)
                Text("時間").tag(HapticTextureSettings.Cadence.time)
            }
            Slider(value: $model.texture.intensity, in: 0...1) { Text("強度") }
            Slider(value: $model.texture.scale, in: 0.25...4) { Text("スケール") }
            Slider(value: $model.texture.density, in: 0.25...4) { Text("密度") }
            Slider(value: $model.texture.roughness, in: 0...1) { Text("粗さ") }
            Slider(value: $model.texture.spacing, in: 0.25...4) { Text("間隔") }
            Slider(value: $model.texture.randomness, in: 0...1) { Text("ランダム性") }
            Slider(value: $model.texture.pressureSensitivity, in: 0...1) { Text("圧力感度") }
            Slider(value: $model.texture.velocitySensitivity, in: 0...1) { Text("速度感度") }
            TextField("乱数シード", value: $model.texture.randomSeed, format: .number)
        case .controller:
            Toggle("領域を有効化", isOn: $model.controllerEnabled)
            Slider(value: $model.regionWidth, in: 0.15...0.85) { Text("左領域の幅") }
                .onChange(of: model.regionWidth) { _ in model.configureController() }
            Picker("左領域の操作", selection: $model.regionControl) {
                ForEach(["Joystick", "D-pad", "Button", "Trigger", "Slider", "Dial", "Scroll"], id: \.self) { Text($0) }
            }.onChange(of: model.regionControl) { _ in model.configureController() }
            Picker("左領域の振動", selection: $model.controllerFeedback) {
                ForEach(HapticPreset.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.onChange(of: model.controllerFeedback) { _ in model.configureController() }
            touchMap
            Text(model.controlEvents).monospaced()
        case .calibration:
            Text(model.calibrationStage)
            Button("校正を開始", action: model.calibrate)
        case .recording:
            Text("\(model.recordedCount) フレーム")
            HStack {
                Button(model.isRecording ? "記録停止" : "記録開始", action: model.toggleRecording)
                    .disabled(model.isReplaying)
                Button("JSONを開く", action: model.loadRecording).disabled(model.isRecording || model.isReplaying)
                Button("入力を再生", action: model.replay).disabled(model.isRecording || model.isReplaying || model.recordedCount == 0)
                Button("JSON保存") { model.exportRecording(csv: false) }
                Button("CSV保存") { model.exportRecording(csv: true) }
            }
            touchMap
        case .diagnostics:
            Button("デバイス情報を表示", action: model.refreshDevices)
            ForEach(model.devices) { device in
                Text("\(device.name) · \(device.id) · \(device.isBuiltIn ? "内蔵" : "外付け") · Force Touch \(device.forceTouch.rawValue)")
            }
            Text("受信 \(model.statistics.received)   欠落 \(model.statistics.dropped)   \(model.statistics.samplesPerSecond ?? 0, specifier: "%.1f") fps").monospacedDigit()
            Text("コマンド送信遅延の最大値 \(model.timing.max() ?? 0, specifier: "%.2f") ms").monospacedDigit()
            ForEach(Array(model.errors.enumerated()), id: \.offset) { _, error in Text(error).monospaced() }
        }
    }

    private var touchMap: some View {
        GroupBox("トラックパッド") {
            Canvas { context, size in
                let width = size.width / 16
                let height = size.height / 16
                for (index, count) in model.heat.enumerated() where count > 0 {
                    let rect = CGRect(x: CGFloat(index % 16) * width, y: CGFloat(15 - index / 16) * height,
                                      width: width, height: height)
                    context.fill(Path(rect), with: .color(.teal.opacity(min(0.55, Double(count) / 64))))
                }
                for contact in model.contacts {
                    let position = contact.sample.position
                    let diameter = 8 + contact.normalizedPressure * 2.5
                    let x = min(1, max(0, CGFloat(position.x))) * size.width
                    let y = (1 - min(1, max(0, CGFloat(position.y)))) * size.height
                    let rect = CGRect(x: x - diameter / 2, y: y - diameter / 2, width: diameter, height: diameter)
                    context.fill(Path(ellipseIn: rect), with: .color(.accentColor))
                }
                if selection == .controller {
                    let x = size.width * model.regionWidth
                    var border = Path()
                    border.move(to: CGPoint(x: x, y: 0))
                    border.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(border, with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }
            }
            .frame(height: 145)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel("タッチヒートマップ、接触点 \(model.contacts.count)")
        }
    }
}
