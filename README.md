# PressureHapticsKit

macOSのトラックパッド圧力入力とハプティック出力を扱うSwift Packageです。統合製品 `PHKit` はパターン再生、接触解析、仮想コントロール、テクスチャとオーディオ解析を提供します。従来の `PressureHapticsCore` と `PressureHapticsTrackpad` も利用できます。

## PHKit を使う

`Package.swift` の対象ターゲットに `.product(name: "PHKit", package: "PressureHapticsKit")` を追加します。次のコードは MainActor 上から呼び、作成したエンジンをアプリの状態に保持します。

```swift
import PHKit

let engine = HapticEngine(output: .appKit())
try engine.play(HapticPreset.doubleClick.pattern)
```

```sh
swift run phkit devices
swift run phkit play doubleClick --mock
swift run phkit benchmark
swift run phkit-studio
```

- [SDK ガイドとサンプル](docs/sdk-guide.md)
- [機器の互換性と実機確認手順](docs/hardware.md)
- [現行分析と実装ロードマップ](docs/superpowers/plans/2026-12-04-phkit-sdk.md)
- [変更履歴](CHANGELOG.md) · [開発への参加](CONTRIBUTING.md) · [第三者ライセンス](THIRD_PARTY_NOTICES.md)

## 動作条件

- macOS 13以上
- Xcode 16以上
- `OpenMultitouchSupport` 経由の入力と内蔵出力には、Private Framework と App Sandbox の無効化が必要
- AppKit バックエンドは公開 API を使用
- アプリ内で`TrackpadPressureHaptics`を同時に開始するインスタンスは1つだけにする

## 内部構造

サンプル化した接触データは、Trackpad層の選択処理からCore層の判定を経て、Trackpad層の出力処理へ進みます。

1. `PressureFrameProcessor`が有効な接触点を取り出し、選択方針に従って最大・平均・指定点・最初の接触点のいずれかの生圧力を選びます。
2. `PressureHapticController`が校正値で圧力を正規化し、プロファイルとヒステリシス、出力間隔からハプティックレベルを決めます。
3. `TrackpadPressureHaptics`が選ばれたレベルのnative commandをOMS（OpenMultitouchSupport）へ送り、結果をcallbackで通知します。

`PressureWeightMeter`はこの自動出力経路とは独立しており、アプリが圧力callbackの値を渡して使います。

## 基本利用

```swift
import PressureHapticsCore
import PressureHapticsTrackpad

let calibration = PressureCalibration(
    restingPressure: 100,
    maximumPressure: 600
)

let haptics = TrackpadPressureHaptics(calibration: calibration)

haptics.onSelectedPressureSample = { pressure, touchCount in
    print(pressure as Any, touchCount)
}

haptics.onHapticTrigger = { result in
    // The default profile reports an integer level from 1 through 7.
    // The level count is freely configurable (see below).
    print(result.level, result.succeeded)
}

guard haptics.start() else {
    print(haptics.lastStartError as Any)
    return
}
```

正規化圧力は 0〜10 のスケールです。`PressureCalibration.normalize(_:)` もプロファイル閾値・ヒステリシスも同じスケールを共有します。上限値 10 のヒステリシスは全スケールを帯域に含めるため、`rate > 0` では最初の閾値未満の接触中でも再出力が許可され得ます。

既定の `rate = 0` で自動出力に失敗した場合は、次の新鮮な入力フレームで同じレベルを再試行できます。`rate > 0` では、同じレベルの再試行にも設定した出力間隔が適用されます。

終了時は`stop()`を呼びます。callbackが`haptics`自身を強く参照する場合は、weak captureを使うか、`shutdown()`を呼んでcallbackを解放してください。

```swift
haptics.stop()
// callbackも不要になった場合
haptics.shutdown()
```

## 段階数の設定

既定の `.sevenStage`（7段階）のほか、レベル数を指定した等間隔プロファイルや、閾値と強さを個別指定したプロファイルを `TrackpadPressureHaptics` の `profile` プロパティに割り当てます。`linear(levelCount:)` の指定範囲は1〜65,536段階です。監視中でもプロファイルを差し替えられます。

```swift
// レベル数だけ指定（閾値・強さは等間隔で自動生成）
haptics.profile = try PressureHapticProfile.linear(levelCount: 5)

// 閾値と強さを個別指定（正規化圧力 0〜10 のスケール）
haptics.profile = try PressureHapticProfile.custom(
    thresholds: [2, 5, 8],
    intensities: [0.75, 1.25, 2.0],
    actuationIDs: [3, 4, 6]
)

// コマンド全体を制御する場合（rawParameter1 / rawParameter3 も指定）
haptics.profile = try PressureHapticProfile(levels: [
    .init(lowerBound: 2.5, command: .init(
        actuationID: 3, rawParameter1: 0,
        rawParameter2: 0.7, rawParameter3: 2
    )),
])
```

## 圧力差と重量

`PressureWeightMeter` は、有効な校正点が2件以上あれば重量を返し、指定した校正点が不足しているか無効な場合は `nil` を返します。校正点が0件の場合は、互換動作としてタレとの差分を返します。圧力差を明示的に取得するには `pressureDelta(for:)` を使用してください。

## 同梱ライブラリと検証

このパッケージは上流の `OpenMultitouchSupport` 1.0.12に依存します。同期入力購読と起動失敗処理を修正した [同梱ラッパー](Vendor/OpenMultitouchSupport/README.md) は `PressureHapticsMultitouch` としてビルドし、上流パッケージが配布 URL とチェックサムを指定する XCFramework を共有します。

入力は最新1フレームに集約し、接触順・接触寿命を保持します。通知済みの接触の後に接触数が `0` になった場合は、集約をまたいでも再接触より先に接触数 `0` を通知します。取得後100msを超えたフレームは入力通知だけを行います。

```sh
swift test
swift run pressure-haptics-core-tests
swift run pressure-haptics-trackpad-tests
swift build -c release
```
