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
- 索引のみのケースには`given`と`steps`を記載する。`given`は開始時の前提、`steps`内の`when`は操作、`then`はその直後に確認する結果とする。複数の操作と確認を順に詳述するケースは、同じIDで`docs/tests/scenarios/<id>.yaml`へ詳細を記載し、索引には`scenarioFile: scenarios/<id>.yaml`を記載する。パスは`docs/tests/`からの相対パスとする。各ケースは索引内の`given`・`steps`か`scenarioFile`のどちらか一方を必ず持つ。詳細ファイルでは実際の操作順と観測できる結果を具体的に記載し、変更・削除時は索引・詳細ファイル・対応するMaestroフローを同時に更新する。
- 各フローは独立してアプリの状態を準備し、前のフローの実行結果に依存しない。`ssm-e2e://scenario/<id>`は`E2E_TESTING`ビルドだけで利用し、試験用の状態を設定する。

索引の記入例（`docs/tests/e2e-specification.yaml`）:

```yaml
- id: "00024"
  case: "カテゴリ候補の読込エラー時、登録画面にエラーと「再試行」が表示される"
  given: ["登録画面のカテゴリ候補の読込が失敗する"]
  steps:
    - when: "登録画面を表示する"
      then: ["カテゴリ読込エラーと「再試行」が表示される"]
  displayFlows: [IOS-03]
- id: "00005"
  case: "登録、検索、削除、集計の確認、換算レート設定を一連の操作で行える"
  scenarioFile: scenarios/00005.yaml
  displayFlows: [IOS-01, IOS-03, IOS-01, IOS-02, IOS-11, IOS-01]
```

詳細ファイルの記入例（`docs/tests/scenarios/00005.yaml`から抜粋）:

```yaml
given:
  - "登録データがなく、換算レートを設定できる"
steps:
  - when: "サービス名「E2Eサービス」・月額1,200円の登録を作成する"
    then:
      - "一覧に「E2Eサービス」が表示される"
```

ローカル実行では、試験専用のiPhone Simulatorを作成してUDIDを確認し、次を実行する。`run_maestro_e2e.sh`は指定したSimulatorにアプリをインストールするため、既存データがある端末では実行しない。

```sh
SSM_E2E_SIMULATOR_ID='<試験専用SimulatorのUDID>' bash ci_scripts/run_maestro_e2e.sh
```

`main`向けPull Requestの作成・更新時に、Xcode Cloudの`Test` WorkflowでiOS SimulatorのBuildアクションを実行する。`ci_scripts/ci_pre_xcodebuild.sh`がこのアクションの前にMaestro E2Eを起動する。失敗はビルドログに警告として記録し、PR品質ゲートにはしない。GitHub ActionsのE2Eワークフローは使用しない。

Xcode Cloudのカスタムスクリプトが作るJUnitレポート、スクリーンショット、画面階層、Maestroログはダウンロード可能な成果物に含まれない。失敗時はBuildログのMaestro出力と失敗操作の概要を確認する。ローカル実行では`DerivedData/ssm-maestro/`にこれらのファイルを残せる。共有シナリオ00136にはstaging APIと`Config/GoogleService-Info-Staging.plist`が必要で、Xcode CloudではWorkflowのFirebase環境変数からplistを復元する。

00136ではFirebase AuthがKeychainを使用する。E2E用Simulatorアプリを`CODE_SIGNING_ALLOWED=YES`でビルドし、Xcode標準の「Sign to Run Locally」で署名すると、専用iOS 26.4 Simulatorで成功した。完全に無署名のビルドではKeychainエラー`-34018`になった。Simulator版の署名にApp Store Connect APIキーは不要。スクリプトは署名を検証し、Maestro実行前にアプリを一度起動する。

XcodeのDebug構成はstaging、Release構成はproductionを使用する。環境ごとのAPI origin、招待URL origin、Firebase project IDは `Config/` のxcconfigで管理し、アプリのBundle IDはXcodeプロジェクトのアプリターゲットに設定する。ローカルビルドではFirebase Consoleから取得した環境別plistを `Config/GoogleService-Info-Staging.plist` と `Config/GoogleService-Info-Production.plist` に配置する。この2ファイルはgitignore対象であり、リポジトリへコミットしない。ビルド時にAPP_ENVに対応するファイルをアプリへ `GoogleService-Info.plist` としてコピーする。

Firebase project IDとBundle IDはplistに記録された値と一致させる。受領したstaging設定は稼働中APIで匿名認証と共有所属照会を確認した。Serverリポジトリの既定値はstaging/productionの両方でplistと異なるため、stagingは稼働設定が受領plistを受け入れることを確認し、productionはリリース前に稼働設定との一致を確認する。

iOS Universal Linksは `Config/Staging.entitlements` と `Config/Production.entitlements` で環境別ドメインに分けている。Bundle IDは `com.simplesubscriptionmanager`、Apple Developer Team IDは `MM4G8YRVBB`。AASAは両ドメインで同じApp IDと `/invite/*` を宣言する。公開前にApp ID prefixと署名profileのAssociated Domains capabilityを確認し、Server側の配信後に実機でリンク起動を検証する。

バージョンは `メジャー.マイナー.ビルド番号` とする。メジャー・マイナーの手動変更は `Config/Version.xcconfig` で行う。ローカルの初期値は `1.0.0`、CIでは各サービスのビルド番号をパッチに使用する。

Xcode CloudのPR向けE2Eとmain向けTestFlightの設定・採番方法は [`docs/ci-cd.md`](docs/ci-cd.md) を参照する。

オープンソースライセンス一覧は、XcodeのSwift Package依存に追加したLicenseListのビルドプラグインがビルド時に依存パッケージのライセンスファイルから生成し、アプリへ組み込む。設定画面からLicenseListのSwiftUI画面へ遷移する。`-clonedSourcePackagesDirPath`で標準外のSourcePackagesディレクトリを使うビルドでは、同じ絶対パスを`PLL_SOURCE_PACKAGES_PATH`にも設定する。
