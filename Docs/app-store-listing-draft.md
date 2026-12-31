# App Store 掲載情報ドラフト

PulseCue 1.1（既存 App のアップデート。ローカルファースト）の App Store Connect 入力用ドラフト。**すべての文言は main 現物の挙動に基づく**。未実装・保留（PR #140 含む）機能は宣伝しない。最終値のうちユーザー所有の外部情報（URL 等）は `<<...>>` プレースホルダにする。

- 作成日: 2026-07-29 / 対象: `main`（PR #141 反映済み）
- 文字数上限は提出時に App Store Connect の最新仕様で**要確認**（本書の数値は目安）。

---

## 1. 基本情報

| フィールド | ドラフト | 備考 |
|---|---|---|
| App 名（〜30字目安） | `PulseCue` | 実表示名と一致 |
| サブタイトル（〜30字目安） | `使えるマシンで組む筋トレ記録` | AI/クラウドを謳わない |
| カテゴリ（主） | ヘルスケア／フィットネス | フィットネス記録アプリ |
| カテゴリ（副・任意） | ライフスタイル | 任意 |
| 著作権 | `© 2026 Yuuki Kounishi` | 確定 |
| サポートURL（必須） | `https://kounishiyuuki.github.io/pulsecue-ios/support.html` | Pages 公開後に有効 |
| プライバシーポリシーURL（必須） | `https://kounishiyuuki.github.io/pulsecue-ios/privacy.html` | Pages 公開後に有効 |
| マーケティングURL（任意） | `https://kounishiyuuki.github.io/pulsecue-ios/` | 任意 |

## 2. プロモーションテキスト（〜170字目安・随時更新可）

```
ジムにある「使えるマシン」からその日のメニューを組み、種目・セット・休憩・記録までを一画面で。データは端末内に保存。ログインは任意です。
```

## 3. 説明（フル）

```
PulseCue は、ジムでの筋トレを「迷わず始めて、そのまま記録する」ためのシンプルなトレーニング記録アプリです。

■ 使えるマシンからメニューを作成
登録したジムの利用可能なマシンをもとに、目標・経験レベル・分割法・日数から一週間のプラン候補をルールベースで組み立てます。内容を確認してから、通常のルーティンとして保存できます。

■ 迷わず開始できるランナー
種目・セット・目標を見ながらワークアウトを進行。休憩タイマー、完了/スキップ、+10秒などの操作で、トレーニング中も片手で扱えます。

■ 振り返りは履歴で
完了したワークアウトはセット単位で履歴に残ります。元の種目を後で削除しても、実施した記録は消えません。

■ フォームガイド（テキスト＋3Dデモ）
対応種目では、基本の動き・よくあるミス・チェックポイントをテキストで確認でき、動きの3Dデモも表示します。医療的助言ではありません。

■ 端末内に保存・ログイン任意
トレーニング記録はこの端末に保存されます。Apple または Google でサインインして PulseCue アカウントを作成することもできますが、ログインしなくてもすべての機能を利用できます。サインインすると、クラウド同期（任意）でトレーニング記録とルーティンを複数の端末で使えます。

※ バーコード読み取り（食品情報の参照）にカメラ、近くのジム検索に位置情報を使用します。いずれも該当機能の利用時のみです。
```

## 4. キーワード（100字以内目安・カンマ区切り）

```
筋トレ,トレーニング,記録,ワークアウト,ジム,マシン,メニュー,休憩タイマー,インターバル,フィットネス,セット,ルーティン,運動,ログ
```
（「AI」「クラウド」「同期」等の未実装語は含めない）

## 5. リリースノート / What's New（1.2）

```
・成長グラフを刷新。種目ごとの重量の推移、推定1RM、自己ベストを確認できます
・前回の記録から、次に挑戦する重量と回数を提案します
・週間プランの進み具合と達成率を表示します
・ルーティンを種目名で検索できます
・ルーティン作成時に、種目ライブラリと登録したマシンから種目を選べるようになりました
・データを書き出し、バックアップから復元できます
・フォームガイドの3D表示を改善し、鍛える筋肉を色で示します
・長時間つけたままのワークアウトを終了するとき、終了時刻を確認できます
・ワークアウトの「終了」を画面右上に移動し、スクロールせずに押せるようになりました
・クラウド同期（任意）を追加。サインインした端末どうしでトレーニング記録とルーティンを同期できます。同期はいつでもオフにでき、オフにしても端末の記録は消えません
```

根拠: 1.1 (3) は `d9b9963`（2026-12-18）で version を上げた。それ以降に merge した PR のうち利用者が使える変更（#335〜#340、#350、#351）を載せた。#341〜#343 は修正、内部・テスト・文書の変更は載せない。クラウド同期は #355（`generallyReleased = true`）で一般提供するため載せる。

## 5a. リリースノート（1.1、公開済み）

```
・休憩タイマーをロック画面とDynamic Islandに表示。ロック画面から休憩の15秒延長・短縮や終了もできます
・ドロップセットとスーパーセットに対応。ルーティンとフリーワークアウトの両方で使え、履歴にも残ります
・プレート計算機を追加。目標重量に必要なプレートの組み合わせをすぐ確認できます
・外観をダーク／ライト／システムに合わせる、から選べるようになりました
・ワークアウト中にアプリを閉じても、記録途中の内容と進行状況をより確実に復元します
・休憩終了の音と振動を改善しました
```

