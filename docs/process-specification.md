# 処理方式設計書

## 1. 目的と参照資料

- 本書は「シンプルサブスク管理」iOSクライアントの入力、集計、端末保存、API連携および共有状態の処理方式を定める。
- 要件の正本は[本リポジトリの要件定義](https://github.com/quotto/ssm-ios/blob/main/requirements.md)、画面の入出力は[画面定義書](https://github.com/quotto/ssm-ios/blob/main/docs/page-specification.md)とする。
- 機能上の参照元は[Android処理方式設計書](https://github.com/quotto/ssm-android/blob/main/docs/process-specification.md)、通信契約は[Server API仕様書](https://github.com/quotto/ssm-server/blob/main/docs/api-specification.md)および[OpenAPI定義](https://github.com/quotto/ssm-server/blob/main/docs/openapi.yaml)とする。
- API契約にないiOS固有の方式は本書で設計判断として記す。

**対象と実装基盤**

- 正式対象はiOS 18以上のiPhoneで、iPadOS 18以上ではiPhoneアプリの互換動作とする。
- 実装技術はSwift、SwiftUI、Core DataのSQLite永続ストア、[URLSession](https://developer.apple.com/documentation/foundation/urlsession)、Firebase Authentication SDKを採用する**設計判断**とする。
- UI状態と永続データの境界を明確にし、単一SQLite persistent storeに直結するprivate contextの一度の`save()`を不可分更新の単位とする。
- [AppleのCore Data資料](https://developer.apple.com/documentation/coredata/nsmanagedobjectcontext/save())が説明する親子コンテキストの保存境界に注意し、親子contextや複数storeを跨ぐ原子性は前提にしない。
- 外部ストアへの保存成功後だけUIへ新状態を反映する。
- 外部ライブラリは匿名認証に必要なFirebase SDKに限定する。
- 実装時に異なる保存方式を採用する場合は、本書のトランザクション、失敗回復、バックアップ除外を同等に満たすことを確認して本書を更新する。

**画面状態**

- トップレベルは「一覧」「サマリー」「カテゴリ」「共有」「設定」の5タブ、初期画面は一覧とする。
- 検索語、絞込み、表示期間などの一時UI状態はタブ移動・画面再構築をまたいで保持する。
- 未保存フォームは明示的な破棄まで保持し、アプリ終了後のフォーム復元は要求しない。（`IR-SUM-008`、`IR-LIST-018`、`IR-SUM-018`、`IR-EDIT-011`、`SHR-CLIENT-008`）

## 2. 入力検証と登録処理

**名称・カテゴリ参照**

- サービス名とカテゴリ名はUnicode code pointで1〜100文字。
- 先頭空白・制御文字を拒否し、末尾空白を削除してから再検証する。
- カテゴリ名は正規化後の完全一致で重複を判定し、大文字小文字・Unicode正規化による同一視はしない。
- カテゴリは保存済みIDの選択のみとし、入力文字列から暗黙に作らない。（`IR-DATA-001-1`、`IR-DATA-001-2`、`IR-DATA-008`、`IR-EDIT-005`）
**金額・列挙値**

- 支払周期は`MONTHLY`/`ANNUAL`、通貨は`JPY`/`USD`、状態は`ACTIVE`/`INACTIVE`だけを保存する。
- JPY入力はASCII数字の整数で0〜100,000,000円、USD入力はASCII数字の整数部と任意の小数第1〜2位で0〜1,000,000.00ドル。
- `.5`、`12.`、3桁以上の小数、カンマ、全角数字、負数、JPY小数は拒否する。
- USDからJPYへ切り替えて値が不正になった場合も入力を残して保存を止め、丸めない。
- 検証後はJPY円、USDセントの符号付き64bit整数へ変換する。（`IR-DATA-001-3`、`IR-EDIT-004-1`、`IR-NFR-004`）
**件数上限**

- サブスクリプション1,000件、カテゴリ100件の上限は新規追加直前に再検査する。
- ローカル専用状態では件数検査と追加を同じ保存単位で実施する。
- 上限到達時も変更・削除を可能にし、削除後は追加を再有効化する。
- 共有状態ではServerの`LIMIT_EXCEEDED`も最終判定として扱う。（`SHR-LIMIT-001`〜`SHR-LIMIT-004`）
**IDとカテゴリ操作**

- 新規項目のIDは小文字の標準UUID、カテゴリ未選択は`null`とする。
- カテゴリ作成画面から戻る際は保存成功時だけ新IDを元フォームへ返す。
- 読込失敗で既存カテゴリIDを解決できない場合、そのIDを勝手に`null`へ変えず保存を止めて再試行を示す。
- カテゴリ削除時は参照中のサブスクリプションのカテゴリIDを同じ保存単位で`null`へ変更し、本体は残す。（`IR-EDIT-003`、`IR-EDIT-006`、`IR-CAT-005`）
**カテゴリ色とプリセット**

- カテゴリ色は要件の標準16色だけを単一選択させる。
- ローカル入力と共有snapshotの受信値は、英字の大小を区別せず標準16色と照合し、合致した色を大文字の`#RRGGBB`へ正規化して保存する。
- 形式が正しくても標準16色にない色は拒否する。
- プリセット由来のカテゴリ文字列はカテゴリマスターへ追加せず、既存名称との完全一致時のみIDに変換する。（`IR-DATA-006`、`IR-CAT-006`、`IR-CAT-007`）
**保存操作**

- 登録・編集は不正値または未変更の保存を無効にし、処理中の二重送信を防ぐ。削除前には対象と不可逆性を確認する。共有状態の変更をServer成功前に端末へ確定しない。（`IR-EDIT-011`、`IR-LIST-013`、`SHR-SYNC-003`〜`SHR-SYNC-005`）

## 3. 検索・表示・集計

**検索・絞込み**

- 一覧はサービス名の大文字・小文字を区別しない部分一致を使う。
- カテゴリIDの複数指定はOR、検索語と無効表示条件とはANDで結ぶ。
- 未選択はカテゴリ条件なし、「カテゴリなし」は`null` IDを表す。
- 候補は「すべて」→カテゴリ名昇順→「カテゴリなし」。
- カテゴリ名・色変更はIDを維持して反映し、削除されたIDだけ絞込みから外す。
- プリセット検索はサービス名、プラン名、カテゴリ文字列を対象とし、検索語とカテゴリ条件を併用する。（`IR-LIST-008`〜`IR-LIST-019`、`IR-PRESET-001`、`IR-PRESET-002`）

**換算・丸め**

- 換算レートは1USDあたりの円整数で初期160、保存可能範囲は1〜`Int64.max`。
- 金額×レート、周期換算、最大1,000件の集計には、許容最大値でも正確な整数を保持できる十進整数演算を使用し、64bit積へ収めようとして値を失わない。
- 浮動小数点を使わず、割算の商と余りから切上げを判定する。
- 円換算後費用はJPYなら元の円整数、USDなら`ceil(セント整数 × 換算レート ÷ 100)`。
- その後、月額登録の年額は12倍、年額登録の月額は`ceil(円換算後費用 ÷ 12)`とする。
- 各項目で丸めてから有効データだけを集計する。
- 十進演算の容量不足や不正データがあれば部分値を出さず、サマリー全体を再試行可能なエラーにする。（`IR-SUM-001`〜`IR-SUM-005-1`、`IR-NFR-013`）

**表示・順位**

- 総額が1,000,000,000,000円を超えた表示には上限超過を示すが、順位・構成比は上限適用前の整数値を使う。
- 初期階層はカテゴリID別、次階層は登録ID別であり、サービス名が同じでも合算しない。
- 小計降順、同額は表示名の大小文字を区別しない昇順、さらに同名はID順とする。
- 正の小計上位7項目を個別スライスに、8位以下を「その他」に集約する。
- 0円項目も一覧では個別に残す。
- 期間変更時は総額、順位、スライスを一括再計算し、「その他」選択は変更後の8位以下へ追従する。（`IR-SUM-006-1`、`IR-SUM-009`〜`IR-SUM-023`）

## 4. プリセット取得・選択

**同期と版管理**

- 起動時はプロセス内で単一のプリセット同期を実行する。
- 端末現地日付の最終確認日が当日なら省略し、それ以外は認証済みの`GET /v1/preset-version`を呼ぶ。
- 取得版が保存版以下なら更新不要の確認成功とする。
- 新しい版または保存版なしでは`GET /v1/presets`を呼び、全DTOと本体版を検証する。
- 本体版が先行確認版より古い場合は保存せず失敗、本体版が同値以上なら全件と本体版を一括洗い替え保存する。
- 確認成功・保存成功の**時点**の現地日付を最終確認日へ保存する。
- 失敗時は日付と旧プリセットを維持し、アプリ利用を継続してユーザーへ通知する。
- 起動中の自動リトライはせず、同日でも次回起動に再試行する。
- 最終確認日だけ保存に失敗した場合は保存済みの本体・版を維持し、通知せず安全なデバッグ記録に留める。（`IR-SYNC-001`〜`IR-SYNC-011`）

**価格とフォーム反映**

- 公開プリセットAPIの価格は共有DTOと形式が異なる。
- JPYはJSON整数、USDはドル単位の小数第2位までのJSON数値を十進文字列として解析し、USDを厳密に100倍してセント整数へ変換する。
- `Double`を経由せず、小数第3位、指数表記、通貨別上限超過を拒否する。
- 1件でも不正なら今回の全件を適用しない。
- プリセットのカテゴリ文字列は登録カテゴリと独立に保存する。
- 選択時は月額・年額の両方があれば周期を選ばせ、名称を`サービス名（プラン名）`（プラン名が空ならサービス名）として最大100 code pointへ切り詰めてフォームへ反映する。
- カテゴリ文字列は完全一致時だけ既存IDを選択し、保存前に編集可能とする。（`IR-PRESET-003`〜`IR-PRESET-008`、`IR-NFR-004`）

## 5. 認証・通信・端末保存

**認証**

- 初回起動時にFirebase匿名認証を行い、SDKから得たIDトークンを毎回のAPI要求の`Authorization: Bearer <token>`に設定する。
- 401を受けた場合はSDKへトークンの強制更新を1回だけ依頼し、同じ要求を再送する。
- 再度401なら共有データも登録データも消さず認証失敗を表示する。
- Firebase匿名UIDが失われ新UIDになった場合、旧UIDの権限を関連付けたり復旧したりしない。
- UIDの再インストール後の存続はSDK・OS状態に依存するものとして扱う。（`IR-NFR-008`、`SHR-IDENTITY-001`〜`SHR-IDENTITY-003`）

**通信**

- APIのベースURL、Firebase構成、規約・ポリシーURL、Universal LinksのAssociated Domainsはstagingとproductionで分離する。
- API URLは認証情報・query・fragmentを含まない絶対HTTPS URLとし、環境の招待hostと一致させる。
- APIはURLSessionで呼び、共有要求にはJSON bodyの`Content-Type: application/json`、必要な操作には`X-Mutation-Id`、共有所属中は失効判定用の保存済みworkspace IDを`X-Workspace-Id`へ設定する。
- このhintは認可に使われない。
- 非2xxがCloudflare生成HTMLなどでJSONエラー形式を満たさない場合も、本文を表示・ログ保存せず汎用失敗に分類する。
- プリセットAPIには登録データ、設定、検索語を送らない。（`IR-NFR-001`〜`IR-NFR-003`、`SHR-NFR-001`、`SHR-NFR-002`）

**端末保存**

- 端末保存は、サブスクリプション、カテゴリ、プリセットとその版、共有メタデータ・完全スナップショット、再送操作、換算レート、最終プリセット確認日、共有同意版・端末時刻を同じCore Dataストアで管理する。
- これによりアプリ管理ファイルのバックアップ除外漏れを避ける。
- プリセット洗い替えは登録データを変更せず、共有スナップショットの適用・共有失効は換算レート、プリセット、同期確認日を変更しない。
- 初回と明示的な共有失効後の初期化時だけ16カテゴリを投入する。
- 利用者の登録データまたはカテゴリ変更があることを判定できる永続フラグを保持し、再インストール後に同じUIDで共有所属を見つけたときの置換確認に用いる。
- 初期カテゴリ16件だけの状態は利用者の作成・変更データとみなさない。（`IR-DATA-004`、`IR-DATA-005`、`IR-DATA-007`、`SHR-IDENTITY-004`、`SHR-IDENTITY-005`）

**バックアップと機密情報**

- SQLite本体、WAL・SHMを含むアプリ管理の永続ファイルには[Appleの`isExcludedFromBackupKey`](https://developer.apple.com/documentation/foundation/urlresourcekey/isexcludedfrombackupkey)を用いてOSバックアップ除外を指定し、ファイル作成・置換後に再確認する。
- アプリ独自のバックアップ・エクスポート・インポート・永続ログは設けない。
- バックアップから復元された可能性のある共有キャッシュを現在の認証UIDだけで正当化せず、Serverの所属と本人membershipを再検証する。
- 共有APIへ送る再送本文には登録内容が含まれるため端末内の必要最小限の操作行だけに保持し、成功・明示中止・失効時に除去する。
- IDトークン、招待token、UID、登録内容、APIエラー本文をログへ記録しない。（`IR-NFR-009`、`SHR-NFR-012`、`SHR-NFR-013`）

## 6. 共有状態と完全スナップショット

**正本とオフライン動作**

- ローカル専用状態では端末保存を正本とし、明示的な共有開始または招待参加前に登録内容を送らない。
- 共有状態ではServerのACTIVE workspaceを正本とし、端末内には最後に**全件を検証・保存できた**スナップショットだけを表示する。
- 共有中のオフライン操作は閲覧に限定し、新規・変更・削除を先行確定しない。（`SHR-START-002`、`SHR-SYNC-001`〜`SHR-SYNC-005`）

**状態遷移**

- 端末状態は`LOCAL_ONLY`、`STARTING`、`JOINING`、`SHARED_OWNER`、`SHARED_MEMBER`、`LEAVING`、`DELETING`、`REVOCATION_PENDING`を区別する。
- `STARTING`と`JOINING`ではServer成功およびローカル完全保存まで既存のローカル専用データを正本として維持する。
- `LEAVING`、`DELETING`の送信結果が不明なときも結果を推測して初期化しない。
- 複数の状態変更mutationを同時に走らせず、処理中は重複操作を止める。（`SHR-START-006`、`SHR-JOIN-004`、`SHR-JOIN-005`、`SHR-LEAVE-004`、`SHR-DELETE-006`）

**受信と不可分保存**

- `GET /v1/sharing/workspace`、activate、招待acceptの成功応答は`{ snapshot, selfMembership }`で受ける。

保存前に、応答全体を次の単位で検証する。

- **識別子と版**：workspace・member・カテゴリ・登録のIDが小文字の標準UUIDで、各集合内に重複がないこと。workspaceと各項目のrevisionが1〜9,007,199,254,740,991であること。
- **参加者**：1〜3人でOWNERがちょうど1人いること。`selfMembership`のIDとroleが、`snapshot.members`の1人に正確に一致すること。参加者ラベルは1〜30 Unicode code pointで、前後空白・制御文字を含まないこと。
- **カテゴリ**：100件以下で、IDと名前に重複がないこと。名前は1〜100 Unicode code pointで、前後空白・制御文字を含まないこと。色は英字の大小を区別せず標準16色と照合し、合致した色を大文字へ正規化する。
- **登録**：1,000件以下で、サービス名は1〜100 Unicode code point、前後空白・制御文字なし。周期・通貨・状態はAPIの列挙値に一致し、金額は0〜100,000,000最小通貨単位の整数であること。`categoryId`はNULLか、このsnapshot内にあるカテゴリIDであること。
- **時刻と整合**：各項目の作成・更新時刻がAPIの範囲内で、作成時刻が更新時刻を超えないこと。異なる世代の配列を混ぜないこと。

いずれかが不正ならsnapshot全体を適用せず、旧データを維持して同期エラーを示す。項目だけを捨てたり、対象外のカテゴリ色を別色へ置き換えたりしない。

**適用と失敗時**

- 全検証に成功したら、単一SQLite persistent storeへ直結したprivate contextで保存する。
- カテゴリ・登録・参加者の全件、本人membership、workspace revision、同期時刻、該当する再送操作の完了を1回の`save()`で確定する。
- 保存に失敗したら`rollback()`し、旧状態を維持する。成功後だけmain/UIへ新しい完全世代を反映する。
- 古いrevisionで新しい完全保存状態を上書きしない。登録・カテゴリ一覧は同じ保存世代を参照する。（`SHR-REFRESH-003`、`SHR-REFRESH-004`、`SHR-CLIENT-027`）

**共有メタデータ**

- 共有メタデータにはworkspace ID、本人membership ID、role、workspace revision、最後の完全同期時刻、全memberのID・role・label、項目別revisionを保存する。
- 端末のrole・labelは表示用で、操作の実際の権限はServerが認証済みUIDから判定する。
- 共有DTOに換算レート、プリセット、端末設定は含めない。
- カテゴリ・サブスクリプションIDは同じUUIDを端末とServerで使用し、Server発行のworkspace/member IDを端末側で生成しない。（`SHR-SCOPE-001`〜`SHR-SCOPE-003`、`SHR-AUTH-001`〜`SHR-AUTH-007`）

## 7. 共有開始・招待・参加

### 7.1 共有開始

**同意と事前検証**

- 「共有を開始」確定前に送信対象、全員が共同編集できること、規約・ポリシーへのリンクを示し、`sharing-consent-v1`の明示同意を得る。
- 同意版と端末時刻を保存し、データの扱いが実質的に変われば次の共有操作前に新しい版への再同意を求める。
- 件数上限と全共有DTOのAPI適合性を事前検証し、1件でも不適合なら開始しない。
- 一部だけのuploadや金額の丸めは行わない。（`SHR-START-001`〜`SHR-START-005`、`SHR-CLIENT-003`）

**送信データと順序**

- 開始確定時のカテゴリ・登録全件を不変の送信用スナップショットとして固定し、処理中のローカル編集を止める。
- category ID昇順、subscription ID昇順、キー順固定、空白なしUTF-8 JSONの`{"categories":[...],"subscriptions":[...]}`をSHA-256化して`sha256:<小文字hex>`を得る。
- カテゴリキーは`id,name,color`、登録キーは`id,serviceName,billingCycle,amount,currency,categoryId,status`。
- JSON文字列escape、整数表記はServerのECMAScript互換正規形に合わせる。
- checksumは欠落検出用であり競合判定には使わない。
- 100件以下・256 KiB以下のchunkに分け、categoryを全件送ってからsubscriptionを送り、`POST /v1/sharing/workspaces`→`PUT .../categories/{chunkIndex}`→`PUT .../subscriptions/{chunkIndex}`→`POST .../activate`の順に実行する。
- chunkIndexは0〜1000。
- activateの応答を完全適用して初めてOWNER共有状態へ移る。（`SHR-START-005`〜`SHR-START-007`、`SHR-LIMIT-005`、`SHR-LIMIT-006`）

**再送と回復**

- 開始要求と各chunk、activateのmutation ID、固定本文、件数、checksum、Server発行workspace/upload ID、期限、進捗を再送操作行に保存する。
- 応答喪失時は**同じ**mutation ID・本文で再送し、別workspaceを作らない。
- 初回要求の応答を失った場合も同一IDで再送する。
- 再起動後は操作行から再開し、activate済みか不明なら所属照会で確認する。
- 期限切れ・`UPLOAD_INCOMPLETE`ではACTIVE所属を照会し、確認できなければ元ローカルデータを維持して安全に中止・再開始できる状態を示す。（`SHR-START-006`、`SHR-START-007`、`SHR-NFR-010`）

### 7.2 招待発行とUniversal Links

**招待発行**

- OWNERだけが1〜30 code pointの参加者ラベルで`POST /v1/sharing/invitations`を呼ぶ。
- 発行時と受諾時の3人上限はServerが再検査する。
- 発行には`X-Mutation-Id`のreceipt再送契約がなく、応答喪失時に自動再発行しない。
- 結果のURLと有効期限は発行シート内だけに保持し、コピーとQR表示を提供する。
- QRは受信URLから端末上で生成し、読取機能やカメラ権限は追加しない。
- 平文tokenを端末永続領域・ログへ保存しない。
- 受信・発行URLはいずれも環境別の`https://ssm.wackwack.net/invite/{token}`または`https://ssm-stg.wackwack.net/invite/{token}`のscheme、host、path、43〜128文字のbase64url tokenを検証する。（`SHR-INV-001`〜`SHR-INV-008`、`SHR-CLIENT-010`、`SHR-CLIENT-022`）

**Universal Links**

- アプリには環境に対応するAssociated Domainsの`applinks:<host>`を設定する。
- [AppleのAssociated Domains資料](https://developer.apple.com/documentation/xcode/supporting-associated-domains)に従い、stagingとproductionそれぞれのhostでHTTPS・リダイレクトなしの`/.well-known/apple-app-site-association`を配信する。両環境は共通Bundle IDを使うためAASA内容は共通とし、Debugはstaging host、Releaseはproduction hostだけをAssociated Domains entitlementへ設定する。
- AASAのApplication Identifier PrefixはApple Developer Team ID `MM4G8YRVBB`、Bundle IDは`com.simplesubscriptionmanager`とする。公開前にDeveloper portal上のApp ID prefixと署名profileのAssociated Domains capabilityを照合する。prefixがTeam IDと異なる場合はAASAを実際のApp IDに合わせる。
- 現行Server資料にある`assetlinks.json`はiOSのドメイン検証を代替しない。
- 実機でリンクからアプリへ渡ること、未インストール時に同じURLのWeb案内が表示されることを確認する。
- 受領URLは[AppleのUniversal Links資料](https://developer.apple.com/documentation/xcode/supporting-universal-links-in-your-app)が求めるとおり検証後にtokenをメモリへ移し、URL全文を診断状態へ残さない。
- Deferred Deep Linkは設けない。（`SHR-INV-010`〜`SHR-INV-012`、`SHR-NFR-005`）

### 7.3 招待参加と起動時の所属復元

**招待参加**

- 招待URLを開いただけでは参加しない。
- 未所属の匿名UIDで`GET /v1/sharing/invitations/{token}`を呼んでラベルと参加可能性を確認し、共有受入画面へ表示する。
- ローカルデータの有無にかかわらず、置換対象を受入画面の招待欄外下部へ警告色で表示する。
- 「共有に参加」の明示操作後、追加の確認ダイアログを挟まずに`POST .../{token}/accept`へmutation IDを付け、成功した完全スナップショットを検証・不可分保存して初めてMEMBERへ移る。
- 失敗や保存失敗では元ローカルデータを維持し、自動マージしない。
- accept成功・端末保存失敗の場合はServer所属を照会して適用を再開する。
- 招待tokenは再送に必要な間だけメモリに置き、再起動後に未所属ならユーザーへURLを開き直すよう案内する。（`SHR-INV-009`、`SHR-JOIN-001`〜`SHR-JOIN-007`）

**起動時の所属復元**

- 端末に共有状態がない起動時も、現在の匿名UIDで`GET /v1/sharing/workspace`を実行する。
- 所属が確認されれば本人membershipを含む完全応答を検証する。
- 利用者のローカル作成・変更データがなければ共有状態へ適用する。
- あれば置換の影響を説明し、承認までは既存データを維持する。
- 拒否後も勝手に共有へ移さず、次の起動または明示操作で再確認できる。
- `404 NOT_FOUND`、401、通信・保存失敗はローカルデータの消去根拠にしない。
- UIDを失った場合の旧権限回復は提供しない。（`SHR-IDENTITY-004`〜`SHR-IDENTITY-006`）

## 8. 同期・CRUD・競合・再送

**更新タイミング**

- 起動時、5分以上バックグラウンドにいた後の復帰、手動更新、共有CRUD成功後に`GET /v1/sharing/workspace`を要求する。
- 同期実行はプロセス内で一つに集約し、進行中の呼出しは同じ結果を待つ。
- 自動同期は直近成功から30秒以内なら省略し、手動更新は必ず実行する。
- 短いタブ切替だけでは再取得しない。
- iOSのサブスクリプション一覧、サマリー、共有画面では、共有状態に限ってプルトゥリフレッシュとタイトル右端の更新ボタンを表示する。両操作は同じ手動同期要求を発行し、進行中の要求があればその結果を待つ。登録0件の一覧・サマリーでもプルトゥリフレッシュを利用可能にする。ローカル専用状態では両操作を提供しない。
- 手動更新中は更新ボタンを進行表示へ切り替える。成功時は成功通知を表示せず、保存済みsnapshotから各画面を再描画する。失敗時は直前の完全snapshotを維持して再試行可能なエラーを表示する。
- snapshot取得中に共有解除または全共有削除が完了した場合は、取得開始時のworkspaceが端末内で引き続き有効か保存直前に再確認する。一致しない場合は取得結果を適用せず、解除後のローカル専用状態を維持する。
- ネットワーク状態はオフライン操作抑止の補助とし、成功判定はAPI応答で行う。（`SHR-REFRESH-001`〜`SHR-REFRESH-005`、`SHR-CLIENT-001`、`SHR-CLIENT-002`）

**CRUDと再送**

- 共有カテゴリ・登録のPOST/PATCH/DELETEは、送信前に操作種別、対象ID、mutation ID、検証済み固定本文、編集開始時の`expectedRevision`を再送操作行へ保存する。
- 成功応答のrevisionを検証し、完全スナップショットを再取得・保存するまで表示の正本をServer成功前の値から先行変更しない。
- 結果不明では同一ID・本文・revisionを24時間以内に再送する。
- 24時間経過後のreceipt消失を前提に、無条件で新しいmutationとして再送せず所属・項目の状態を照会し、ユーザーへ再確認を求める。
- `IDEMPOTENCY_KEY_REUSED`は実装不備として止める。（`SHR-SYNC-010`、`SHR-NFR-010`、`SHR-NFR-013`）
- 旧iOS版が保存した共有項目の新規作成操作には必須の`id`が本文にない場合がある。この形式はServerの入力検証でmutation receipt作成前に拒否される。再開時は同じworkspaceの完全snapshotを確認し、対象IDが存在しない場合に限り、保存済み対象IDを本文へ追加して新しいmutation IDと一緒に不可分保存してから送信する。対象IDが既に存在する場合は自動再送せず競合として止める。その他の再送操作は本文・mutation IDを変更しない。

**競合**

- PATCH/DELETEの競合判定は項目revisionで行う。
- `ITEM_CONFLICT`では入力を保持して完全snapshotを取得し、「このサブスクリプションは更新されています」を示す。
- 存在する最新版をユーザーが確認した後にフォームへ反映し、再編集する。
- 削除済みなら保存せず一覧へ戻して同期する。
- カテゴリ競合でも同じ手順でカテゴリの最新版を扱う。
- 別項目の更新によるworkspace revision増加だけでは個別項目を拒否しない。
- カテゴリ削除はServerが参照解除と関連項目revision更新を同一transactionで行うため、成功後は完全snapshotを再取得する。
- 強制上書き、差分比較、オフライン後送信は提供しない。（`SHR-SYNC-006`〜`SHR-SYNC-009`、`SHR-CLIENT-006`、`SHR-CLIENT-018`）

**エラー分類**

- 401はトークン更新後の一回再送、403/404は操作中止と状態確認、`WORKSPACE_FULL`は定員表示、`DUPLICATE_CATEGORY_NAME`は入力保持、`LIMIT_EXCEEDED`は追加中止と再同期、`WORKSPACE_CONFLICT`は最新取得と確認のやり直し、`INVALID_SNAPSHOT`は自動反復を止め運営調査対象とする。
- 429、503、通信切断、timeoutは既存データを維持して次の明示操作またはライフサイクル契機で再試行する。
- 未知code・非JSONエラーも安全側に倒してデータを維持する。
- 401や一時エラーだけで端末初期化しない。（`SHR-NFR-010`、`SHR-NFR-013`、`SHR-LEAVE-006`）

## 9. メンバー管理・解除・全共有削除

**メンバー管理と退出**

- OWNERは自身を含むmember labelを`PATCH /v1/sharing/members/{membershipId}`で変更し、MEMBERを`DELETE`で削除できる。
- member labelの更新本文、対象membership ID、mutation IDを送信前に再送操作行へ保存する。MEMBER削除は本文なしで対象membership IDとmutation IDを保存する。
- 応答が不明なら同じmutation IDと本文で再送し、成功後にworkspace snapshotを完全検証・保存してから再送操作行を削除する。ローカルのmember表示を先行変更しない。
- member操作はOWNERだけが開始できる。実際の認可はServerがFirebase UIDとworkspace roleから判定する。
- MEMBERは`POST /v1/sharing/leave`で自身だけ退出する。
- member削除はServer成功時点で対象UIDのアクセスが失効し、対象端末は次のオンライン確認で`SHARING_REVOKED`を受けて初期化する。
- オフライン端末の即時消去は保証しない。
- 退出要求の結果不明では元データを残し同じmutation IDで再送し、Server成功後だけ共有対象を初期化する。（`SHR-LEAVE-001`〜`SHR-LEAVE-011`）

**失効**

- 共有失効・ワークスペース削除をServerから明示的に確認したMEMBER端末は、未保存編集を破棄することを通知し、登録・カテゴリ・共有メタデータ・再送操作を同一保存単位で削除して初期カテゴリ16件を戻す。
- 換算レートとプリセット、確認日は残す。
- `X-Workspace-Id`なしや不正hintによる`404 NOT_FOUND`では初期化しない。
- バックアップ復元やUID不一致でも、明示失効または本人の解除成功が確認できるまで勝手に消さない。（`SHR-LEAVE-005`〜`SHR-LEAVE-009`）

**全共有削除**

- OWNERの「すべての共有を削除」は、最新snapshotを取得・完全保存してから参加者数と影響を示し、確認欄の「削除」完全一致で`DELETE /v1/sharing/workspace`を送る。
- 本文は`expectedWorkspaceRevision`だけ。
- `WORKSPACE_CONFLICT`なら最新取得から確認をやり直す。
- 削除要求のmutation ID、workspace ID、expected revisionを送信前に保存し、結果不明では同じ要求を再送する。
- 削除成功時は端末の登録・カテゴリを維持して共有revision・membership・再送情報だけを除去し、保持したデータをローカル変更ありとして記録してローカル専用状態へ移る。
- 削除中の同一workspaceに対する明示的な`WORKSPACE_DELETED`は削除成功の回復として扱うが、通常同期の`WORKSPACE_DELETED`は失効初期化する。（`SHR-DELETE-001`〜`SHR-DELETE-008`、`SHR-CLIENT-024`）

## 10. API契約の照合と採用方針

**金額とカテゴリ色**

- 共有`SubscriptionInput`・`SubscriptionUpdate`・`SubscriptionItem`の`amount`上限は通貨共通で100,000,000最小通貨単位。[D1 schema](https://github.com/quotto/ssm-server/blob/main/migrations/0001_initial_schema.sql)も同じ範囲を要求する。
- iOSの入力・保存・共有送信・snapshot受信も同じ範囲を検証する。上限はJPYで100,000,000円、USDで1,000,000.00ドル。（`IR-DATA-001-3`）
- Serverは任意の`#RRGGBB`を許す。iOSはAndroidと同じ標準16色を大小文字を区別せず検証し、合致した色を大文字で保存する。
- 対象外の色を含むsnapshotは部分適用や代替色への置換をせず、旧データを維持して同期エラーを示す。Server側の許容範囲が広いことは既知の契約差とする。

**招待URLと応答**

- [Server Static Assets原本](https://github.com/quotto/ssm-server/tree/main/static)はAndroid用`assetlinks.json`とiOS用AASAを配信する。AASAでは`/invite/*`だけを対象にする。
- 同じ招待URLをUniversal Linksで開くには、各hostのAASAとアプリの環境別Associated Domainsが一致する必要がある。Server配備と実機E2E確認をリリース条件とする。
- `POST /invitations`には`X-Mutation-Id`がなく、平文tokenを再現できない。応答不明時は自動再発行しない。旧招待は24時間で失効し、ユーザーの明示操作で新規発行する。
- activate・GET・acceptの応答は`{ snapshot, selfMembership }`。本人情報をsnapshot内memberと照合し、不可分保存する。要求者roleをsnapshot直下から読まない。
- Server API文書内のAndroid向け日本語文面は通信契約に含めない。path、schema、status、headerは共通契約を使用し、iOS固有の文面・リンク検証は本書に従う。

- 本書で参照したpath、必須ヘッダー、主要DTO、成功status、revision・mutation契約はAPI仕様書とOpenAPIで照合した。
- 金額上限とAASA原本の有無は上記Server実装でも確認した。
- 全schema・処理実装とstaging応答の網羅的な一致までは確認していない。
- 公開前には再照合し、共有色の対象内・対象外と大小文字の受信試験、Universal LinksのServer設定・実機試験を完了する。

## 11. 検証と要件対応

| 対象 | 確認内容 | 主な要件 |
| --- | --- | --- |
| 入力・保存 | 金額構文、100文字、色16種、重複、上限、カテゴリ参照解除、保存失敗時の旧状態 | `IR-DATA-*`、`IR-EDIT-*`、`IR-CAT-*` |
| 検索・集計 | 複合絞込み、JPY/USD切上げ、0円、上位7件、「その他」、64bit超過、構成比 | `IR-LIST-*`、`IR-SUM-*`、`IR-NFR-013` |
| プリセット | 版の大小、部分失敗、USD十進解析、保存後の確認日失敗、オフライン旧版利用 | `IR-PRESET-*`、`IR-SYNC-*` |
| 共有開始・参加 | 全件checksumとchunk、応答喪失再送、途中終了、ローカル置換確認、同UID復元 | `SHR-START-*`、`SHR-JOIN-*`、`SHR-IDENTITY-*` |
| 共有更新・失効 | 項目競合、標準16色・小文字表記・対象外色を含むsnapshotの検証と原子的適用、401/404/410差、解除、OWNER削除回復 | `SHR-SYNC-*`、`SHR-REFRESH-*`、`SHR-LEAVE-*`、`SHR-DELETE-*` |
| 環境・UI | staging/production分離、Universal Links実機、VoiceOver、Dynamic Type、iPhone・iPadOS互換 | `IR-NFR-006`、`IR-NFR-010`、`SHR-INV-011`、`SHR-INV-012` |

- ビルドとテストでは、同じmutation ID・本文による再送、アプリ再起動、端末保存途中失敗、完全snapshot検証失敗、招待の一回限り利用、オフライン時の閲覧を確認する。
- Universal Linksは実機で検証し、Simulatorだけの結果で代替しない。
