# PHKit

macOSでトラックパッド入力と触覚フィードバックを組み合わせます。

## 概要

スケジューラーとデバイス出力は MainActor 上で操作します。パターン、入力フレーム、解析結果は値型です。入力解析はアプリの actor や task で実行できます。

```swift
import PHKit

@MainActor
func playConfirmation() throws -> HapticEngine {
    let engine = HapticEngine(output: .appKit())
    try engine.play(HapticPreset.success.pattern)
    return engine
}
```

アプリがエンジンを保持し、終了時に `stop()` を呼びます。AppKit はシステムの強度でフィードバックを求めます。実行条件は接触、設定、対応機器に依存します。

## ガイド

- [入力・パターン・校正の使い方](SDKGuide)
