# App Privacy 回答ドラフト（App Store Connect）

PulseCue（1.1 アップデート）の App Store Connect「App のプライバシー」質問への回答ドラフト。**リポジトリ実測**を基にするが、リポジトリ調査は全ランタイム/組織的挙動の証明ではない。法的コンプライアンスの主張はしない。

- 再監査日: 2026-10-22 / **2026-12-16**（`main` `f8f4571`、#317。クラウド同期と公開制御を反映）
- 前提: 1.1 は **PulseCue アカウント（server-backed）込み**で出す。`PulseCueAPIBaseURL` / `GIDServerClientID` を本番値にした build を提出する。
- `PrivacyInfo.xcprivacy` の `NSPrivacyCollectedDataTypes` に Email Address / User ID / Other Data Types（端末名）を宣言済み（本書 §3 と整合）。OpenFoodFacts 照会は §6 のとおり Search History（紐付けあり・トラッキングなし・App の機能）として宣言済み。

判定: **RV**=リポジトリ検証済み / **手動**=App Store Connect で人手回答 / **要確認**=ユーザー確認要 / **不収集**=意図的に収集しない / **ローカル**=端末内のみ。

> 旧版（2026-07-29）の「収集なし（Data Not Collected）」「サーバアカウントなし」は**現在は誤り**。アカウント API が設定された build ではサーバにアカウントを作る。

---

## 1. サマリー（現状の実挙動）

- トラッキング: **なし**（`NSPrivacyTracking = false`・IDFA/ATT なし）。**RV**
- 解析 / 広告 / クラッシュ収集 SDK: **なし**。第三者 SDK は GoogleSignIn 7.1.0（+ AppAuth / GTMAppAuth / GTMSessionFetcher）のみ。**RV**（`Package.resolved`）
- PulseCue API へ送るもの（サインイン時のみ）: Apple identity token / authorization code / nonce、または Google ID token、端末名（`UIDevice.current.name`）。サーバはここからプロバイダ subject・メールアドレス（取得できる場合）・PulseCue user ID・セッション（`sessions.device_name` に端末名）を保存する。**RV**（`Pulse Cue/App/Pulse_CueApp.swift`, `Pulse Cue/Auth/ServerAccountStore.swift`, `server/src/api/routes/authApple.ts` / `authGoogle.ts`, `server/src/api/db/sessions.ts`, `server/migrations/0001_user_auth_foundation.sql`）
- ワークアウト / ルーティン: iOS client はクラウド同期（`/v1/sync/workouts`・`/v1/sync/routines`）を実装済み。ただし `WorkoutSyncAvailability.generallyReleased = false` の間、**App Store 版は同期の UI も通信もない**（DEBUG と TestFlight / Xcode install だけ）。**RV**（`Pulse Cue/Sync/WorkoutSyncCoordinator.swift`）。App Store の回答は App Store 版の挙動で決まるため、同期を提供するまでは下表のとおり「フィットネス: 収集しない」。
- 身体 / 食事 / 睡眠ログ: **端末内 SwiftData のみ**（同期対象外）。**RV**
- AI コーチ・トレーニングプラン提案: **端末内の計算のみ**。外部 AI API へは送らない（shipping 経路は mock provider）。**RV**（`AICoachView.swift`、`AITrainingPlanProviderFactory.swift`）
- HealthKit: 体重・睡眠の**読み取りのみ**（入力補助）。端末外へ送らない。**RV**（`HealthKitClient.swift`）

## 2. 端末外へ出るデータ

| 通信 | 内容 | 個人紐付け | 目的 |
|---|---|---|---|
| PulseCue API（サインイン/`/v1/me`/ログアウト/削除） | プロバイダ token（サーバで検証）、端末名、セッショントークン | あり（PulseCue user ID） | アカウント・認証 |
| Sign in with Apple / Google | 各社の認証フロー | 各社 | 認証 |
| OpenFoodFacts 照会 | バーコード値（URL path）、User-Agent `PulseCue/<バージョン> (kounishi.dev@gmail.com)`（開発者の公開連絡先。利用者の情報ではない）、`URLSession.shared` の標準ヘッダ（Accept-Language 等）、通信上必然の IP アドレス。アカウント ID / メール / PulseCue user ID / 位置情報は送らない | PulseCue 側では紐付けない | 食品情報の参照（公開API・キー不要）。保持の扱いは §6 |
| 近くのジム検索 | MapKit（Apple）経由。PulseCue サーバへは送らない | なし | ジム候補検索 |

## 3. App Privacy 質問への回答ドラフト

**「データを収集しますか？」→ はい。**

