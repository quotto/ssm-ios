# データベース仕様書

## 1. 目的・正本・設計判断

- 本書は「シンプルサブスク管理」iOS版の端末内永続データ、スキーマ、更新単位、保護と障害回復を定義する。
- 対象は `IR-DATA-*`、`IR-CAT-*`、`IR-SET-*`、`IR-SYNC-*`、`IR-NFR-009`、`SHR-SCOPE-*`、`SHR-SYNC-*`、`SHR-REFRESH-*`、`SHR-LEAVE-*`、`SHR-DELETE-*`、`SHR-IDENTITY-*`、`SHR-CLIENT-003` である。
- 業務上の正本は[本リポジトリの要件定義](https://github.com/quotto/ssm-ios/blob/main/requirements.md)、通信上の正本は[API仕様書](https://github.com/quotto/ssm-server/blob/main/docs/api-specification.md)と[OpenAPI定義](https://github.com/quotto/ssm-server/blob/main/docs/openapi.yaml)とする。
- [Androidのデータベース仕様書](https://github.com/quotto/ssm-android/blob/main/docs/database-specification.md)は機能と保存境界の参照資料とする。

**保存技術**

- 採用する端末保存方式は、iOS標準の[Core Dataの`NSPersistentContainer`](https://developer.apple.com/documentation/coredata/nspersistentcontainer)を使用した単一のSQLite persistent storeである。
- 共有スナップショットの複数エンティティ一括置換、カテゴリ削除時の参照解除、共有開始用固定データ、再送操作を一つの保存境界で扱う。
- Core Data標準のモデル・コンテキストで管理し、直接SQLite文を操作する層や外部ORMを追加しない。
- 設定も同じstoreの独立エンティティに置き、処理ごとに保存単位を分ける。
- 実装で別の保存技術を採る場合も、本書の原子性、検証、バックアップ除外、回復条件を満たす設計変更を先に記録する。

**データの正本と共有範囲**

- ローカル専用状態では端末データを正本とし、共有状態ではServerを正本、端末DBを最後に**完全保存できた**スナップショットとする。
- 共有対象は登録サブスクリプションとカテゴリだけである。
- プリセット、換算レート、同意記録、最終確認日は共有しない。
- アプリ固有の永続ログは作らない。
- Firebase匿名認証のUID、認証状態、IDトークンはFirebase SDKの管理領域に委ね、アプリのCore Data storeへ複製しない。

## 2. 保存先と共通表現

| 保存先 | 内容 | 更新単位 |
| --- | --- | --- |
| `Application Support/SSM/subscription-manager.sqlite` | Core Data SQLite persistent store。登録、カテゴリ、プリセットと版、設定、共有状態・操作・メンバー・upload固定データ | 処理単位ごとに単一contextからpersistent storeへの1回の`save()` |
| Firebase SDK管理領域 | 匿名認証の状態とトークン | SDK契約 |

- アプリ管理の`SSM`ディレクトリとその内容（SQLiteの`-wal`・`-shm`を含む）に`URLResourceValues.isExcludedFromBackup`を設定し、ファイル保護は初回ロック解除後に読める設定とする。
- 作成時・再生成時に属性を再設定して検査する。
- Appleの[ファイルシステム指針](https://developer.apple.com/documentation/foundation/using-the-file-system-effectively)はApplication Supportのバックアップを標準動作とし、除外には明示設定を求める。
- [バックアップ最適化資料](https://developer.apple.com/documentation/foundation/optimizing-your-app-s-data-for-icloud-backup)も、ファイル操作で属性がリセットされ得ること、除外指定が復元不能を保証しないことを明記する。
- iCloud Documents、共有コンテナ、外部ファイル、Keychainへの独自コピー、エクスポートを使わない。
- 起動時の共有所属と保存データの照合を省略しない。（`IR-NFR-009`、`SHR-IDENTITY-004`〜`SHR-IDENTITY-006`）

| 表現 | 規則 |
| --- | --- |
| 識別子 | クライアント生成の登録・カテゴリ・mutation IDは小文字の標準UUID文字列。Server生成のworkspace・membership・upload IDも同形式を検証して保存する。 |
| 金額 | Core Data `Integer 64`、Swift `Int64`。JPYは円、USDはセント。浮動小数点値を保存・集計しない。プリセットAPIのUSDドル数値は十進値として検証してセントへ正規化する。共有APIのamountは初めから最小通貨単位の整数である。 |
| 日時 | Serverの`createdAt`・`updatedAt`、端末の同意・同期時刻、upload期限はUTC Unixミリ秒の整数。最終プリセット確認日は端末現地日付の`yyyy-MM-dd`。 |
| 版 | プリセット版はServerの正のUnixミリ秒値。workspace/item revisionは`1...9,007,199,254,740,991`の整数。 |
| 文字列 | 登録名・カテゴリ名はUnicode code pointで1〜100文字、前後空白・制御文字なし。入力時の末尾空白削除後、完全一致でカテゴリ名重複を判定する。Serverからの値は無断正規化せず、検証して保存する。 |

- 下記の名称はCore Dataモデルの論理エンティティ名・属性名であり、Core Dataが作成する物理SQLite表名を固定しない。
- 書込みは単一の直列化されたbackground contextで行い、親contextを挟まずpersistent store coordinatorへ直接保存する。
- [Appleの`save()`仕様](https://developer.apple.com/documentation/coredata/nsmanagedobjectcontext/save%28%29)では、子contextのsaveは親contextに変更を渡すだけなので、必ずpersistent storeへの保存完了を成功条件にする。
- カテゴリ参照には関係とNullify削除規則を、ID・名称の重複にはモデルの一意性制約と保存前検証を用いる。
- 件数・列挙・文字数・金額・参照整合はアプリ層で検証する。
- モデル版は`.xcdatamodeld`で管理し、初期版をv1とする。
- 新規storeの初期カテゴリ投入は、一つのcontextに全件作成して1回のsaveで完了させる。

## 3. 基本スキーマ

以下の「NULL不可」はCore Data属性の非Optional、PKは論理一意キーを表す。表中の`String`と`Integer 64`はCore Dataモデルの属性型である。列挙値、範囲、文字数、関係整合は書込み前に検証する。

### 3.1 `subscriptions`

| 列 | 型・制約 | 内容 |
| --- | --- | --- |
| `id` | String PK、UUID、NULL不可 | 登録ID。プリセットIDとは独立。 |
| `service_name` | String、NULL不可 | 検証済みサービス名。 |
| `billing_cycle` | String、`MONTHLY` / `ANNUAL` | 入力費用の請求周期。 |
| `amount` | Integer 64、0以上 | JPY円／USDセント。ローカル入力範囲は3.1後記。 |
| `currency` | String、`JPY` / `USD` | 通貨。 |
| `category` | `categories`へのOptional関係、Nullify削除規則 | 未設定は関係なし。APIの`categoryId`は参照先の`id`から得る。 |
| `status` | String、`ACTIVE` / `INACTIVE` | 利用状況。 |
| `created_at` | Integer 64、NULL不可 | ローカル作成時刻または共有snapshotのServer時刻。 |
| `updated_at` | Integer 64、NULL不可 | ローカル更新時刻または共有snapshotのServer時刻。 |
| `server_revision` | Integer 64、NULL可 | ローカル専用ではNULL、共有snapshotでは1以上。 |

- `status`、`service_name`、`category.id`を検索条件として用い、実測で必要な属性に索引を設定する。
- カテゴリIDを別の文字列属性へ二重保存しない。
- ローカル入力ではJPY 0〜100,000,000円、USD 0〜100,000,000セント（1,000,000.00ドル）を許す。
- 共有DTOと同じ上限を入力・保存時にも適用する。
- プリセット更新でこのエンティティを変更しない。（`IR-DATA-001`〜`IR-DATA-005`、`IR-DATA-001-3`）

### 3.2 `categories`

| 列 | 型・制約 | 内容 |
| --- | --- | --- |
| `id` | String PK、UUID | カテゴリID。 |
| `name` | String、NULL不可、一意性制約 | 検証後の名称を完全一致で一意にする。 |
| `color` | String、NULL不可 | 標準16色の大文字`#RRGGBB`。 |
| `server_revision` | Integer 64、NULL可 | ローカル専用ではNULL、共有snapshotでは1以上。 |
| `created_at` | Integer 64、NULL可 | ローカル専用ではNULL可、共有時はServer値。 |
| `updated_at` | Integer 64、NULL可 | 同上。 |

- 初回作成時と共有失効初期化時は要件`IR-DATA-007`の16件を投入し、その時点で各カテゴリに新しいUUIDを付ける。
- 共有失効初期化では旧登録とカテゴリを全件削除するため、旧IDを再利用しない。
- カテゴリの表示順は名前順であり、初期表の表示順番号を永続列として持たない。
- プリセットのカテゴリ名とは結合しない。（`IR-DATA-006`〜`IR-DATA-008`）

### 3.3 `presets`

| 列 | 型・制約 | 内容 |
| --- | --- | --- |
| `service_id` | String、複合PK | API `serviceId`。1〜64文字。 |
| `plan_id` | String、複合PK | API `planId`。1〜64文字。 |
| `service_name` | String、NULL不可 | API `serviceName`。 |
| `plan_name` | String、NULL不可 | API `planName`。空文字可。 |
| `category` | String、NULL不可 | API `category`。カテゴリとの関係なし。 |
| `monthly_price` | Integer 64、NULL可 | JPY円／USDセント。NULLは月額設定なし。 |
| `annual_price` | Integer 64、NULL可 | JPY円／USDセント。NULLは年額設定なし。 |
| `currency` | String、`JPY` / `USD` | API通貨。 |

- 論理複合キー`(service_id, plan_id)`に一意性制約を付ける。
- `service_name`、`plan_name`、`category`を検索可能にする。
- 月額・年額の少なくとも一方がNULL以外であることと、APIのID・価格・並びを全件検証する。
- APIのUSD価格はドル単位のJSON数値であり、小数第2位を超えない十進値だけをセントへ変換する。
- 登録データへの関係は作らない。（`IR-CAT-006`、`IR-SYNC-004`）

### 3.4 `preset_sync_state`

| 列 | 型・制約 | 内容 |
| --- | --- | --- |
| `state_id` | Integer 64 PK、常に1 | 単一行キー。 |
| `preset_version` | Integer 64、正の整数 | 現在の`presets`全件に対応するAPI `version`。 |

プリセット未取得時はオブジェクトを置かない。`presets`全件の洗い替えとこの版の更新を一つのprivate contextで変更し、persistent storeへ1回のsaveで確定する。`app_settings`に版を重複保持しない。（`IR-SYNC-010`）

### 3.5 `app_settings`

`settings_id=1`の単一オブジェクトとする。共有snapshotの適用・解除・失効初期化では削除しない。

| 属性 | 型・初期値 | 内容 |
| --- | --- | --- |
| `settings_id` | Integer 64、常に1 | 単一オブジェクトの論理一意キー。 |
| `exchange_rate_jpy_per_usd` | Integer 64、初期160 | 1 USDの円換算値。1以上。 |
| `last_preset_version_check_local_date` | String、NULL可 | 成功時の端末現地日付`yyyy-MM-dd`。 |
| `sharing_consent_version` | String、NULL可 | 初期版`sharing-consent-v1`。 |
| `sharing_consent_at_epoch_millis` | Integer 64、NULL可 | 同意した端末時刻。版と同時に保存する。 |
| `has_local_user_changes` | Boolean、初期false | 初期16カテゴリ以外にローカル登録・カテゴリを作成、変更、削除した履歴。共有復元時の置換確認判定。 |

- 初回store作成時に初期値を保存する。
- 読込不能・破損時は値を推測して上書きせず設定読込エラーとして扱う。
- 共有同意の版と時刻は一つのsaveで更新し、その成功後だけ共有開始要求を送る。
- 同意が保存できなければ開始しない。
- 同意保存後に共有操作オブジェクトの保存が失敗した場合は同意記録だけ残してローカルデータを維持する。
- プリセット本体・版と確認日の更新も別saveなので、第5章の再確認規則で整合させる。（`IR-SET-001`〜`IR-SET-004`、`SHR-CLIENT-003`）

## 4. 共有スキーマ

共有用のエンティティは初期モデルに含める。`sharing_state`オブジェクトがないときはローカル専用であり、途中操作があっても共有データを先行確定したことにはしない。

### 4.1 `sharing_state`

| 列 | 型・制約 | 内容 |
| --- | --- | --- |
| `state_id` | Integer 64 PK、常に1 | 単一行キー。 |
| `workspace_id` | String、UUID、NULL不可 | 最後に完全保存したworkspace。 |
| `self_membership_id` | String、UUID、NULL不可 | `sharing_members`の本人行と一致。 |
| `role` | String、`OWNER` / `MEMBER` | Serverが返した本人role。 |
| `workspace_revision` | Integer 64、1以上 | 最後に完全保存したsnapshotの世代。 |
| `lifecycle_state` | String、`SHARED_OWNER` / `SHARED_MEMBER` / `REVOCATION_PENDING` | 最後に確認した状態。 |
| `last_sync_succeeded_at` | Integer 64、NULL可 | 鮮度表示・自動更新抑制用の端末時刻。 |

この表のroleは画面表示用であり、Serverの認可根拠にはしない。`X-Workspace-Id`へ送るworkspace IDは失効判定用hintであり、認可根拠ではない。

### 4.2 `sharing_members`

| 列 | 型・制約 | 内容 |
| --- | --- | --- |
| `membership_id` | String PK、UUID | 管理APIの対象ID。 |
| `role` | String、`OWNER` / `MEMBER` | Server snapshotのrole。 |
| `label` | String、1〜30 code point | 全メンバー必須の表示名。重複可。 |

snapshotごとに全置換する。OWNER行は1件、本人ID・roleと一致する行は正確に1件であることを保存前に検証する。UIDは保存しない。

### 4.3 `sharing_operation`

未完了の共有mutationまたは回復対象を1件だけ持つ。新たな破壊操作は既存操作が完了・明示中止した後に開始する。`operation_id=1`の一意性制約を付ける。

| 列 | 型・制約 | 内容 |
| --- | --- | --- |
| `operation_id` | Integer 64 PK、常に1 | 単一行キー。 |
| `operation_type` | String、NULL不可 | `START_UPLOAD`、`JOIN`、`CATEGORY_CREATE/UPDATE/DELETE`、`SUBSCRIPTION_CREATE/UPDATE/DELETE`、`MEMBER_UPDATE/DELETE`、`LEAVE`、`CLOUD_DELETE`。 |
| `create_mutation_id` | String、UUID、NULL可 | workspace作成再送用。 |
| `workspace_id` | String、UUID、NULL可 | 発行済み／対象workspace。 |
| `upload_id` | String、UUID、NULL可 | 開始uploadのServer発行ID。 |
| `expires_at` | Integer 64、NULL可 | upload期限。 |
| `checksum` | String、NULL可 | 固定upload全件のcanonical SHA-256。 |
| `category_chunk_count` | Integer 64、0以上、NULL可 | 固定計画のchunk数。 |
| `subscription_chunk_count` | Integer 64、0以上、NULL可 | 同上。 |
| `activate_mutation_id` | String、UUID、NULL可 | activate再送用。 |
| `expected_workspace_revision` | Integer 64、NULL可 | cloud delete事前条件。 |
| `delete_mutation_id` | String、UUID、NULL可 | cloud delete再送用。 |
| `target_item_id` | String、UUID、NULL可 | 通常CRUD・member操作の対象。 |
| `item_mutation_id` | String、UUID、NULL可 | 通常CRUD・member操作・leave再送用。 |
| `expected_item_revision` | Integer 64、NULL可 | item update/deleteの事前条件。 |
| `request_body` | String、妥当なJSON、NULL可 | 同一mutation IDで厳密に再送する検証済み本文。 |
| `created_at` | Integer 64、NULL不可 | 端末時刻。 |

- mutation ID、body、revisionは**送信前**に一緒に保存し、結果不明時は変えずに24時間以内に再送する。
- 成功応答と端末適用の完了後に削除する。
- 招待token、URL、Firebase UID、IDトークンは永続化しない。
- JOINは所属再照会が必要という事実だけを保存し、招待acceptの再送は同一プロセスでtokenを保持している間だけ行う。
- 再起動後は`GET /v1/sharing/workspace`で所属を確認する。
- 招待発行は同じURLを再現できないためmutation再送契約に含めず、発行結果が不明でも自動再発行しない。

### 4.4 `sharing_upload_categories`・`sharing_upload_subscriptions`

共有開始時の全件を固定し、再起動後も同じchunkとchecksumを再現する。両エンティティは送信用DTOの項目だけを保存し、複製元の`server_revision`、`created_at`、`updated_at`は持たない。

#### 4.4.1 `sharing_upload_categories`

| 列 | 型・制約 | 送信先 |
| --- | --- | --- |
| `id` | String、論理PK、小文字UUID、NULL不可 | `CategoryInput.id` |
| `name` | String、1〜100 code point、NULL不可 | `CategoryInput.name` |
| `color` | String、標準16色の大文字`#RRGGBB`、NULL不可 | `CategoryInput.color` |

#### 4.4.2 `sharing_upload_subscriptions`

| 列 | 型・制約 | 送信先 |
| --- | --- | --- |
| `id` | String、論理PK、小文字UUID、NULL不可 | `SubscriptionInput.id` |
| `service_name` | String、1〜100 code point、NULL不可 | `SubscriptionInput.serviceName` |
| `billing_cycle` | String、`MONTHLY` / `ANNUAL`、NULL不可 | `SubscriptionInput.billingCycle` |
| `amount` | Integer 64、0〜100,000,000、NULL不可 | `SubscriptionInput.amount`。JPYは円、USDはセント |
| `currency` | String、`JPY` / `USD`、NULL不可 | `SubscriptionInput.currency` |
| `category_id` | String、小文字UUID、NULL可 | `SubscriptionInput.categoryId`。NULLはカテゴリなし |
| `status` | String、`ACTIVE` / `INACTIVE`、NULL不可 | `SubscriptionInput.status` |

- 各`id`の一意性をモデル制約と保存前検証で保証する。`category_id`がNULL以外なら、固定した`sharing_upload_categories.id`に存在することを検証する。
- 名称は前後空白・制御文字を含まないことを固定前に検証する。金額は通貨にかかわらず最小通貨単位で上表の範囲に収める。
- 両集合をそれぞれID昇順に並べ、API指定のキー順・空白なしUTF-8 JSONでchecksumを算出する。0件でも空配列を含める。
- 固定後は行を部分変更せず、`START_UPLOAD`中のローカルCRUDを止める。共有開始完了、明示中止、期限切れ確定時には、操作行・chunk行と同じ保存単位で両集合を削除する。

### 4.5 `sharing_upload_chunks`

| 列 | 型・制約 | 内容 |
| --- | --- | --- |
| `kind` | String、`CATEGORY` / `SUBSCRIPTION`、複合PK | chunk種別。 |
| `chunk_index` | Integer 64、0以上、複合PK | 種別内の0始まり連番。 |
| `mutation_id` | String、UUID | そのchunkの固定再送ID。 |
| `state` | String、`PENDING` / `SENDING` / `ACCEPTED` | 応答不明のSENDINGは同じIDで再送。 |

`(kind, chunk_index)`に複合一意性制約を付ける。各種別をID昇順で100件以下ずつ区切り、category chunkをすべて受理させてからsubscription chunkを送る。chunk境界とmutation IDは回復時に変えない。

## 5. 保存・同期・原子的処理

### 5.1 ローカル登録とカテゴリ

- 入力検証後にUUIDを生成し、ローカル登録では端末時刻を`created_at`・`updated_at`へ保存する。
- 登録画面からの新カテゴリ作成と登録保存が一つの確定操作になる場合は同一private contextの1回のsaveにする。
- 変更時は入力可能項目と`updated_at`だけを更新する。
- カテゴリ削除では関係のNullify削除規則で登録の参照を解除し、登録オブジェクトを残す。
- これらを同じprivate contextの1回のsaveで確定する。
- 100カテゴリ・1,000登録の上限を保存直前にも再確認する。
- ローカル専用状態で利用者が登録・カテゴリを作成、変更、削除した場合は、同じcontextのsaveで`app_settings.has_local_user_changes`をtrueにする。
- 初期16カテゴリの自動投入は変更履歴に含めない。
- 換算レートの変更は元金額を書き換えず表示・集計時に反映する。

### 5.2 プリセット全件更新

1. 起動時の重複要求をプロセス内で集約し、最終確認日が当日の場合は問い合わせを省略する。
2. バージョンAPI失敗時は保存値を変更しない。取得版が保存版以下なら「更新不要の確認成功」とする。
3. 新しい版または未取得ならマスターAPIを取得し、全DTOと本体版が確認版以上であることを検証する。
4. `presets`の全件洗い替えと`preset_sync_state`更新を一つのprivate contextで行い、persistent storeへの1回のsaveで完了させる。失敗時はcontextをrollbackし、旧全件と旧版を保持する。
5. 更新成功または更新不要確認の後、成功時点の現地日付を`app_settings`へ別contextのsaveで保存する。
   - 日付保存だけ失敗した場合は本体・版を巻き戻さず、次回起動で再確認する。
   - 本体・版のsaveに失敗した場合は日付を更新しない。
   - 更新不要なら本体を触らず日付だけ保存する。これらの保存失敗はユーザーへ通知しない。

プリセットAPIへ登録内容、設定値、検索条件、共有情報を送らない。（`IR-SYNC-001`〜`IR-SYNC-011`）

### 5.3 完全共有snapshotの適用

**保存前の検証**

- `GET /v1/sharing/workspace`、共有開始activate、招待acceptの`{snapshot,selfMembership}`を受信したら、書込み前にworkspace・本人membership、全ID・重複、role、件数、文字列、金額、色、カテゴリ参照、時刻、revisionを全件検証する。
- 色は英字の大小を区別せず標準16色に合致することを確認し、大文字へ正規化する。
- 形式が正しくても対象外の色があればsnapshot全体を拒否する。
- snapshotの配列を別世代と混ぜない。
- 保存済みworkspaceと異なるsnapshotや古いrevisionを無条件に適用せず、回復フローと所属確認へ送る。
- `selfMembership`はmembers内の正確に1件とID・roleが一致し、OWNERが正確に1人であることを必須とする。

**不可分保存**

- 検証成功後、persistent store coordinatorに直接接続した**一つのprivate contextの1回の`save()`**で`subscriptions`、`categories`、`sharing_members`を全置換し、`sharing_state`のworkspace・本人・role・revision・同期時刻を確定し、完了した`sharing_operation`とuploadエンティティを削除する。
- 古い登録を消し、カテゴリを置換し、登録を挿入する順で関係を整合させる。
- save失敗時はcontextをrollbackして破棄し、旧完全版と再送情報をpersistent storeに残す。
- save成功後にview contextを更新してUIへ反映する。
- プリセット、換算レート、同意は変更しない。
- `has_local_user_changes`はtrueなら維持する。
- 起動時の同UID所属復元でこのフラグがtrueなら、ユーザー確認後だけこの処理を行う。（`SHR-REFRESH-003`、`SHR-REFRESH-004`、`SHR-IDENTITY-004`〜`SHR-IDENTITY-006`）

### 5.4 共有mutation・削除・回復

**共有開始・通常CRUD**

- 共有開始は、上限とServer DTO互換性を検証した後、upload固定データ、chunk計画、`sharing_operation`を一つのprivate contextのsaveで作る。
- 作成応答のworkspace・upload IDと期限も一緒に操作オブジェクトへ確定する。
- activate成功まではローカル専用データを維持する。
- 通常共有CRUDは操作オブジェクトを送信前に保存し、Server成功後に完全snapshotを取得・適用して操作を完了する。
- 更新応答だけで他の配列とrevisionをつぎはぎしない。
- `ITEM_CONFLICT`では入力と旧完全版を維持し、最新版取得後に再編集する。
- カテゴリ削除の参照解除はServer側の不可分処理の結果をsnapshot全件として適用する。

**退出・失効**

- MEMBERのleave成功、または`SHARING_REVOKED`／`WORKSPACE_DELETED`の明示的確認時は、登録・カテゴリ・共有状態・操作・upload・メンバーを一つのprivate contextで削除し、初期カテゴリ16件を同じsaveで再投入し、`has_local_user_changes`をfalseへ戻す。
- 換算レート・同意・プリセットは維持する。
- 401、404、通信失敗、タイムアウト、503だけでは初期化しない。

**OWNERによる全共有削除**

- OWNERのcloud deleteは最新snapshotを保存し、`expectedWorkspaceRevision`・mutation IDを操作オブジェクトへ保存してから送信する。
- 成功、または同じworkspaceの削除を回復時に明示確認できた場合は、登録・カテゴリを保持して`server_revision`をNULLへ戻し、共有関連エンティティだけを一つのprivate contextのsaveで削除してローカル専用へ戻す。
- 同じsaveで`has_local_user_changes`をtrueにし、後日同じUIDの別の共有所属が見つかっても保持したデータを確認なしに置換しない。
- 別の通常同期で削除を検知した場合は前項の失効初期化を適用する。

**再起動後の回復**

- 保存済み操作の種類とServer所属を照会し、receipt有効期間内は同一mutation ID・本文・事前revisionで再送する。
- 結果が確定しない間は操作オブジェクトと旧完全版を維持する。
- `INVALID_SNAPSHOT`、不一致、期限切れでは自動再試行を止め、破棄可否を個別に判断する。

## 6. 起動時の整合性と保護

- 起動時にCore Data persistent storeの読込み可否、モデル互換性、単一行エンティティと関係の整合を確認し、破損を初期化と同一視しない。書込み失敗、容量不足、アプリ終了では旧完全版を残す。
- 共有状態が保存されているときは現在の匿名UIDで所属を照会する。保存されたworkspace hint、本人membership、Serverの応答が食い違うときは表示・編集を保留し、確認なしに置換または削除しない。
- `sharing_state`がない起動時も現在の匿名UIDの所属を確認する。
- 同じUIDのACTIVE所属があり、完全snapshotを検証できれば、`has_local_user_changes=false`かつ初期16カテゴリ以外の登録・カテゴリがない場合だけ自動復元する。
- それ以外は置換確認を求める。
- 所属なし・通信失敗だけではローカルデータを消さない。
- 復元されたバックアップ、別UID、古いoperation、保存時刻の逆転を検出しても自動マージ・自動上書きしない。端末データの外部バックアップ／移行機能は提供しない。
- 登録内容、認証情報、招待URL・token、mutation request body、API本文をログ・クラッシュ診断に含めない。設定や共有の書込みエラーは秘密を含まない固定コードで報告する。

## 7. 検証項目

単体・保存境界テストでは次を確認する。

- **入力・参照**：UUID、文字数、金額、カテゴリ重複、初期16件の名称・色、再初期化時の新ID、Nullify削除。
- **共有色**：標準16色すべて、小文字表記、対象外の`#RRGGBB`を含むsnapshotの検証。
- **保存**：プリセット本体と版の同時更新、確認日だけの保存失敗、同意と操作の片側失敗、snapshot途中失敗のロールバック。
- **整合**：本人membership不一致、カテゴリ参照不正、古いrevision、バックアップ除外属性、persistent store破損。
- **再送・回復**：同一mutation再送、upload再起動、join応答喪失、OWNER削除応答喪失、MEMBER失効。

共有とプリセットの通信失敗後も、最後の完全版を読み出せることを合格条件とする。

## 8. API契約との差異と採用方針

- Serverは任意の`#RRGGBB`を許す。
- iOSはAndroidと同じ標準16色を英字の大小を区別せず検証し、合致した色を大文字で保存する。
- 対象外の色を含むsnapshotは他色への置換や部分保存をせず、旧完全版を維持して同期エラーを示す。
