# App Store / TestFlight リリース準備状況

PulseCue v1.0（ローカルファースト＋任意の PulseCue アカウント）の提出準備監査。**リポジトリを唯一の正**として実測した結果をまとめる。過去レポート（`testflight-readiness-baseline.md` PR #110）を土台に、現時点の実測で更新した差分レポート。

- 監査日: 2026-07-29 / 再監査: 2026-10-22 / **再監査: 2026-12-16**（PR #328 merge 後の `main` `f8f4571`、#317）
- 再監査で、旧版の「実API/実認証なし」「Collected Data = []」「HealthKit 未統合」は**現在の実装と矛盾**していたため修正した。
- 本レポートは**虚偽のコンプライアンス主張をしない**。各項目は下記バケツで分類する。

判定バケツ: **検証済み**（リポジトリで実測）/ **未検証**（本環境で確認不可）/ **手動要**（App Store Connect等の人手作業）/ **外部ブロッカー**（Apple Developer Program / 外部設定）/ **意図的に保留**（このフェーズでは実装しない）/ **App Storeブロッカー** / **非ブロッキング follow-up**。

---

## 1. 総評

**以前の P0（API の placeholder と未 deploy）は解消済み。** `Pulse Cue/Info.plist` の `PulseCueAPIBaseURL`・`GIDServerClientID`・`GIDClientID` はいずれも実値（2026-12-16 に placeholder でないことだけを確認。値はここに書かない）。`pulsecue-api` は本番に deploy 済み（Worker `aa3483d0`。[sync-production-rollout.md](sync-production-rollout.md) の「現在の本番状態」）。

現在の構成（2026-12-16、コードで確認）:
- **端末内（SwiftData）**: 記録・ルーティン・履歴・体重/睡眠・食事・目標。ゲストで全機能を使える。
- **任意の PulseCue アカウント**: Apple / Google サインインで server 上にアカウントを作る。session・ログアウト・アプリ内のアカウント削除がある。app が呼ぶのは `v1/auth/apple`・`v1/auth/google`・`v1/me`・`v1/auth/logout`・`DELETE v1/me`。
- **クラウド同期（トレーニング記録・ルーティン）**: 実装済み（`v1/sync/workouts`・`v1/sync/routines`）。ただし `WorkoutSyncAvailability.generallyReleased = false` のため、**App Store 版では同期スイッチを出さず、同期もしない**（DEBUG と TestFlight / Xcode install だけ）。本番 server も `SYNC_PAUSED=true` と QA 限定 allowlist で止めている。食事・体重・睡眠は同期対象外。
- **AI**: AI コーチ・トレーニングプラン提案は**端末内の計算のみ**（mock provider。外部 AI API を呼ぶ経路は DEBUG / test の配線だけ）。
- **外部通信**: PulseCue API、Apple / Google の認証、OpenFoodFacts（バーコード照会）、MapKit（ジム検索）。解析・広告・クラッシュ収集 SDK はない。

**提出を止める条件**は §9 を見る。

## 2. アプリ識別情報（検証済み）

| 項目 | 値 | 根拠 |
|---|---|---|
| Display Name | `PulseCue` | `INFOPLIST_KEY_CFBundleDisplayName` |
| Bundle ID | `com.kounishiyuuki.pulsecue` | `PRODUCT_BUNDLE_IDENTIFIER` |
| Marketing Version | `1.0` | `MARKETING_VERSION` |
| Build | `1` | `CURRENT_PROJECT_VERSION` |
| Deployment Target | iOS 17.0 | `IPHONEOS_DEPLOYMENT_TARGET` |
| Device Family | iPhone のみ（`1`） | `TARGETED_DEVICE_FAMILY` |
| Orientation | Portrait のみ | `INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone` |
| Signing | Automatic / Team `58A7G4U27M` | `CODE_SIGN_STYLE` |
| App Icon | 1024 universal + Dark + Tinted | `Pulse Cue/Resources/Assets.xcassets/AppIcon.appiconset` |
| Launch | 生成ローンチスクリーン | `INFOPLIST_KEY_UILaunchScreen_Generation = YES` |

## 3. プライバシーマニフェスト（検証済み）

