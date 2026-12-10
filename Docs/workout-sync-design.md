# Workout / Routine 同期 設計

対象 Issue: #250（duration）、#256（RIR）、#263（Set Type・Drop 親子）、#300（Superset）、#306（Routine 同期）
server: #304（merge 済み。D1 `0007_workout_record_fields`、`revisionVersion: 1`）
iOS client: `feature/workout-sync-client`（Draft PR）

ローカル優先を維持する。進行中 Workout・Free Workout draft・休憩 snapshot・`RunnerPersistentState` は同期しない。同期するのは、終了した（completed / abandoned）`Session` と、その `StepResult`。Routine / Step は後段（§6）で扱う。

## 1. 前提（コードで確認したこと）

- **server**:
  - `POST/GET /v1/sync/workouts`。主キーは `(user_id, id)`。
  - `change_seq` はユーザーごとの単調増加の番号で、1 回の upload ごとに 1 つ進む。各行は、自分が書き込まれた upload の `change_seq` を持つ（= その行の revision）。pull はこの値で cursor を進める。
  - tombstone は終端（trigger）。
  - 1 request あたり最大 500 件（session と step result の合計）。
- **iOS（V19）**:
  - `Session` / `StepResult` に `ownerAccountID` がある。
  - 更新時刻・revision・「同期後に変わった」印はない。
  - `SyncOutboxItem` / `SyncTombstone` / `SyncCursor` と、owner を検証する `AccountScopedSyncStore` がある。
  - 記録の書き込み経路は複数ある: Runner、Free Workout（`WorkoutStarter`）、History からの編集、guest 移行。
  - 終了済みの記録を削除する経路は、現在のアプリにない。Free Workout の discard や `removeSet` は、進行中の記録だけを対象にする。

## 2. server revision と条件付き更新（`revisionVersion: 1`）

各 record に任意の `baseChangeSeq` を付ける。これは、client が最後に見たその record の `changeSeq`。`null` は「server ではまだ見たことがない」を表す。

| server の状態 | 送信内容 | 結果 |
|---|---|---|
| 存在しない | `baseChangeSeq: null` | 書き込む |
| `change_seq == baseChangeSeq` | live / delete | 書き込む |
| 内容がすでに同じ（省略した field は同じとみなす） | 任意の base | 書かずに `accepted`。応答が失われた後の再送はこれで処理される |
| tombstone | live（base は問わない） | conflict。復活させない |
| それ以外 | — | conflict。書かない |

- **応答**: 条件付きで送った record は、必ず `accepted: {id, changeSeq}` か `conflicts: {id, server}` のどちらか一方に入る。`server` は pull と同じ形の保存中の行で、存在しなければ `null`。conflict はエラーではないので、status は 200 のまま、他の record は書き込まれる。
- **atomicity**: 判定は preflight で行う。upsert 自体にも `WHERE change_seq = ?` を付けるので、preflight と batch の間に別の upload が入っても上書きしない。その場合は `meta.changes = 0` になり、conflict として返す。
- **session がない step result**: その session が conflict で拒否され、server にも存在しない場合、step result も conflict として保留する（外部キー違反で batch 全体が失敗しないようにするため）。
- **互換性**:
  - `baseChangeSeq` を付けない旧形式の送信は、従来どおり無条件に書き込む。
  - 旧形式で tombstone に live を送ると、従来どおり request 全体が 409 になる。
- **capability**: upload と pull の応答には `setMetadataVersion: 1` と `revisionVersion: 1` が入る。client は、両方を確認できるまで何も送らず、何も同期済みとして扱わない。
- **時計**: client の時刻は比較に使わない。判定の根拠は server の `change_seq` と内容の一致だけ。
- **省略と null**: 0007 の field は、省略すれば保存値を保持し、`null` を送れば消す。この client はすべての field を毎回明示的に送る（`null` を含む）。

## 3. iOS: 変更の検出と永続化（V19 のまま）

**方式: ack 済み内容の journal と、ローカル内容との比較。**

