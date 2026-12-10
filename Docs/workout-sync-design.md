# Workout / Routine 同期 設計

対象 Issue: #250（duration）、#256（RIR）、#263（Set Type・Drop 親子）、#300（Superset）、#306（Routine 同期）
前提 PR: #304（server: D1 `0007_workout_record_fields`）

ローカル優先を維持する。進行中 Workout・Free Workout draft・休憩 snapshot・`RunnerPersistentState` は同期しない。同期するのは永続化済みの `Session` / `StepResult`（Workout 記録）と、後段で `Routine` / `Step`。

## 1. 現状（2026-12 時点のコードで確認したこと）

| 層 | あるもの | ないもの |
|---|---|---|
| server | `POST/GET /v1/sync/workouts`、`workout_sessions` / `step_results`（0005）、change_seq cursor、tombstone は終端（trigger）、owner は `(user_id, id)` 主キー、500 件 / request | routines テーブル |
| server（#304 後） | 0007 の全 field、省略時は保存値を保持・null で消去、`setMetadataVersion: 1` | — |
| iOS | `SyncCursor` / `SyncOutboxItem` / `SyncTombstone`（V19 の model）、`AccountScopedSyncStore`（owner 検証付きの mutation 記録・cursor 前進・tombstone）、guest → account 移行 | `/v1/sync/workouts` を呼ぶ client。`recordSessionMutation` / `recordStepResultMutation` を呼ぶ本番コード。Session / StepResult の更新時刻 |
| iOS Routine / Step | `Routine.updatedAt` | `Routine` / `Step` の `ownerAccountID`、`Step` の更新時刻 |

**server の last-write-wins の正確な意味**: upsert は届いた順に上書きする。`updated_at` は server の受信時刻で、client の時刻は比較に使わない。古い端末が後から送れば、その内容が勝つ。tombstone だけは終端で、live な再送は 409 になる。

## 2. field の対応（0007 適用後）

| iOS | API | 備考 |
|---|---|---|
| `Session.id / startedAt / endedAt` | `id / startedAt / endedAt` | 0005 |
| `Session.routineId / dayDate / status / totalSeconds` | `routineId / dayDate / status / totalSeconds` | 0007 |
| `StepResult.id / sessionId` | `id / sessionId` | 0005 |
| `exerciseTitleAtExecution`（なければ step title） | `exerciseName` | 0005、NOT NULL |
| `setIndex` | `setIndex`、および `orderIndex` | `orderIndex` は 0005 の必須項目。同じ値を送る |
| `done / actualReps / weightKg / actualDurationSeconds / memo` | `done / reps / weightKg / durationSeconds / memo` | |
| `stepId / plannedSetsAtExecution / exerciseIdAtExecution` | 同名 | 0007 |
| `repsInReserve / setTypeRaw / dropParentResultId` | `repsInReserve / setType / dropParentResultId` | `setType` は raw のまま。`working` は送るとき nil に正規化 |
| `supersetGroupIdAtExecution / supersetPositionAtExecution` | 同名 | 0007 |
| `completedAt` | `completedAt` | iOS に専用 field はない。done のときだけ session の `endedAt` を送る（推測値は送らない方針なら nil） |
| `ownerAccountID` | （送らない） | server は認証済み session の user を使う |

**復元の構造上の制約**: 新しい端末では `stepId` が指す `Step` と `routineId` が指す `Routine` がローカルに存在しない。History は `exerciseTitleAtExecution` / `exerciseIdAtExecution` / `plannedSetsAtExecution` で表示できる（Step が消えた記録を表示する既存の経路）。それでも、Progressive Overload・前回実績のうち `stepId` / `exerciseId` でたどる部分が、Routine 同期前にどう振る舞うかを client の PR で検証する必要がある。

## 3. iOS client の構成（次の PR）

- **`WorkoutSyncCoordinator`（@MainActor、single-flight）**: 1 回の同期は push → pull の順で進める。実行中に再要求が来たら「もう 1 回」の印だけ付ける。account の確定時に `scopeGeneration` を取得し、各 await のあとで照合する。一致しなくなったらその場で中断し、response を捨てる（A → B → A でも古い grant を復活させない）。
- **ネットワーク**: 既存の `PulseCueAccountAPI` と、その bearer session を使う。新しい認証は作らない。DTO の encode / decode は純粋な型にして単体テストできるようにする。
- **変更の記録（push の元）**: 記録を保存した直後に `recordStepResultMutation` / `recordSessionMutation` を同じ context で呼ぶ。対象は `StepResultWriter`（Runner・Free Workout 共通）、Session の終了・破棄、記録の削除（`WorkoutStarter` の discard）、guest 移行。**owner が nil（guest）の行は queue しない**（既存の不変条件）。
- **push**: outbox から最大 500 件を取り出し、session を先、result を後に並べた payload を作る。2xx を受け取ったら、送ったあとに `updatedAt` が変わっていない outbox item だけを消す（送信中に編集された item は残す）。
  - 応答に `setMetadataVersion` がなければ、その server は 0007 field を捨てている。outbox は消さずに「server 非対応」として保持し、同期済みとは表示しない。
  - 409 `record_deleted` のときは tombstone を確定させる。