`Pulse Cue/PrivacyInfo.xcprivacy`:
- `NSPrivacyTracking = false`、`NSPrivacyTrackingDomains = []`
- `NSPrivacyCollectedDataTypes`: **Email Address / User ID / Other Data Types（端末名 → `sessions.device_name`）**（いずれも linked・tracking なし・App Functionality）。2026-10-22 に追加（アカウント作成・セッション作成でサーバに保存されるため）。OpenFoodFacts 照会の申告要否は未確定（`app-store-privacy-answers.md` §6 MANUAL GATE）。詳細は `app-store-privacy-answers.md`
- Required Reason API: **UserDefaults `CA92.1`**（`SettingsStore` / `RunnerPersistence` が UserDefaults を使用 → 宣言と実装が一致）

未使用機能の権限は**宣言しない**方針。追加の Required Reason API（file timestamp / system boot time / disk space / active keyboard）はアプリコードで使用が確認できないため未宣言（**検証済み: 該当なし**）。第三者SDK（Google/AppAuth/GTM）は各自の PrivacyInfo を同梱する。

## 4. パーミッション（Info.plist・検証済み）

| キー | 用途 | 実使用 |
|---|---|---|
| `NSCameraUsageDescription` | 食品バーコード読取 | ✅ `BarcodeScannerView` |
| `NSLocationWhenInUseUsageDescription` | 近くのジム検索 | ✅ ジム登録フロー |
| `NSHealthShareUsageDescription` | 体重・睡眠の入力補助（読み取りのみ） | ✅ `HealthKitClient`（`requestAuthorization(toShare: [], read:)`） |

- マイク / 写真 / 連絡先 / モーション / HealthKit 書き込みの権限文字列は**無し**（いずれも未使用のため正しい）。

## 5. Entitlements / Capabilities（検証済み）

`Pulse Cue/Pulse_Cue.entitlements`:
- **有効**: Sign in with Apple（`com.apple.developer.applesignin = [Default]`）→ `LoginView` / `AppleSignInButton` と一致。
- **有効**: HealthKit（`com.apple.developer.healthkit = true`）→ `HealthKitClient` と一致。
- **意図的に不在**: Push / iCloud・CloudKit / App Groups / Keychain sharing / Associated Domains / Background Modes（空だった `UIBackgroundModes` は削除済み）。
- **手動要（MANUAL GATE）**: App ID の Sign in with Apple / HealthKit capability と Distribution provisioning が entitlements と一致していること（Apple Developer Portal で確認）。

## 6. DEBUG / Release 分離（検証済み）

- QA/ビジュアル確認ルート（`GlassUIVisualQARoot`、Form Guide 3D デバッグルート）は `#if DEBUG` かつ launch 引数 `-pulsecue-debug-glass-ui-route` / `-pulsecue-ui-test-form-guide-3d` で駆動。Release では**コンパイル除外**。
- 本PRで **custom-machine UI fixture（`-pulsecue-ui-test-custom-machine-flow`）の挙動を `#if DEBUG` に限定**（従来は Release でも in-memory化・オンボスキップ・`UIテストジム` seed が引数で作動しえた／※launch引数は実機のインストール済みアプリにユーザーが注入できないため実ユーザー到達性はゼロだが、Release完全無効化＝多層防御）。
- Release バイナリ `strings` 実測: `pulsecue-debug-glass-ui-route` / `127.0.0.1:8787` / fake token / `UIテストジム` / `workers.dev` すべて **0件（不在）**。
- 通常起動は `SampleDataSeeder` のみ（QA seed は走らない）。

## 7. シークレット / エンドポイント監査（検証済み）

- ハードコードされた APIキー / 秘密鍵 / bearer トークン / `*.workers.dev` / 本番エンドポイントは**検出なし**。
- ローカル loopback `http://127.0.0.1:8787/` と mock 用 fake token は `#if DEBUG` 限定（Release バイナリに不在を確認）。
- `Authorization: Bearer \(token)` はヘッダ構築コード（`token` は変数、ハードコード値なし）。session token は Keychain（`ServerSessionTokenStore`）。API の base URL は Info.plist から読み、HTTPS 以外・placeholder・資格情報入り URL は拒否する（`PulseCueAPIConfiguration`）。
- OpenFoodFacts への外向き通信（バーコード値・固定 User-Agent・通信上の IP。アカウント情報は送らない）は存在。OpenFoodFacts は visitor の IP/ログを 3 年保持と公表しており、Apple 定義上の申告要否・カテゴリは**未確定**（`app-store-privacy-answers.md` §6 MANUAL GATE。提出前に決定必須）。