- **journal の中身と置き場所**: account ごとに 1 ファイル（`Application Support/WorkoutSync/<account>.json`）。以下を持ち、1 回の atomic write でまとめて保存する。
  - record ごとの「server が最後に ack した内容」と、その `changeSeq`。
  - conflict。
  - 復元できなかった server record。
  - pull cursor。cursor を `SyncCursor` に置かないのは、ack 状態より先に進まないようにするため。
- **未同期の判定**: 自分が所有する終了済みの各 record について、今のローカル内容から送信用の値を作り、journal の ack 済み内容と比べる。違えば未同期とする。
  - 書き込み経路ごとに outbox へ積む hook を必要としない。そのため、hook の付け忘れや、記録の保存と outbox 保存の間での process 終了があっても、変更を取りこぼさない。History からの編集も同じ仕組みで検出される。
- **削除**: 同じ `ModelContext` の save の中で、`SyncOutboxItem(.delete)` を記録と一緒に書く（同一 transaction）。
  - outbox の delete がないのにローカルから消えた ack 済み record は、server では削除しない。「ローカルにない（未解決）」として表示する。
  - 推測で server のデータを削除することはしない。account cleanup で行が消えた場合も、これで server から消えずに済む。
- **process 終了時の回復**（SwiftData と journal は別の transaction なので、各窓を個別に確認した）:

| 終了した時点 | 次回の動き |
|---|---|
| ローカル保存後、同期前 | 内容が journal と違うので送る |
| upload が成功した後、journal 書き込み前 | 古い base のまま再送する → server が内容一致と判定して `accepted`（重複しない） |
| pull を SwiftData に保存した後、journal 書き込み前 | cursor が進んでいないので同じ page を再取得 → ローカルが server と一致するので ack として記録 |

- **読めない journal**: 未知の version や破損した journal は上書きしない。同期を止めて、そのことを表示する。
- **account cleanup**: `AccountLocalDataCleanup` が journal も削除する。`isClean` も journal の存在を確認する。

## 4. iOS: 1 回の同期（`WorkoutSyncCoordinator`）

1. **scope と権限の確認**: scope が `.account(id)` で、grant と token が揃っていることを確認する。
2. **capability の確認**: 空の upload を送り、`setMetadataVersion` と `revisionVersion` を確認する。旧 server には何も送らない。
3. **push**: 未同期 record を、session を先にして 500 件ずつ送る。
   - `accepted` の record は、送った内容を ack として journal に記録する。delete なら tombstone を確定する。
   - 送信中にローカルで変更された record は、内容が ack と違うので未同期のまま残る。
   - conflict の record は再送しない。無限 retry はしない。
4. **pull**: `since = cursor` から、`hasMore` の間は繰り返す。
   - 各 page は SwiftData に保存してから journal（cursor を含む）を書く。保存に失敗したら cursor は進めない。
5. **各 await の後に grant を再確認する**: generation が変わっていたら、その場で中断して response を捨てる。A → B → A でも、古い同期は再開しない。
6. **適用先は app の `mainContext`**: 画面や Runner が保持している行を、その場で更新する。別の context で保存すると、mainContext に古い値が残る。これは local Worker を使った実地テストで見つかった不具合で、修正済み。
   - 失敗しても rollback はしない（ユーザーの未保存の変更を消さないため）。

### reconcile（pull の適用規則）

| ローカル | journal | server | 結果 |
|---|---|---|---|
| なし | — | live | 作成する（owner = 現 account）。必要な field が欠けていれば未解決として保持する |
| 別 owner・guest | — | 任意 | 適用しない（`foreignCollisions`） |
| 進行中の session | — | 任意 | 上書きせず、conflict にする |
| server と同じ内容 | 任意 | 任意 | ack として記録する |
| ack 済みのまま（未編集） | ack | live | server の値で更新する |
| ack 済みのまま（未編集） | ack | tombstone | ローカルを削除し、`SyncTombstone` を記録する |
| 未同期の編集あり、または ack なし（初回同期） | — | 内容が違う | **conflict**。ローカルは変えない |

