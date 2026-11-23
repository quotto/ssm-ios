# CI/CDパイプライン

## 方針

| 起点 | 実行環境 | 処理 |
| --- | --- | --- |
| `main`向けPull Requestの作成・更新 | Xcode Cloudの`Test` Workflow | iOS SimulatorのBuildアクション前にDebug/staging版をMaestroでE2E検証。失敗はログ上の警告 |
| `main`へのマージ | Xcode Cloudの配信Workflow | `Release`/production構成をArchiveし、TestFlightの内部テスターへ配信 |

GitHub Actionsのワークフローは使用しない。PR向けMaestro E2EはTestFlight配信と独立して実行する。従来の指定どおり、E2E失敗はPR品質ゲートを失敗させない。

## バージョンとビルド番号

- バージョンは`メジャー.マイナー.ビルド番号`とする。メジャー・マイナーは`Config/Version.xcconfig`の`VERSION_MAJOR`・`VERSION_MINOR`を手動で変更する。
- ローカルのビルド番号は`0`、Xcode Cloudでは`CI_BUILD_NUMBER`を使用する。例: Build 21は`1.0.21`。
- Xcode Cloudの`ci_scripts/ci_pre_xcodebuild.sh`が一時チェックアウト内のビルド番号を更新する。`test-without-building`は別ワーカーのテスト成果物を使うため採番処理を行わない。
- アプリの`CFBundleShortVersionString`は`MARKETING_VERSION`、`CFBundleVersion`は`CURRENT_PROJECT_VERSION`を参照する。内蔵`SubscriptionCore.framework`も同じ設定を使用する。

## Xcode CloudのPR向けE2E

既存の`Test` Workflowの開始条件は「Pull Request Changes」で、sourceは任意、destinationは`main`完全一致とする。PR作成と更新の両方で開始し、iOS Simulator向けのBuildと既存のTestアクションを実行する。TestFlight post-actionは付けない。`main`マージ後の`Deploy` Workflowとは別に管理する。

`ci_scripts/ci_pre_xcodebuild.sh`は`CI_START_CONDITION`が`pr_open`または`pr_update`、`CI_PULL_REQUEST_TARGET_BRANCH=main`、`CI_XCODEBUILD_ACTION=build`、platformがiOSのときだけMaestroを起動する。Xcode Cloudの一時ワーカーにあるiOS 18以降のiPhone Simulatorを選び、Debug/stagingのE2Eアプリを標準のSimulator署名でビルドする。共有シナリオ00136にはstaging APIへの接続が必要である。

Maestroが失敗した場合、失敗操作の概要と警告をBuildログへ出す。カスタムスクリプトが作ったJUnit・スクリーンショット・画面階層・MaestroログはXcode Cloudのダウンロード成果物に含まれない。詳細なファイルが必要なら専用Simulatorで`SSM_E2E_SIMULATOR_ID='<UDID>' bash ci_scripts/run_maestro_e2e.sh`をローカル実行する。結果は`DerivedData/ssm-maestro/`に残る。

## Xcode CloudとTestFlight

Xcode CloudのWorkflow定義はApp Store Connect/Xcodeで管理する。リポジトリにはFirebase設定を用意する `ci_scripts/ci_post_clone.sh` と、ビルド番号を反映する `ci_scripts/ci_pre_xcodebuild.sh` を置く。前者は非対話環境でLicenseListのビルドプラグインを実行できるよう、Xcode Cloudワーカーのプラグイン承認確認を省略する。実行するパッケージのリビジョンはコミット済みの`Package.resolved`で固定する。

### 事前設定

1. Apple Developer ProgramのTeam `MM4G8YRVBB`でBundle ID `com.simplesubscriptionmanager`を登録し、App Store Connectに同Bundle IDのアプリレコードを作る。
2. App Store Connectに内部テスターグループを作成する。
3. Xcodeでプロジェクトを開き、Report NavigatorのCloudからこのGitHubリポジトリをXcode Cloudへ接続する。
4. Shared Scheme `SimpleSubscriptionManager`を選択する。
5. Xcode 26.2以降を使い、`main`への変更を開始条件とする配信Workflowを作る。TestはSchemeのDebug構成（staging）、ArchiveはRelease構成（production）を使う。
6. WorkflowのTestFlight post-actionで内部テスターグループを選択し、ビルドを配信する。
7. PR向けWorkflowと配信Workflowの両方のEnvironmentに以下の環境変数を登録する。現行の`ci_post_clone.sh`は両方の値を要求する。Firebaseの`GoogleService-Info.plist`はFirebase SDKの接続設定であり、秘密情報ではないため、`Secret`にはしない。本プロジェクトでは`Secret`を有効にすると保存時に`invalid value`となり、無効にすると同じ値を保存できた。

| 環境変数 | 内容 |
| --- | --- |
| `STAGING_GOOGLE_SERVICE_INFO_PLIST_BASE64` | staging Firebase plistのBase64値。`PROJECT_ID=ssm-stg` |
| `PRODUCTION_GOOGLE_SERVICE_INFO_PLIST_BASE64` | production Firebase plistのBase64値。`PROJECT_ID=ssm-prod-97cb2` |

`ci_post_clone.sh`は両方のplistを生成し、project IDを検証する。値が未設定または別環境のplistならビルドを停止する。Xcode CloudはWorkflowのEnvironment設定とApple側の署名管理を使用する。

## 動作確認と運用

- PR作成・更新後、Xcode Cloudの`Test` WorkflowでBuildが始まり、ログに`Running Maestro E2E`と46フローの結果が出ることを確認する。E2E失敗時もBuildは警告扱いとする。
- `main`へのマージ後、配信Workflowのproduction ArchiveとTestFlightの内部配信を確認する。
- XcodeまたはFirebase SDKを更新したときは、PR向けE2EとTestFlight配信を確認する。
