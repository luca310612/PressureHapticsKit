# 参照実装とハードウェア制約

2026-12-04 に公開ソースの HEAD とライセンスを調査した。対応条件は各プロジェクトの記載に基づく。

| プロジェクト | 確認したソース | 対応条件と比較 |
| --- | --- | --- |
| Subsurface | [58631a9 · Apache-2.0](https://github.com/mrkai77/Subsurface/tree/58631a9fb7a56979c4ceb6001154b6f84b1aec58) | macOS 13+。内蔵トラックパッドと Magic Trackpad を想定。IOKit によるデバイス監視、デバイス別の接触・ジェスチャー、Private API で Force Touch アクチュエータを扱う。デバイス別の所有権設計の参考になる |
| Mac Trackpad Wizard | [d015f1c · MPL-2.0](https://github.com/jasonhejiahuan/Mac-Trackpad-Wizard/tree/d015f1c04ebfff6b9a973d35082936d0d8c517f1) | macOS 26+。内蔵・外付けを対象とし、公開 AppKit を既定とする。拡張モード、パターン JSON、振動タイムライン、診断 UI の設計を比較した |
| OpenMultitouchSupport | [fec869d · MIT](https://github.com/KrishKrosh/OpenMultitouchSupport/tree/fec869d8f349d0f8f0baa2d1f6c7dcbe6abc5d7d) | macOS 13+。Private MultitouchSupport の接触取得、デバイス列挙・選択を提供。PHKit の固定版 v1.0.12 と同梱ラッパーを再利用する |
| mactic | [f92e96b · README に Public domain と記載](https://github.com/MatMercer/mactic/tree/f92e96b6af8817cec7ebb927504d50ebb39bd657) | Force Touch 内蔵 MacBook（2015年以降と記載）。Private API 経由でプリセット ID を送信し、連鎖・反復・ASCII 入力モニターを提供。ID と ABI の機種・OS 依存を明記している |
| Topti | [b5abebc · README でライセンス未決定](https://github.com/Yukaii/topti/tree/b5abebc8270645d35de8204c9a3c5f7d4da84161) | macOS 15+、Apple Silicon、内蔵 Force Touch または Magic Trackpad 2+。圧力をタブレットイベントへ変換する。描画用途と入力リマッピングの比較対象 |
| Apple Core Haptics | [CHHapticEngine](https://developer.apple.com/documentation/corehaptics/chhapticengine) | Apple のシステムフレームワーク。イベント、タイムライン、動的パラメータ、再生状態の設計を参照。出力能力は実行時に問い合わせる設計で、macOS トラックパッドへの任意波形出力は資料で確認できなかった |
| Apple AppKit | [NSHapticFeedbackPerformer](https://developer.apple.com/documentation/appkit/nshapticfeedbackperformer) | Force Touch で generic、alignment、levelChange を提供。実行可否は現在の入力機器・設定・接触に依存する。個別アクチュエータ選択、強度、停止、物理出力確認は公開インターフェースに見当たらない |

調査先からのコード追加はなし。Subsurface の採用には二重リスナー、デバイス選択の所有権、Private API の OS 回帰を検証する必要がある。mactic の ID 送信や連続発火で作る触感から任意波形制御の可否は判断できない。OMS が返す成功値はコマンドの受付結果として扱う。生圧力・接触楕円・静電容量はデバイス単位。重量の単位には既知の質量で得た校正点を使う。