根拠: 1.0 (2) は 2026-10-29 23:39 に `5d68576` から archive（Xcode Archives の日時と保護 worktree の変更日時が一致。**前提**）。`5d68576..7ad9a64` の merge 済み PR #284〜#332 のうち、利用者が使える変更だけを載せた。クラウド同期（#307〜#328。`generallyReleased = false`）、内部・テスト・文書の変更は載せない。

### 同期を一般提供する場合の追加行（候補）

```
・クラウド同期（任意）を追加。サインインした端末どうしでトレーニング記録とルーティンを同期できます。同期はいつでもオフにできます
```

## 6. TestFlight ビルドノート

`Docs/testflight-checklist.md` のテンプレートを参照（内部テスター向け・既知の制限を明記）。

---

## 7. 製品クレーム監査マトリクス（#9）

「掲載可」= main の現物挙動で裏付けあり。将来計画のみのものは不可。

| クレーム | リポジトリ根拠 | 掲載可 | 備考 |
|---|---|---|---|
| ワークアウト計画（週次プラン候補） | `RuleBasedWeeklyPlanGenerator` / `WeeklyTrainingPlanCandidateReviewView` | ✅ | 「ルールベース」で組む。AIとは書かない |
| ワークアウト実行（ランナー） | `RunnerView` / `RunnerViewModel` | ✅ | |
| 休憩タイマー | Runner の rest deadline / +10秒 | ✅ | |
| 履歴（セット単位・削除耐性） | `SessionDetailView` / `StepResult` | ✅ | 削除済み種目でも記録保持 |
| 種目ガイド（テキスト） | `ExerciseGuideView` / `FormGuideLibrary` | ✅ | 医療助言でない旨あり |
| 3D フォームガイド | `Exercise3DViewer`（main 現状） | ✅（控えめに） | PR #140 の改善は**未出荷**＝宣伝しない |
| ジム/マシン選択 | `MyGymHomeView` / `MachineCatalog` / `ManualMachineSelectionView` | ✅ | |
| 端末内ローカル保存 | SwiftData V9・同期なし | ✅ | |
| 認証（任意・Apple） | `LoginView` / applesignin entitlement | ✅ | 任意・ゲスト可 |
| 認証（任意・Google） | `LoginView`（`GIDClientID` 設定時に Release でも表示）/ `POST /v1/auth/google`（server-backed） | ✅ | 任意・ゲスト可。本番 `GIDServerClientID` / `PulseCueAPIBaseURL` 設定と server deploy が release gate |
| おすすめ/レコメンド（サーバ） | なし | ❌ | |
| AI が自動生成 | 実AIなし（ルールベース/mockのみ） | ❌ | |
| クラウド同期（任意） | `WorkoutSyncCoordinator`・`generallyReleased = true`（#355） | ✅ | 初期オフ・トレーニング記録とルーティンのみ |
| マルチデバイス連携 | なし | ❌ | |
| カメラ姿勢認識 / リアルタイムフォーム矯正 | なし（カメラはバーコードのみ） | ❌ | |
| HealthKit 読み取り（体重・睡眠の入力補助） | `HealthKitClient`（`toShare: []`＝書き込みなし）。値は端末内 DayLog 入力にのみ使い、サーバへ送らない | ✅（控えめに） | 「健康分析」「診断」とは書かない |
| サブスク / ソーシャル / ウェアラブル | なし | ❌ | |
| カメラ（バーコード→食品参照） | `BarcodeScannerView` / OpenFoodFacts | ✅（機能説明として） | 「AIが解析」とは書かない |
| 位置情報（近くのジム検索） | 位置利用（利用時のみ） | ✅（機能説明として） | |

## 8. 関連ドキュメント

- `Docs/app-store-privacy-answers.md` — App Privacy 回答ドラフト
- `Docs/app-review-notes-draft.md` — 審査メモ
- `Docs/app-store-screenshot-plan.md` — スクリーンショット計画
- `Docs/app-store-readiness.md` — 提出準備状況（PR #141）

## 年齢レーティング回答案（2026-12-17 作成・最終回答はユーザーが App Store Connect で入力）

根拠: https://developer.apple.com/help/app-store-connect/reference/app-information/age-ratings-values-and-definitions （2026-12-17 確認。ページに更新日の表示なし）。質問の正確な文言は App Store Connect の画面で確認すること。

| 区分 | 項目 | 回答案 | 根拠（コード） |
|---|---|---|---|
| In-App Controls | Parental Controls / Age Assurance | なし | 該当機能なし |
| Capabilities | Unrestricted Web Access | なし | `WKWebView` / `SFSafariViewController` / 外部リンクなし |
| Capabilities | User-Generated Content / Social Media / Messaging and Chat / Shared Location | なし | 他の利用者と共有・通信する機能なし（同期は本人の端末間のみ） |
| Capabilities | Advertising | なし | 広告 SDK なし |
| Mature Themes | 全項目 | なし | — |
| Medical or Wellness | Medical or Treatment Information | なし | 診断・治療の情報は扱わない |
| Medical or Wellness | Health or Wellness Topics | **あり（Frequent）を推奨** | トレーニングプラン、栄養目標、AI コーチによる生活面の提案がアプリの中心機能のため（定義: "Content that provides self-care or lifestyle recommendations"） |
| Sexuality or Nudity / Violence | 全項目 | なし | — |
| Chance-Based Activities | Gambling / Simulated Gambling / Contests / Loot Boxes | なし | — |

結果の年齢区分は App Store Connect が回答から算出する（4+ / 9+ / 13+ / 16+ / 18+）。本書では区分を断定しない。
