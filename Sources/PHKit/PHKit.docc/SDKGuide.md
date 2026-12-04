# 入力・パターン・校正の使い方

`TrackpadPressureHaptics.inputFrames()` は単調時刻付きの newest-only ストリームです。接触点の世代とシーケンスを維持し、停止時にストリームが終了します。`PressureInputEngine` は各接触の正規化圧力、時間微分、移動量を計算します。

```swift
let calibration = PressureCalibration(restingPressure: 100, maximumPressure: 600)
let input = TrackpadPressureHaptics(calibration: calibration)
input.isAutomaticHapticsEnabled = false
let frames = input.inputFrames()
var analyzer = try PressureInputEngine(calibration: calibration, filters: [.lowPass(cutoff: 20)])
if input.start() {
    for await frame in frames {
        if let result = analyzer.consume(frame) {
            print(result.contacts.map(\.velocity))
        }
    }
}
```

`HapticPattern` はタイムラインと持続時間を保持し、`JSONEncoder` と `JSONDecoder` で読み書きできます。`HapticPlaybackOptions` で速度、反復、ゲイン、ADSR、チャンネル、開始時刻を指定できます。`HapticEngine.results` で送信時刻と受付結果が得られます。

`PressureCalibrationProfile` にデバイスとユーザーの識別子、応答曲線と基準差を保存します。二点以上の昇順の質量校正点を使うと `grams(for:)` が補間値を返します。
