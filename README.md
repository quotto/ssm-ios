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

## Maestro E2Eテスト

画面・UIテストの一覧は[テスト仕様書](docs/tests/e2e-specification.yaml)で管理する。対象はAndroid側の画面・UIテスト49件からVoiceOver関連の4件（00040、00051、00124、00133）を除いた45件に対応するiOSのMaestroフローで、`data/`・`network/`・`sync/`の統合テストは含めない。[検証状況と既知の未達項目](docs/tests/e2e-status.md)も参照する。

- 新しい対象テストを追加するときは、仕様書のルート配列に未使用の5桁`id`、日本語の`case`、実際に遷移する順のiOS画面IDを記した`displayFlows`を追加し、対応する`.maestro/<id>.yaml`の先頭に同じIDを`# テスト仕様ID: 00138`のように記載する。画面IDは[画面定義書](docs/page-specification.md)を参照し、画面遷移がないテストは`displayFlows: []`とする。
- 既存テストの操作・期待結果・画面遷移を変えたときは、対応する`case`・`displayFlows`も同じ変更で更新する。テストを削除するときは対応する仕様も削除し、他のIDは振り直さない。
- 各フローは独立してアプリの状態を準備し、前のフローの実行結果に依存しない。`ssm-e2e://scenario/<id>`は`E2E_TESTING`ビルドだけで利用し、試験用の状態を設定する。

ローカル実行では、試験専用のiPhone Simulatorを作成してUDIDを確認し、次を実行する。`run_maestro_e2e.sh`は指定したSimulatorにアプリをインストールするため、既存データがある端末では実行しない。

```sh
SSM_E2E_SIMULATOR_ID='<試験専用SimulatorのUDID>' bash ci_scripts/run_maestro_e2e.sh
```

`main`向けPull Requestの作成・更新時にGitHub Actionsの`Maestro E2E`ワークフローが45仕様と追加の共有メンバー操作1件を実行する。失敗は警告扱いでPRの品質ゲートを失敗させない。Xcode Cloudのカスタムスクリプトは任意の試験成果物を保存できないため、E2EはGitHub Actionsで実施する。

ワークフローの`maestro-e2e-<実行番号>`成果物からJUnitレポート、失敗時のスクリーンショット、画面階層、コマンド履歴、Maestroログをダウンロードできる。Maestro失敗時はActionsログにも失敗した操作と直前4操作の種類・固定セレクタを出力する。成果物の保持期間は14日。

共有の実環境シナリオを実行する場合は、GitHub Actionsのシークレット`FIREBASE_STAGING_PLIST_BASE64`にstaging Firebase plistのBase64値を登録する。スクリプトはこれをバージョン管理対象外の`Config/GoogleService-Info-Staging.plist`へ復元する。staging APIの利用可否と試験データの後片付けも運用条件とする。
E2E用Simulatorアプリは無署名でビルドし、開発用署名が用意されている場合だけE2E専用entitlementsを付けて署名する。共有の実環境シナリオ00136ではFirebase AuthがKeychainを使用するため、GitHub ActionsのシークレットにApple Development証明書の`.p12`をBase64化した`E2E_CERTIFICATE_BASE64`、そのパスワード`E2E_CERTIFICATE_PASSWORD`、Team ID `MM4G8YRVBB`とBundle ID `com.simplesubscriptionmanager`に一致するiOS Development provisioning profileをBase64化した`E2E_PROVISION_PROFILE_BASE64`を登録する。証明書とprofileの実データはリポジトリへ追加しない。これらが未設定の場合は無署名で実行し、00136はKeychainエラーで失敗する見込み。アドホック署名ではiOS 26.4 Simulatorが起動を拒否したため、有効な開発用署名での起動と00136の成功は未確認。スクリプトはMaestro実行前にアプリの起動を確認する。

XcodeのDebug構成はstaging、Release構成はproductionを使用する。環境ごとのAPI origin、招待URL origin、Firebase project IDは `Config/` のxcconfigで管理し、アプリのBundle IDはXcodeプロジェクトのアプリターゲットに設定する。ローカルビルドではFirebase Consoleから取得した環境別plistを `Config/GoogleService-Info-Staging.plist` と `Config/GoogleService-Info-Production.plist` に配置する。この2ファイルはgitignore対象であり、リポジトリへコミットしない。ビルド時にAPP_ENVに対応するファイルをアプリへ `GoogleService-Info.plist` としてコピーする。

Firebase project IDとBundle IDはplistに記録された値と一致させる。受領したstaging設定は稼働中APIで匿名認証と共有所属照会を確認した。Serverリポジトリの既定値はstaging/productionの両方でplistと異なるため、stagingは稼働設定が受領plistを受け入れることを確認し、productionはリリース前に稼働設定との一致を確認する。

iOS Universal Linksは `Config/Staging.entitlements` と `Config/Production.entitlements` で環境別ドメインに分けている。Bundle IDは `com.simplesubscriptionmanager`、Apple Developer Team IDは `MM4G8YRVBB`。AASAは両ドメインで同じApp IDと `/invite/*` を宣言する。公開前にApp ID prefixと署名profileのAssociated Domains capabilityを確認し、Server側の配信後に実機でリンク起動を検証する。

バージョンは `メジャー.マイナー.ビルド番号` とする。メジャー・マイナーの手動変更は `Config/Version.xcconfig` で行う。ローカルの初期値は `1.0.0`、CIでは各サービスのビルド番号をパッチに使用する。

PR時のGitHub Actionsとmainマージ後のXcode Cloud/TestFlight設定・採番方法は [`docs/ci-cd.md`](docs/ci-cd.md) を参照する。

オープンソースライセンス一覧は、XcodeのSwift Package依存に追加したLicenseListのビルドプラグインがビルド時に依存パッケージのライセンスファイルから生成し、アプリへ組み込む。設定画面からLicenseListのSwiftUI画面へ遷移する。`-clonedSourcePackagesDirPath`で標準外のSourcePackagesディレクトリを使うビルドでは、同じ絶対パスを`PLL_SOURCE_PACKAGES_PATH`にも設定する。
