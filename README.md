# シンプルサブスク管理 iOS版

## 開発環境

- Xcode 26.2以降（開発・ビルド環境。Firebase SDK 13系とLicenseListの要件）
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

XcodeのDebug構成はstaging、Release構成はproductionを使用する。環境ごとのAPI origin、招待URL origin、Firebase project IDは `Config/` のxcconfigで管理し、アプリのBundle IDはXcodeプロジェクトのアプリターゲットに設定する。ローカルビルドではFirebase Consoleから取得した環境別plistを `Config/GoogleService-Info-Staging.plist` と `Config/GoogleService-Info-Production.plist` に配置する。この2ファイルはgitignore対象であり、リポジトリへコミットしない。ビルド時にAPP_ENVに対応するファイルをアプリへ `GoogleService-Info.plist` としてコピーする。

Firebase project IDとBundle IDはplistに記録された値と一致させる。受領したstaging設定は稼働中APIで匿名認証と共有所属照会を確認した。Serverリポジトリの既定値はstaging/productionの両方でplistと異なるため、stagingは稼働設定が受領plistを受け入れることを確認し、productionはリリース前に稼働設定との一致を確認する。

iOS Universal Linksは `Config/Staging.entitlements` と `Config/Production.entitlements` で環境別ドメインに分けている。Bundle IDは `com.simplesubscriptionmanager`、Apple Developer Team IDは `MM4G8YRVBB`。AASAは両ドメインで同じApp IDと `/invite/*` を宣言する。公開前にApp ID prefixと署名profileのAssociated Domains capabilityを確認し、Server側の配信後に実機でリンク起動を検証する。

バージョンは `メジャー.マイナー.ビルド番号` とする。メジャー・マイナーの手動変更は `Config/Version.xcconfig` で行う。ローカルの初期値は `1.0.0`、CIでは各サービスのビルド番号をパッチに使用する。

PR時のGitHub Actionsとmainマージ後のXcode Cloud/TestFlight設定・採番方法は [`docs/ci-cd.md`](docs/ci-cd.md) を参照する。

オープンソースライセンス一覧は、XcodeのSwift Package依存に追加したLicenseListのビルドプラグインがビルド時に依存パッケージのライセンスファイルから生成し、アプリへ組み込む。設定画面からLicenseListのSwiftUI画面へ遷移する。`-clonedSourcePackagesDirPath`で標準外のSourcePackagesディレクトリを使うビルドでは、同じ絶対パスを`PLL_SOURCE_PACKAGES_PATH`にも設定する。