- **pull**: `since = cursor` から始め、`hasMore` の間は繰り返す。cursor は、その page を store へ保存できたあとにだけ進める。
- **reconcile（pull の適用）**:
  - ローカルにない id → 作成（owner = 現 account）。
  - ローカルにあり、outbox に未送信の変更がある → **ローカルを優先して上書きしない**（次の push で送る）。
  - 未送信の変更がない → server の値で更新する。ただし `setMetadataVersion` がない応答では 0007 field を一切書き換えない。
  - `deleted: true` → ローカル行と tombstone を同じ save で処理する。
  - 別 owner のローカル行と id が衝突した場合 → 適用しない（混入させない）。
- **初回同期**: ローカル store を server の内容で置き換えない。ローカルだけにある記録は outbox 経由で送り、server だけにある記録は追加し、同じ id は上の規則に従う。guest の記録は既存の移行承認を経た場合だけ account のものになる。
- **タイミング**: ログイン後、アプリの foreground 復帰時、Workout の完了・破棄後、手動同期。debounce は数秒。失敗したら指数 backoff で再試行する。セットごとの同期はしない。
- **UI**: 設定のアカウント欄に「最終同期日時 / 未同期 N 件 / 失敗 / 今すぐ同期」を出す。server が `setMetadataVersion` を返すまでは「同期済み」と表示しない。
- **SwiftData V20 は不要**（Workout 記録の同期に限る）。outbox の `updatedAt` が「送信中に変わったか」の判定を担う。

### 競合で残るリスク（V19 のままでは防げないもの）

- **2 台が同じ記録を別々に編集した場合**: 後から push した方が勝つ。記録時刻の新旧では判定しない。Workout 記録は 1 台で作られて後から編集されることが少ないため、これを許容範囲とする。必要なら将来 `If-Match: changeSeq` を追加する（server の変更が必要）。
- **pull 適用後・cursor 保存前の process 終了**: 次の同期で同じ page を再取得する。適用は冪等なので二重記録は起きない。
- **push 成功後・outbox 削除前の process 終了**: 次回に同じ内容を再送する。upsert は冪等なので重複しない。

## 4. Routine / Step 同期（後段、#306）

- **必要な V20**: `Routine.ownerAccountID`、`Step.ownerAccountID`（または Step は Routine の owner を引き継ぐ）、`Step.updatedAt`。owner のない行を同期すると、guest / account の分離が壊れる。
- **server**: `routines(id, user_id, name, origin, is_pinned, saved_training_plan_id, plan_day_index, created_at, updated_at, change_seq, deleted_at)` と `routine_steps(id, user_id, routine_id, order, title, sets, reps_target, rest_seconds, note, is_warmup, exercise_id, superset_group_id, change_seq, updated_at, deleted_at)`。主キーは `(user_id, id)`。routine は tombstone のみで物理削除しない。`/v1/sync/routines` は Workout と同じ cursor 型にする。
- **履歴との関係**: Routine や Step を削除・編集しても、`StepResult` の AtExecution field は変えない。`step_results.step_id` には外部キーを付けない（Step が削除されても履歴は残す）。
- **Free Workout の hidden Routine（`origin = freeWorkout`）**: Workout 記録の `routineId` を解決するために同期する。ただし一覧には出さない（既存の表示規則）。中の Step は記録の表示に使う。
- **superset**: `Step.supersetGroupId` は Routine 側で同期する。過去の所属は `StepResult` の AtExecution が持つ。

## 5. deploy 順序と rollback

1. #304: 本番 D1 に 0007 を適用（追加のみ） → Worker を deploy。
2. iOS client（次の PR）: `setMetadataVersion` を確認してから送信済みと扱う作りなので、旧 server に対しても記録を失わない。
3. Routine 同期: V20 → server の routines migration → client。

rollback: Worker は旧版へ戻してよい（新しい列は無視される）。0007 の列は DROP しない（client がアップロードした値を失う）。iOS client は、同期を止めてもローカル記録には影響しない。
