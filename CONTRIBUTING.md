# 開発への参加

Swift 6 と macOS 13 以降を最低条件とし、Swift Package の依存関係を追加する場合は用途を明記してください。圧力値の単位や Private API の動作範囲は、機種・OS・検証方法と一緒に記録してください。

```sh
swift build
swift test
swift run pressure-haptics-core-tests
swift run pressure-haptics-trackpad-tests
swift build -c release
```

新しい出力経路は `HapticOutput` へ接続し、テストには `PHKitTesting` のモック入力、クロック、出力記録を使用してください。実機の確認項目と再現手順は [ハードウェアガイド](docs/hardware.md) にあります。
