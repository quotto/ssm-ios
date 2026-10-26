# CI/CDパイプライン

## 方針

| 起点 | 実行環境 | 処理 |
| --- | --- | --- |
| `main` 向けPull Requestの作成・更新 | GitHub Actions | iOS Simulatorでテストし、署名したstaging IPAをFirebase App Distributionへ配信 |
| `main` へのマージ | Xcode Cloud | `Release`構成でArchiveし、TestFlightへ配信 |

Firebase Test Labは2027年9月30日に終了予定のため使用しない。Pull RequestではGitHub ActionsがiPhone 17 Pro SimulatorでXCTestを実行した後、staging構成の署名済みIPAをFirebase App Distributionへ配信する。

Simulatorテストとテスター向け配信は別工程。Firebase App DistributionのiOS IPAはAd Hoc署名とテスター端末のUDID登録が必要で、未登録端末ではインストールできない。初回配信時はテスター招待後に届くUDIDをApple Developer Portalへ登録し、プロビジョニングプロファイルを更新して再配信する。

現在、stagingとproductionは同じBundle ID `com.simplesubscriptionmanager`を使用する。Firebase App DistributionとTestFlightの配信先・テスター管理は別になるが、iOS上では同じアプリ識別子のため、両環境を同じ端末へ別アプリとして同時インストールできない。環境別に共存させる場合はstaging Bundle IDを分け、Firebase登録、署名設定、Universal LinksのAASA設定も更新する必要がある。

## バージョンとビルド番号

- バージョンは `メジャー.マイナー.ビルド番号` とする。初期値は `1.0`。
- メジャー・マイナーは `Config/Version.xcconfig` の `VERSION_MAJOR`・`VERSION_MINOR` を手動で変更する。
- パッチは `CURRENT_PROJECT_VERSION` と同じ値とし、`MARKETING_VERSION` で組み立てる。
- アプリと内蔵 `SubscriptionCore.framework` は共通の設定を使う。

| ビルド環境 | ビルド番号 | バージョン例 |
| --- | --- | --- |
| ローカル | `0` | `1.0.0` |
| GitHub Actions（staging） | `GITHUB_RUN_NUMBER` | run numberが42なら `1.0.42` |
| Xcode Cloud（production） | `CI_BUILD_NUMBER` | Build 21なら `1.0.21` |

- stagingとproductionは配信先ごとの番号を使い、両CI間で共通の連番は管理しない。
- GitHub Actionsは同一runの再実行で同じ番号を使う。新しい番号が必要な場合は新規runを開始する。Xcode Cloudの再ビルドでは新しいBuild番号を使う。
- Xcode Cloudでは `ci_scripts/ci_pre_xcodebuild.sh` が一時チェックアウト内のビルド番号を更新してからビルドする。エクスポート時の採番だけに依存しない。
- `test-without-building` は採番済みのテスト成果物を使う別ワーカーで実行され、ソースの設定ファイルを持たないため採番処理を行わない。`build-for-testing` や `archive` では設定ファイルがなければ失敗させる。
- アプリの `CFBundleShortVersionString` は `MARKETING_VERSION`、`CFBundleVersion` は `CURRENT_PROJECT_VERSION` を参照する。frameworkはInfo.plist自動生成で同じ値を設定する。

## GitHub Actions

ワークフローは `.github/workflows/ios.yml`。`main`向けPull Requestの作成・更新時にGitHubホストの`macos-26`ランナーでXcodeの利用可能な安定版を使い、Simulatorテストとstaging配信を行う。

```sh
xcodebuild test \
  -project SimpleSubscriptionManager.xcodeproj \
  -scheme SimpleSubscriptionManager \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -resultBundlePath "$RUNNER_TEMP/ssm-ios-tests.xcresult" \
  -enableCodeCoverage YES \
  CODE_SIGNING_ALLOWED=NO
```

共有SchemeのTest Actionでコードカバレッジを有効にし、GitHub Actionsでも`-enableCodeCoverage YES`を指定する。テスト後に`xcrun xccov view --report`でレポートを生成し、アプリ本体と`SubscriptionCore`のターゲット・ソースファイル別カバレッジをActionsのジョブログと実行サマリーへ出力する。Firebaseなどの依存パッケージはサマリーから除外する。テキストレポートと詳細を含む`.xcresult`はActionsのartifactからダウンロードできる。forkからのPull Requestもカバレッジを含むSimulatorテストを実行できる。テストに失敗すると必須チェックも失敗する。Simulatorテストjobはコード署名を無効にするため、Apple DeveloperやGoogle Cloudの認証情報は不要。staging配信jobは署名とアップロードのために後述の認証情報を使う。

