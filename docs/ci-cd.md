# CI/CDパイプライン

## 方針

| 起点 | 実行環境 | 処理 |
| --- | --- | --- |
| `main`へのマージ | Xcode Cloud | `Release`/production構成をArchiveし、TestFlightの内部テスターへ配信 |
| TestFlight配信後 | 開発用Macの試験専用iPhone Simulator | 配信ビルドと同じコミットの`Debug`/staging構成をMaestroでE2E検証し、成果物をローカルに保存 |

GitHub Actionsのワークフローは使用しない。MaestroはTestFlightのIPAを直接実行できず、iOS Simulator用の`.app`を検証する。配信ビルドとE2Eビルドは同じソースコミットを使うが、構成とFirebase環境が異なるため、E2E成功をTestFlightバイナリ自体の動作保証とは扱わない。PR品質ゲートは設けない。

## バージョンとビルド番号

- バージョンは`メジャー.マイナー.ビルド番号`とする。メジャー・マイナーは`Config/Version.xcconfig`の`VERSION_MAJOR`・`VERSION_MINOR`を手動で変更する。
- ローカルのビルド番号は`0`、Xcode Cloudでは`CI_BUILD_NUMBER`を使用する。例: Build 21は`1.0.21`。
- Xcode Cloudの`ci_scripts/ci_pre_xcodebuild.sh`が一時チェックアウト内のビルド番号を更新する。`test-without-building`は別ワーカーのテスト成果物を使うため採番処理を行わない。
- アプリの`CFBundleShortVersionString`は`MARKETING_VERSION`、`CFBundleVersion`は`CURRENT_PROJECT_VERSION`を参照する。内蔵`SubscriptionCore.framework`も同じ設定を使用する。

## Xcode CloudとTestFlight

Xcode CloudのWorkflow定義はApp Store Connect/Xcodeで管理する。リポジトリにはFirebase設定を用意する `ci_scripts/ci_post_clone.sh` と、ビルド番号を反映する `ci_scripts/ci_pre_xcodebuild.sh` を置く。前者は非対話環境でLicenseListのビルドプラグインを実行できるよう、Xcode Cloudワーカーのプラグイン承認確認を省略する。実行するパッケージのリビジョンはコミット済みの`Package.resolved`で固定する。

### 事前設定

1. Apple Developer ProgramのTeam `MM4G8YRVBB`でBundle ID `com.simplesubscriptionmanager`を登録し、App Store Connectに同Bundle IDのアプリレコードを作る。
2. App Store Connectに内部テスターグループを作成する。
3. Xcodeでプロジェクトを開き、Report NavigatorのCloudからこのGitHubリポジトリをXcode Cloudへ接続する。
4. Shared Scheme `SimpleSubscriptionManager`を選択する。
5. Xcode 26.2以降を使い、`main`への変更を開始条件とするWorkflowを作る。TestはSchemeのDebug構成（staging）、ArchiveはRelease構成（production）を使う。
6. WorkflowのTestFlight post-actionで内部テスターグループを選択し、ビルドを配信する。
7. Workflow Environmentに以下の環境変数を登録する。Firebaseの`GoogleService-Info.plist`はFirebase SDKの接続設定であり、秘密情報ではないため、`Secret`にはしない。本プロジェクトでは`Secret`を有効にすると保存時に`invalid value`となり、無効にすると同じ値を保存できた。

| 環境変数 | 内容 |
| --- | --- |
| `STAGING_GOOGLE_SERVICE_INFO_PLIST_BASE64` | staging Firebase plistのBase64値。`PROJECT_ID=ssm-stg` |
| `PRODUCTION_GOOGLE_SERVICE_INFO_PLIST_BASE64` | production Firebase plistのBase64値。`PROJECT_ID=ssm-prod-97cb2` |

`ci_post_clone.sh`は両方のplistを生成し、project IDを検証する。値が未設定または別環境のplistならビルドを停止する。Xcode CloudはWorkflowのEnvironment設定とApple側の署名管理を使用する。

## TestFlight配信コミットのE2E検証

1. Xcode Cloudの配信済みビルドから完全なコミットSHAを控える。
2. そのコミットをローカルでチェックアウトし、追跡ファイルに未コミット変更がないことを確認する。試験専用のiPhone Simulatorを用意し、そのUDIDを確認する。
3. `Config/GoogleService-Info-Staging.plist`を配置し、staging APIが利用できる状態で次を実行する。スクリプトは指定したSimulatorへアプリをインストールするため、既存データがある端末を指定しない。

   ```sh
   SSM_TESTFLIGHT_COMMIT='<TestFlightビルドの40桁コミットSHA>' \
   SSM_E2E_SIMULATOR_ID='<試験専用SimulatorのUDID>' \
   bash ci_scripts/run_maestro_e2e.sh
   ```

4. `DerivedData/ssm-maestro/maestro-junit.xml`と`maestro-large-text-junit.xml`で46フローの成否を確認する。失敗時は`DerivedData/ssm-maestro/maestro-artifacts/`のスクリーンショット、画面階層、コマンド履歴、Maestroログを確認する。成果物の保持・共有はローカルで行う。

`SSM_TESTFLIGHT_COMMIT`指定時にはスクリプトがHEADとの一致と追跡ファイルの未コミット変更を確認する。SimulatorアプリはXcode標準の「Sign to Run Locally」で署名する。Firebase AuthのKeychain利用に必要だが、App Store Connect APIキーは不要。TestFlight上の実機操作、production Firebase接続、配布済みIPAの動作はこのMaestro実行の検証範囲外となる。

## 動作確認と運用

- `main`へのマージ後、Xcode CloudのWorkflow実行、production構成のArchive、App Store ConnectのTestFlightビルドと内部配信を確認する。
- 配信ビルドのコミットSHAでMaestro E2Eを実行し、JUnitとデバッグ成果物を確認する。
- XcodeまたはFirebase SDKを更新したときは、Xcode CloudのTestFlight配信と同じコミットのSimulator E2Eを確認する。
