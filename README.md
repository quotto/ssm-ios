# シンプルサブスク管理 iOS版

## 開発環境

- Xcode 16以降
- iOS 18以降のiPhone Simulator
- iPadではiPhoneアプリ互換として起動

## ビルドとテスト

```sh
xcodebuild build \
  -project SimpleSubscriptionManager.xcodeproj \
  -scheme SimpleSubscriptionManager \
  -destination 'platform=iOS Simulator,name=iPhone 16'

xcodebuild test \
  -project SimpleSubscriptionManager.xcodeproj \
  -scheme SimpleSubscriptionManager \
  -destination 'platform=iOS Simulator,name=iPhone 16'
```

ドメイン処理は `Sources/SubscriptionCore/`、SwiftUI画面は `Sources/App/`、テストは `Tests/SubscriptionCoreTests/` に置く。

XcodeのDebug構成はstaging、Release構成はproductionを使用する。環境ごとのAPI origin、招待URL origin、Firebase project ID、Bundle IDは `Config/` のxcconfigで分離する。Firebaseのクライアント設定ファイルはまだ登録していない。