- **初回同期**: ローカル store を置き換えない。ローカルにだけある記録は送り、server にだけある記録は作る。同じ UUID で内容が違う記録は conflict にする。
- **guest の記録**: 既存の移行承認（`adoptGuestWorkoutData`）を経て owner が付いた後に、はじめて送信対象になる。

### 競合の解決（初期リリース）

- field 単位の merge や CRDT は行わない。解決は利用者が明示的に選ぶ（設定の「競合を解決…」）。
  - **この端末の記録を残す**: server の `changeSeq` を base にして、ローカルの内容を送る。server 側が tombstone のときは選べない（削除は終端）。
  - **サーバーの記録を使う**: ローカルを server の内容で置き換える（tombstone ならローカルを削除）。
- 解決されるまで、その record は再送しない。同期済みとも表示しない。

## 5. 復元と Routine 未同期の扱い

- **復元に必要な field**:
  - Session: `routineId`、`dayDate`、`status`（終了済みのもの）、`totalSeconds`。
  - StepResult: `stepId`、`setIndex`、`done`。所属する session がローカルにあることも必要。
  - どれかが欠けていれば作成しない。journal の「未解決」に保持し、毎回の pull で再評価する（後から親 session が届けば作成される）。cursor が先へ進んでも消えない。
- **ローカルからの送信**: 名前がない記録や、server の検証範囲を超える値を持つ記録は送らず、「未解決」として数える（1 件のために upload 全体が 400 で止まり続けないようにするため）。
- **Routine / Step がまだない端末**: `stepId` / `routineId` は記録どおりに保存し、別の Routine / Step へは関連付けない。
  - History、前回実績（`PreviousPerformanceQuery`）、集計（`WorkoutProgressQuery`）は、記録時点の情報（`exerciseIdAtExecution` / `exerciseTitleAtExecution` / `plannedSetsAtExecution`）で動く。Step がなくても前回実績と集計が出ることをテストで確認した。
  - Routine を開く操作（再実行・編集）は、Routine 同期（§6）までは新しい端末では使えない。無理に有効化しない。
- **Drop の親子**:
  - server は、親が分かっている範囲で `DropParentLink.canBeParent` と同じ規則を検証する。
  - 親が未到着・削除済み・後から不正だと分かった場合、client は送られた値のまま保存し、別の親へは付け替えない。アプリはそのリンクを「無効」として読む。
- **Superset**: 記録時点の値（AtExecution）をそのまま往復させる。

## 6. Routine / Step 同期（#306）

- **V20 で追加した field**（これ以外は変えていない。すべて optional、lightweight）:
  - `Routine.ownerAccountID` / `Routine.ownershipRaw`（`RoutineOwnership`: `account` / `guest` / `undetermined`。`nil` は未分類で、同期しない）
  - `Step.ownerAccountID`
  - `Step.updatedAt`（既存 step は `nil`。過去の編集時刻を作らない。判定には使わない）
  - V11〜V19 の `Routine` と V19 の `Step` を freeze し、V1〜V19 の fingerprint は変えていない。
- **既存 Routine の owner**（`RoutineOwnershipBackfill`、起動時に1回・冪等・失敗しても止めない）: ログイン中の account には割り当てない。使った session の owner で決める。
  - 1つの account だけ → その account
  - guest だけ / 未使用 / 履歴削除済み → guest（移行承認で account に入る）
  - 複数の owner → `undetermined`（ローカルではそのまま使える。同期・移行の対象にしない。設定に件数を表示）
  - hidden（`freeWorkout`）も同じ規則。Step は Routine に合わせる。ID は変えない。
