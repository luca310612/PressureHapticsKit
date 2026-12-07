# SDK ガイド

## パターンとミキサー

```swift
import PHKit

@MainActor
func makeEngine() throws -> HapticEngine {
    let engine = HapticEngine(output: .appKit())
    let pattern = try HapticPattern([
        .pulse(at: 0, intensity: 0.3),
        .pulse(at: 0.05, intensity: 1),
        .pulse(at: 0.15, intensity: 0.6),
        .pulse(at: 0.30, intensity: 0.2)
    ], duration: 0.45)
    var options = HapticPlaybackOptions()
    options.envelope = HapticEnvelope(attack: 0.02, decay: 0.04, sustain: 0.7, release: 0.08)
    options.channel = .effects
    try engine.play(pattern, options: options)
    return engine
}
```

`HapticEngine.play` は ID を返し、ID 単位に状態取得、停止、一時停止、再開、反復周波数・強度の変更ができる。エンジンを保持し、終了時に `stop()` を呼ぶ。パターンを `JSONEncoder` で保存し、`JSONDecoder` で検証付きの読み込みができる。反復間隔はパルス列の頻度。ADSR は各パルス時点に適用し、AppKit の正の強度はデバイス側の固定強度となる。

ミキサーの既定モードは時間分割。期限の来た候補のうち、チャンネル優先度、予定時刻、受付順で一つを選ぶ。100 msを超えたイベントは破棄する。キュー方式は先行するジョブの終了を待ち、割り込み方式は低優先度のジョブをキャンセルする。ミュート・ソロではイベントの時刻だけ進める。ダッキングは高優先度のチャンネルが発火済みで再生中のときに適用する。Raw コマンドにはミュートと送信上限を適用し、強度の倍率やエンベロープはパルスに適用する。個別再生の稼働上限は60秒。物理バックエンドは送信間隔1/30秒と密な送信が約5秒継続した場合の1秒の休止を共有する。

`HapticEngine.results` は最新256件のストリーム。予定時刻・提出時刻・同期アダプター内の処理時間および送信、抑制、破棄、拒否の区別を記録する。アクチュエータの実際の動きは振動計測器で測定する。

## 入力と校正

`TrackpadPressureHaptics.onInputFrame` または `inputFrames()` のフレームを `PressureInputEngine.consume` に渡す。生圧力を `PressureCalibration` で0〜10へ写像し、設定した順序でフィルターを適用する。微分は実測間隔、二階微分は隣接区間の平均間隔、平均は台形積分を接触時間で割って求める。間隔が100 µs未満のフレームは無視し、既定で100 msを超えるギャップは接触寿命を区切る。接触面積は楕円軸を幅として計算したデバイス単位の指標。

`phkit calibrate` または Studio は安静時の中央値と最大押下サンプルの90パーセンタイルで両端を推定する。プロファイルには手動の両端、質量の複数点、レスポンス曲線、ベースライン補正を設定できる。計量時は既知の質量と同じ条件で複数の校正点を取り、`PressureCalibrationProfile.grams(for:)` または校正済みの `PressureWeightMeter` を使う。基準圧を別途採取できるアプリは `PressureBaselineTracker` で緩やかなドリフトを追跡できる。

互換APIの `PressureWeightMeter.grams(for:)` は校正点が0件の場合にタレ差分を返す。新規コードで生圧力差を使う場合は `pressureDelta(for:)` で明示し、`isMassCalibrated` で単位を確認する。従来の Core・Trackpad 製品をそのまま使用できる。従来のカスタム Raw コマンドのうちハードウェアゲートの許容範囲外のものは、`onHapticTrigger` で `unsupportedCommand` を返す。

## アプリへの組み込み

| 用途 | 入口とサンプル |
| --- | --- |
| 圧力ゲーム | `PressureGestureRecognizer` の hardPress／pressureSwipe を入力アクションに変換し、`HapticMixer` の effects チャンネルへ送る。SpriteKit の `SKScene.update` または SceneKit／Metal のフレーム境界で最新の値型の解析結果を消費する |
| 仮想ゲームコントローラー | Studio のコントローラーで座標リマップ、領域入力、ボタンやトリガーを試せる。アプリ内のゲーム入力に `VirtualTrackpadController.Event` を接続し、物理 GameController の入力と同じゲーム内アクションへ写像する |
| 触覚テクスチャ | Studio のテクスチャで距離／時間と材質の組み合わせを試せる。`HapticMap` を設定し、`consume` の結果を `HapticEngine.play` へつなぐ |
| ハプティックミュージック | AVFoundation の PCM を専用シリアル処理で解析し、バンド結果を受け取る。音声の提示時刻をエンジンの uptime に換算して `engine.play(frame, presentationTime:)` に渡す。音声スレッド内ではデバイスに直接送信しない |
| 重量測定 | `swift run pressure-haptics-demo` のタレ機能を使用する。デモの表示値は生圧力差。質量を扱うときは校正プロファイルに既知の質量点を入れる |
| 描画 | `PressureAnalysis.contacts` の座標をキャンバス座標に変換し、`normalizedPressure / 10` をブラシの太さや不透明度へ割り当てる。接触の終了時にストロークを閉じ、空間的な触覚はテクスチャ用のパルスで表現する |

Studio の「描画」で「入力開始」を押すと、トラックパッド全面がキャンバスに対応します。端や中央に指を置くと、マウスポインターの位置に関係なく対応する場所から描けます。筆圧で線の太さが変わり、指を離して置き直すと新しい線になります。描画を受け付けるのは、Studio が前面にあり「描画」を開いている間です。

SwiftUI の接続は Studio を参照。AppKit は `HapticOutput.appKit()` を提供。SpriteKit、SceneKit、Metal、GameController の表は統合点の例。OSに認識される仮想デバイス登録や外部ゲームエンジンのバインディングは将来の拡張。

## 性能

ネイティブコールバックは最新1フレームと接触寿命の情報を保持する。UI描画や重い処理は入力ごとに生成せず、UIの更新頻度で最新値を描画できる。テストでは `ManualHapticClock` と `MockPressureInputSource` を使い、`phkit benchmark` では模擬出力に対する実行環境のタイミングを測る。macOS上のタイミングはソフトリアルタイム。接触ジェスチャーの判定結果は校正とサンプリングに依存する。

詳しくは [ハードウェアとトラブルシューティング](hardware.md)、[参照実装](research.md)、[設計・ロードマップ](superpowers/plans/2026-12-04-phkit-sdk.md)。

## 実行できるサンプル

以下はローカルの合成データと模擬出力で動作します。

```sh
swift run phkit-samples game
swift run phkit-samples controller
swift run phkit-samples texture
swift run phkit-samples music
swift run phkit-samples scale
swift run phkit-samples draw /tmp/pressure-stroke.png
```

[サンプルコード](../Sources/PHKitSamples/PHKitSamples.swift) は、確定押下のスコア加算、同時トリガー入力、2種類の材質を置いたマップ、PCM提示時刻への同期、秤のタレ、筆圧付きPNG生成を順に示します。