| データタイプ | 収集 | ユーザーに紐付け | トラッキング | 目的 |
|---|---|---|---|---|
| 連絡先情報 > メールアドレス | はい（Apple/Google が提供した場合。Apple の非公開リレーも含む） | はい | いいえ | App の機能 |
| 識別子 > ユーザ ID | はい（PulseCue user ID、プロバイダ subject） | はい | いいえ | App の機能 |
| その他のデータ > その他のデータタイプ | はい（端末名。サインイン時に送信し `sessions.device_name` に保存。アカウント削除で cascade 削除） | はい | いいえ | App の機能 |
| 識別子 > デバイス ID | いいえ（端末名は一意 ID ではない。下記注） | — | — | — |
| 名前 | いいえ（iOS は表示名をサーバへ送らない） | — | — | — |
| フィットネス / 健康 | いいえ（App Store 版は端末内のみ。同期は公開制御で提供しない） | — | — | — |
| 位置情報 | いいえ（MapKit 検索のみ・PulseCue へ送らない）※ | — | — | — |
| ユーザーコンテンツ | いいえ（端末内のみ） | — | — | — |
| 購入 / 金融 / 連絡先 / 閲覧履歴 | いいえ | — | — | — |
| 検索履歴 | いいえ（OpenFoodFacts へのバーコード照会は Apple の「収集」に当たらない。§6） | — | — | — |
| 使用状況データ / 診断 | PulseCue 自身は収集しない（独自の解析・クラッシュ収集なし）。OpenFoodFacts 照会も申告しない（§6） | — | — | — |

**端末名の分類根拠**: deployment target は iOS 17.0、`com.apple.developer.device-information.user-assigned-device-name` entitlement なし → `UIDevice.current.name` は "iPhone" 等の汎用名を返す（ユーザー名を含まない）。Apple 定義の Device ID（"advertising identifier, or other device-level ID"）にも Name にも当たらないが、サーバに保存されアカウントに紐付くため「その他のデータタイプ」（"Any other data types not mentioned"）として申告する。

※ 位置情報: MapKit（Apple のシステムフレームワーク）による検索のみで PulseCue サーバへ送らず、追加した第三者コードもないため「収集なし」と判断（**前提**）。

### 同期を一般提供するときの差分（`generallyReleased = true` の build）

| データタイプ | 収集 | ユーザーに紐付け | トラッキング | 目的 |
|---|---|---|---|---|
| フィットネス > フィットネス（トレーニング記録: 種目・回数・重量・時間など） | はい | はい | いいえ | App の機能 |
| ユーザーコンテンツ > その他のユーザーコンテンツ（ルーティン名・メモ） | はい | はい | いいえ | App の機能 |

同時に `PrivacyInfo.xcprivacy` に同じ項目を追加し、プライバシーポリシーに server 保存とアカウント削除による消去を書く。分類はこのドラフトの判断で、提出者が Apple の現行定義で確定する（**要確認**）。

## 4. アカウント削除（Guideline 5.1.1(v)）

- アプリ内で削除可能: 設定 → アカウント → 「アカウントを削除」→ `DELETE /v1/me`。**RV**（`ServerAccountSettingsSection.swift`）
- サーバ側: ユーザー行・identity・セッションを cascade 削除。Apple のトークン revoke は Cron で再試行（`202` = 削除受付済み・revoke 待ち）。**RV**（`server/src/api/auth/accountDeletionService.ts`）
- 削除後は端末内のアカウント関連ローカルデータを cleanup（`AccountLocalDataCleanup.swift`）。

## 5. 未検証・注意

- 本番 API に対するサインイン/削除の実機確認は**手動**（`testflight-checklist.md` の MANUAL GATE）。
- 本書はリポジトリ静的調査に基づき、組織的データ運用の証明ではない。プライバシーポリシー URL（本番）は提出前に用意すること（**手動**）。

## 6. OpenFoodFacts 照会（申告しない。2026-12-18 改訂）

公式資料の確認日: **2026-12-17**。
- Apple App Privacy Details: https://developer.apple.com/app-store/app-privacy-details/ （ページに更新日表示なし）
- Open Food Facts Privacy Policy: https://world.openfoodfacts.org/privacy （最新の更新記録「2026-06 update to add Donorbox and Mailjet」）
- Open Food Facts API docs: https://openfoodfacts.github.io/openfoodfacts-server/api/