staging配信jobは同一リポジトリからのPull Requestに限り実行する。GitHub Repository Settings → Environmentsで`staging`環境を作成し、配信に必要な値を登録する。forkからのPull RequestはSimulatorテストのみ実行する。

### GitHub `staging` EnvironmentのSecrets

| Secret | 内容 |
| --- | --- |
| `GOOGLE_SERVICE_INFO_PLIST_BASE64` | staging Firebase plistのBase64値。staging Environment内で使うため環境名は付けない。Workflowは`PROJECT_ID=ssm-stg`を検証する |
| `ASC_API_KEY_P8_BASE64` | App Store Connect Team APIキー `.p8` のBase64値。Xcode自動署名とクラウド署名の認証に使用 |
| `ASC_API_KEY_ID` | App Store Connect API Key ID |
| `ASC_API_ISSUER_ID` | App Store Connect Issuer ID |

### GitHub `staging` EnvironmentのVariables

| Variable | 内容 |
| --- | --- |
| `GOOGLE_CLOUD_WORKLOAD_IDENTITY_PROVIDER` | `projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/<POOL_ID>/providers/<PROVIDER_ID>` |
| `GOOGLE_CLOUD_SERVICE_ACCOUNT` | Firebase App Distribution配信用サービスアカウント |
| `FIREBASE_APP_ID` | Firebase Consoleのstaging iOSアプリFirebase App ID |
| `FIREBASE_APP_DISTRIBUTION_GROUPS` | 配信先のApp Distributionグループalias。複数はカンマ区切り |

### Google Cloud Workload Identity Federationの設定

1. Google Cloud Consoleでプロジェクト`ssm-stg`を選ぶ。IAMと管理 → Workload Identity Federationを開き、Workload Identity Poolを作成する。例としてPool IDは`github-actions`、表示名は`GitHub Actions`とする。
2. 作成したPoolにProviderを追加する。Provider typeは`OpenID Connect (OIDC)`、Provider nameは`GitHub Actions staging`、Provider IDは`ssm-ios-staging`、Issuer URLは`https://token.actions.githubusercontent.com`（末尾の`/`なし）、Audienceは`Default audience`を選ぶ。Provider IDは作成後に変更できない。
3. `Configure provider attributes`の`Attribute mapping`に次の5行を登録する。左欄がGoogle attribute、右欄がOIDC attribute。

   | Google attribute | OIDC attribute |
   | --- | --- |
   | `google.subject` | `assertion.sub` |
   | `attribute.repository` | `assertion.repository` |
   | `attribute.event_name` | `assertion.event_name` |
   | `attribute.base_ref` | `assertion.base_ref` |
   | `attribute.environment` | `assertion.environment` |

4. 同じ画面の`Attribute condition`に次を入力してProviderを保存する。これにより、対象リポジトリの`main`向けPull Requestで、GitHub Environmentが`staging`のjobだけを許可する。

   ```text
   attribute.repository == 'quotto/ssm-ios' &&
   attribute.event_name == 'pull_request' &&
   attribute.base_ref == 'main' &&
   attribute.environment == 'staging'
   ```

5. IAMと管理 → サービスアカウントで、`ssm-stg`に配信用サービスアカウントを作成する。次にIAMと管理 → IAMで、このサービスアカウントのメールアドレスをPrincipalとして追加し、Firebase App Distribution Admin (`roles/firebaseappdistro.admin`) を付与する。
6. サービスアカウント一覧で作成したアカウントを開き、権限 → `Grant access`を選ぶ。`New principals`に次を入力し、`Assign roles`でWorkload Identity User (`roles/iam.workloadIdentityUser`) を選ぶ。`<PROJECT_NUMBER>`は`ssm-stg`のプロジェクト番号、Pool IDとRepositoryの値は上記と同じ。

   ```text
   principalSet://iam.googleapis.com/projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/github-actions/attribute.repository/quotto/ssm-ios
   ```

   サービスアカウントキーJSONは作らない。
7. GitHub Actions用に次の値を作る。`<PROJECT_NUMBER>`はGoogle Cloud Consoleのプロジェクト情報にある数値で、Project IDの`ssm-stg`とは異なる。

   ```text
   projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/github-actions/providers/ssm-ios-staging
   ```

   この完全なProvider名をGitHub Environment `staging`のVariable `GOOGLE_CLOUD_WORKLOAD_IDENTITY_PROVIDER`へ、サービスアカウントのメールアドレスを`GOOGLE_CLOUD_SERVICE_ACCOUNT`へ登録する。Firebase App DistributionのアプリIDは同Environmentの`FIREBASE_APP_ID`へ登録する。