## 8. 依存パッケージ（検証済み）

`Package.resolved`: `googlesignin-ios` 7.1.0 / `appauth-ios` 1.7.6 / `gtm-session-fetcher` 3.5.0 / `gtmappauth` 4.1.1（すべて Google Sign-In 用）。`GIDClientID`・`GIDServerClientID` とも実値（2026-12-16 確認）。解析・トラッキングSDKは**なし**。

## 9. 現時点のブロッカー整理（2026-12-16）

**提出を止める条件（すべて解消してから提出）**
- App Store Connect の登録情報: アプリ名・サブタイトル・説明・キーワード・サポート URL・プライバシーポリシー URL（**手動**。下書きは `app-store-listing-draft.md`）。
- プライバシーポリシーの公開 URL: アカウント情報の扱い、アカウント削除の方法、OpenFoodFacts への照会を記載する（**手動**）。
- App Privacy の回答と `PrivacyInfo.xcprivacy` の一致。特に OpenFoodFacts の扱い（`app-store-privacy-answers.md` §6 の MANUAL GATE）を決める（**要ユーザー判断**）。
- スクリーンショット（必須サイズ）の撮影と登録（**手動**。計画と DEBUG route は `app-store-screenshot-plan.md`）。
- 年齢レーティング質問票（**手動**）。
- 審査用アカウントと審査メモ: サインインは任意でゲストで全機能を使えるため、審査用アカウントは必須ではない見込み。アカウント削除を審査で確認できるよう、手順を審査メモに書く（`app-review-notes-draft.md`、**手動**）。
- Archive・署名・TestFlight upload・実機総合 QA（**未実施**。本環境では行わない）。
- #247: 最新 tree での full UI test 3 回連続成功（自動 test の品質条件）。

**公開時に同期を提供するかで変わること**
- **提供しない（現状、`generallyReleased = false`）**: App Store 版は同期の UI も通信もない。App Privacy の「フィットネス」は「収集しない」のまま。プライバシーポリシーには「同期は提供していない」か、将来の提供に触れない。
- **提供する**: `generallyReleased = true` の build を出し、server の停止と allowlist を外す（[sync-production-rollout.md](sync-production-rollout.md)）。App Privacy に「フィットネス（トレーニング記録）」「ユーザーコンテンツ（ルーティン名・メモ）」を、ユーザーに紐付け・トラッキングなし・App の機能として追加し、`PrivacyInfo.xcprivacy` も揃える。プライバシーポリシーにも server 保存と削除方法を書く。2 台の実機での同期 QA が前提。

**外部ブロッカー**
- 証明書・Distribution プロファイル・App ID capability（Sign in with Apple / HealthKit）の整合（**外部/手動**）。

**公開後でもよい**
- #318 の残り（AX5 の細かな折り返し）、#270 の追加最適化、#326、#305 の継続観察。
- レガシー `PulseCue/`（スペース無し）ディレクトリの削除。

## 10. 関連ドキュメント

- `Docs/testflight-checklist.md` — 初回 TestFlight ビルドの手順チェックリスト
- `Docs/device-qa-matrix.md` — 実機QAマトリクス（**未実施**フィールドあり）
- `Docs/release-process.md` — アーカイブ/アップロード/ロールバック手順
- `Docs/testflight-readiness-baseline.md` — PR #110 の基盤整備記録（重複回避のため本書は差分/現況に集中）
- `Docs/app-store-listing-draft.md` — 掲載情報ドラフト＋製品クレーム監査
- `Docs/app-store-privacy-answers.md` — App Privacy 回答ドラフト
- `Docs/app-review-notes-draft.md` — 審査メモドラフト
- `Docs/app-store-screenshot-plan.md` — スクリーンショット計画（既存DEBUGルート再利用）
- `Scripts/verify-release-readiness.sh` — ローカル自動チェック（`--full` でビルドも実行）

## 11. 未検証（正直な明示）

- 実機でのアーカイブ・署名・App Store Connect アップロード・processing（本環境で実行不可）。
- 実機総合 QA（`manual-qa-checklist.md` の「v1.0 実機総合 QA」）。VoiceOver・触覚・通知・Reduce Motion を含む。
- 本番 API に対する Apple / Google サインイン・session 復元・ログアウト・アカウント削除の実機確認。
- TestFlight での同期公開制御（`AppTransaction.environment` が `.sandbox` になること）。
- App Review の合否（外部）。