### コードで確認した事実（`Pulse Cue/Services/OpenFoodFactsProductLookupService.swift`）
| 項目 | 結果 |
|---|---|
| 外部送信 | `GET https://world.openfoodfacts.org/api/v0/product/<barcode>.json?fields=product_name,nutriments,serving_size` のみ |
| バーコード | URL path に含めて送信する。端末側では保存しない（`MealEntry` にバーコード列はなく、`sourceRaw = barcode` という出所の種別だけを保存） |
| 検索文字列 | 送らない（OFF の search API は使わない） |
| ユーザー識別子 | 送らない（アカウント ID、メール、PulseCue user ID、端末 ID、cookie はいずれも送らない） |
| HTTP header | `User-Agent: PulseCue/<バージョン> (kounishi.dev@gmail.com)`（OFF 推奨の `AppName/Version (ContactEmail)` 形式。アドレスは開発者の公開連絡先） と `URLSession.shared` の標準ヘッダ（Accept-Language など） |
| IP アドレス | 通信上必ず相手に届く。PulseCue は受け取らず、保存もしない |
| PulseCue 側の保存と利用 | 応答の商品名と栄養値を、ユーザーが確認して保存した場合だけ端末内の食事記録に入れる。PulseCue のサーバーには送らない |

### 公式資料で確認した事実
- Apple の「collect」は、off-device へ送ったデータに、開発者または third-party partner がリアルタイム処理に必要な期間を超えてアクセスできることを指す。third-party partner は "analytics tools, advertising networks, third-party SDKs, or other external vendors whose code you've added to your app"。
- Apple: IP アドレスなどを "sent on a server call and not retained" の場合は申告不要。
- OFF: ログインしない訪問者の「IP, Log」を「Security, technical analyses, Popularity measurement」の目的で **3 年**保持する。第三者へ商用目的で提供しない。バーコードがログに残るかどうかは明記されていない。
- OFF の API docs は、`AppName/Version (ContactEmail)` 形式の User-Agent を求めている。読み取りは 15 req/min/IP まで。

### 判断（2026-12-18 改訂: 検索履歴は申告しない）
| データ | 判断 | 理由 |
|---|---|---|
| バーコード値 | **申告しない** | Apple の「収集」は、開発者か third-party partner がアクセスできる場合に限られる。third-party partner は "whose code you've added to your app" の事業者で、OFF の SDK やコードは入れていない（公開 API に HTTPS で問い合わせるだけ）。開発者は OFF のログにアクセスできず、PulseCue 側にもバーコードを保存しない |
| IP アドレス | 申告しない | PulseCue は受け取らず保存しない（"sent on a server call and not retained"） |
| User-Agent / 標準ヘッダ | 申告不要 | 開発者の連絡先とアプリのバージョンだけ |
| ユーザー識別子・検索文字列・位置情報 | 該当なし | 送信していない |

- OFF が IP とアクセスログを最長3年保持すること、そこにバーコードが含まれるかが不明なことは変わらない。ただし OFF は PulseCue の partner ではなく、独立した公開サービスとして自らのポリシーで扱うので、Apple の定義上の申告対象にはならない。利用者への説明は `site/privacy.html` §4 で行う。
- 公開中の 1.0（同じバーコード照会を含む）の申告もメール・ユーザ ID・その他の3項目で、検索履歴はない。今回の判断はこれと一致する。
- **残る解釈上の不確実性**: Apple の資料には「コードを追加していない外部の公開 API が、自分のポリシーでアクセスログを保持する場合」を直接扱った記述はない。上の判断は "you and/or your third-party partners" と "whose code you've added" の文言からの解釈で、2026-12-18 にユーザーが採用した。Apple の資料が改定されるか、審査で指摘されたら見直す。
- **同期を一般提供するとき**: フィットネス（トレーニング記録）とユーザーコンテンツ（ルーティン名・メモ）を改めて判定する（§3 の「同期を一般提供するときの差分」）。
- 以前（2026-12-18 午前）は保守側で「検索履歴」を申告する方針だったが、根拠のない申告を避ける方針により撤回した。`PrivacyInfo.xcprivacy` からも削除済み。

### OFF の利用条件と帰属表示（2026-12-18 確認: https://world.openfoodfacts.org/terms-of-use 、https://world.openfoodfacts.org/data 、API docs）
- 読み取り API は認証不要。User-Agent は `AppName/Version (ContactEmail)` → 対応済み。
- 製品の読み取りは 15 req/min/IP。アプリは 1 回の読み取りにつき 1 リクエストだけ送るので、範囲内。
- 利用目的の届出（フォーム）は任意（"not mandatory"）。**未提出**。出すかどうかはユーザーが決める。
- 帰属表示: ライセンス名と Open Food Facts へのリンクが必要。バーコード確認画面のフッターに「データ提供: Open Food Facts（Open Database License）」を、両方リンク付きで表示（`BarcodeProductReviewView.swift`）。
- 画像（CC BY-SA）は使っていない（取得するのは `product_name,nutriments,serving_size` だけ）。