認証で`invalid_grant: Error connecting to the given credential's issuer`が出た場合は、GitHub EnvironmentのProvider名ではなく、Google Cloud側ProviderのIssuer URLを確認する。Issuer URLを`https://token.actions.githubusercontent.com`にし、`https://token.actions.githubusercontent.com/.well-known/openid-configuration`と、そのJSONにある`jwks_uri`の両方をブラウザーから開けることを確認する。

認証ログに`Permission 'iam.serviceAccounts.getAccessToken' denied`が出た場合は、Workload Identity Providerの受け入れではなく、サービスアカウントの権限付与を確認する。サービスアカウント`app-distributor@ssm-stg.iam.gserviceaccount.com`の権限に、次のPrincipalへWorkload Identity User (`roles/iam.workloadIdentityUser`) を付与する。これはプロジェクトIAMではなく、対象サービスアカウントのIAMポリシーに設定する。

```text
principalSet://iam.googleapis.com/projects/777850882398/locations/global/workloadIdentityPools/github-actions-staging/attribute.repository/quotto/ssm-ios
```

Pool ID、プロジェクト番号、属性名、Repositoryの値が実際のProviderとAttribute mappingに一致することも確認する。サービスアカウントには別途、プロジェクト側でFirebase App Distribution Admin (`roles/firebaseappdistro.admin`) が必要。Workflowはトークン発行を認証step内で先に検証し、権限不足を配信前に報告する。

WorkflowはApp Store Connect APIキーでXcodeの自動署名を実行し、Ad Hoc IPAをエクスポートする。Apple DeveloperチームのUsers and Accessで、APIキーのユーザーにクラウド管理Distribution証明書を使う権限を付与する。Account HolderまたはAdminには既定で権限があり、Developerには`Access to Cloud Managed Distribution Certificate`を許可する。自動署名が作成・更新するAd Hocプロビジョニングプロファイルには、Firebase App Distributionのテスター端末が登録されている必要がある。

GitHub-hosted runnerは各jobで新しい仮想マシンを使い、job終了時に破棄する。そのため、runnerのキーチェーンにXcodeが生成したローカル証明書と秘密鍵を保存しても次回jobには引き継がれない。Distribution署名はAppleのクラウド管理証明書を使い、Apple側で管理される署名資材を各実行で自動利用する。手動で証明書を書き出したり、`.p12`をGitHub Secretsへ保存したりしない。

Staging配信では`Release`構成を使い、`Config/Staging.xcconfig`と`Config/Staging.entitlements`を明示してStaging向けArchiveを作る。Archiveは`CODE_SIGNING_ALLOWED=NO`で生成し、GitHub-hosted runner上でDevelopment証明書を作らない。ArchiveからAd Hoc IPAをエクスポートする時にXcodeの自動配布署名を行い、Appleのクラウド管理Distribution証明書を使う。`-xcconfig`は全ターゲットへ適用されるため、Bundle IDはアプリターゲットに設定し、内包するフレームワークと重複させない。アップロード前にIPAのコード署名、プロファイルのTeam ID・App ID・有効期限・登録端末の有無を検証する。

Base64値はローカル端末で生成し、GitHub Environment `staging`のSecretsへ登録する。plist、`.p12`、プロファイル、秘密鍵、パスワードをIssue、PR、ログ、リポジトリへ貼り付けない。

```sh
base64 -i Config/GoogleService-Info-Staging.plist | tr -d '\n'
base64 -i "/path/to/AuthKey_<KEY_ID>.p8" | tr -d '\n'
```

WIFのIssuer、claim、attribute conditionの意味は[Google Cloudの設定ガイド](https://cloud.google.com/iam/docs/workload-identity-federation-with-deployment-pipelines)と[GitHub OIDC claim一覧](https://docs.github.com/en/actions/reference/security/oidc)を参照する。

Firebase App DistributionのiOSリリースは150日間保持される。テスター端末はApple Developer Portalへ登録し、Ad Hoc provisioning profileへ含める。Firebase App Distributionは端末UDIDの登録通知とCSV出力を提供するが、プロファイル更新と再配信の自動化は別途構成が必要。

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

`ci_post_clone.sh`は両方のplistを生成し、project IDを検証する。値が未設定または別環境のplistならビルドを停止する。Firebase plistはGitHub ActionsのSimulatorテストでは不要。Xcode CloudはWorkflowのEnvironment設定とApple側の署名管理を使用する。

## 動作確認と運用

- Pull RequestでSimulatorのXCTest、staging IPAの署名・エクスポート、Firebase App Distribution配信を確認する。
- `main`へマージ後、Xcode CloudのWorkflow実行、production構成のArchive、App Store ConnectのTestFlightビルドと内部配信を確認する。
- Xcode/Firebase SDKまたはGitHub Actionsのrunner imageを更新するときは、Simulatorテスト、staging IPA配信、Xcode CloudのTestFlight配信を確認する。