- **新規・編集・削除**（`RoutineStamping`、`ModelContext.willSave`）: owner のない新規 Routine に作成時の scope を記録する（scope 未確定なら記録しない）。Step は Routine の owner を引き継ぎ、編集された Step に `updatedAt` を付ける。account の Routine を削除すると、同じ save で outbox に delete を積む。
- **server**（migration 0008）: `routines` を `(user_id, id)` 主キーで持ち、steps は同じ行の JSON にする。
  - 1 Routine = 1 revision。並べ替えや superset の変更が、別の端末に途中の状態で届かない。
  - `baseChangeSeq` は必須（無条件の書き込みはない）。null は「無いときだけ作る」。内容が同じなら書かずに accepted。tombstone は復活しない。
  - workout の行への外部キーは付けない。Routine を削除しても、session・step result は変わらない。
- **client**: workout と同じ coordinator・journal・API client を使う。
  - 処理の順番は routine の pull → routine の push → workout。routine の pull は GET で、capability の確認も兼ねる。server が 404 を返す（routine 同期がない）場合は、workout だけ同期する。
  - 進行中の workout が使っている Routine は送らない。server からの変更も適用せず「未解決」にして、終了後の同期で適用する。
  - 同期で書いた内容は stamping を止めて保存する。server の `updatedAt` をそのまま残し、再送の往復を起こさないため。
  - `savedTrainingPlanId` / `planDayIndex` はこの端末だけの情報なので、送らない。適用しても消さない。
- **履歴の保護**: Routine を編集・削除しても、過去の `StepResult` の AtExecution field は変えない。

## 7. タイミング・UI・feature gate

- **同期するタイミング**: account scope の変化（ログイン）、起動時（`wire`）、foreground 復帰、Workout の完了・終了、手動同期。
  - debounce は 3 秒。セットごとの同期や定期 polling はしない。
  - 通信失敗時は、30 秒から始めて最大 30 分までの指数 backoff で再試行する。
  - 認証エラー、server 非対応、拒否のときは自動で再試行しない。
- **設定画面の表示**: 同期中 / 最終同期日時 / 未同期 N 件 / 競合 N 件 / 未解決 N 件 / 失敗の理由 / 今すぐ同期 / 競合を解決。
  - 「すべて同期済み」と出すのは、直近の同期が成功し、未同期・競合・未解決がすべて 0 のときだけ。
- **feature gate**: `WorkoutSyncFeature`（UserDefaults の `workoutSync.enabled`）。既定は off。off の間は設定にも表示せず、通信もしない。本番で有効にする UI はまだない。

## 8. deploy 順序と rollback

1. 本番 D1 に 0007 を適用する（列の追加のみ）。
2. Worker を deploy する（`revisionVersion` が有効になる）。
3. 旧形式（`baseChangeSeq` なし）の upload をする client がないことを確認し、`SYNC_REQUIRE_REVISION="true"` にする（#309）。
4. 本番 D1 に 0008 を適用する（table の追加と、quota 列の追加のみ）。続けて routine 同期の Worker を deploy する。
5. V20 の iOS client を出荷する（gate は off のまま）。
6. 限られた利用者で gate を on にする。

- **rollback**:
  - Worker は旧版に戻してよい。
    - `revisionVersion` を返さない版に戻すと、client は送信を止める。
    - `/v1/sync/routines` がない版に戻すと、client は workout だけ同期する。
    - どちらの場合も、記録は失われない。
  - 0007 の列、0008 の table は DROP しない。
  - `SYNC_REQUIRE_REVISION` は消せば元に戻る。
  - iOS は gate を off にすれば止まる。
  - **V20 は V19 に戻せない**。V20 で開いた store は、V19 の build では開けない。

## 9. 残っているリスク

- 旧形式（base なし）の送信をする client が現れた場合、`SYNC_REQUIRE_REVISION` を設定するまでは、その client が無条件に上書きする（互換性のため）。現在の iOS は使っていない。
- conflict の解決は record 単位で、まとめて一括で選ぶ方式だけ。record ごとに選ぶ UI はまだない。
- server に旧形式で保存された record は、server の値のまま ack する（app が保持しない `title` / `completedAt` だけは空にして比べる）。そのため、この端末が補った値は、未同期として一度送られる。
- `undetermined` の Routine を確定させる UI は、まだない。
- guest の Routine だけがあり、guest の workout がない場合、移行の確認画面が出るかどうかは確認していない。
