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
   - 旧 server との互換同期は行わない（#256 で決定）。旧 server の間は、次のように動く。
     - ローカルでの記録は続けられる。
     - 未同期のデータは失わない。
     - メタデータの欠けた record は送らない。
     - ack も cursor も進めない。
     - 「すべて同期済み」とは表示しない（`serverNotSupported`）。
   - 対応する server に戻ったら、次の同期で未同期分をまとめて送る。
   - テスト: `anOlderServerStopsSafelyAndASupportingOneResumes`。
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

- field 単位の merge や CRDT は行わない。解決は利用者が record ごとに明示的に選ぶ（設定 → アカウント →「競合している記録」→ 各 record の詳細）。
  - 一覧と詳細は journal と store を読むだけで、開いても何も解決しない。詳細には この端末 / クラウド の内容（回数・重量・状態など。id・revision・cursor は出さない）と検出日時、選んだ後にどちらが残るかを出し、確認ダイアログの後で `resolveConflict` が**その 1 件だけ**を解決する（内部では `resolveAllConflicts(shown: [id])`）。
  - 同期中は解決しない（pass が journal を持っているため。「同期中です」と出す）。解決後に conflict が残っていれば「解決できませんでした」と出す。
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
- **Set のメタデータの受信**（duration・RIR・Set Type・Drop 親・Superset。#250 / #256 / #263）: 受信時は次の4つを区別する。
  - **項目がない**: ローカルの値を残す（その項目を持たない送信元が消さないため）。
  - **明示的な `null`**: その値を消す。Skip・RIR の解除・Working への戻しは、この `null` で別端末に届く。
  - **有効だが、その set に当てはまらない値**（時間計測種目の RIR・Warm-up など）: 受け取ったとおりに保存する。History・前回実績・Progressive Overload は、その値を表示にも計算にも使わない。受信側の判断だけで消すと、再同期のときに他の端末のデータまで消えてしまうため。
  - **範囲外・型が不正な値**（RIR 5、RIR 1.5 など）:
    - 範囲外の整数は受け取ったとおりに保存し、読むときは「なし」として扱う（`RepsInReserve.isValid`。4+ に丸めない）。
    - 型が不正な値は読めないため、その項目だけを「項目がない」と同じに扱う。ローカルの値は残し、ページ全体と set のほかの値は通常どおり適用する。
    - どちらの場合も、受信した不正値をローカルから送り返すことはない。ただし、ローカルに有効な値が残っている場合は、次の push でその値を送る。server の不正値は、その有効な値で置き換わる（server は upload の時点で不正値を拒否するため、不正値が送られることはない）。「項目がない」でローカルの値を残した場合も同じ扱いになる。
    - journal に保存した conflict・未解決の record も、どの項目を「指定なし」として受け取ったかを保持する。再起動後に「サーバーの記録を使う」を選んでも、その項目は消えない。
- **ユーザーによる記録・編集**: `StepResultWriter` の規則に従う。
  - Skip した set には duration・RIR を残さない。完了から Skip へ変更した場合も同じ。
  - 時間計測種目には RIR・Set Type を付けない。
  - 過去に別の client が書いた不整合な行（Skip されているのに duration がある行など）は、受信時に自動で消さない。完了かどうかは `done` で判断する。

## 6. Routine / Step 同期（#306）

- **V20 で追加した field**（これ以外は変えていない。すべて optional、lightweight）:
  - `Routine.ownerAccountID` / `Routine.ownershipRaw`（`RoutineOwnership`: `account` / `guest` / `undetermined`。`nil` は未分類で、同期しない）
  - `Step.ownerAccountID`
  - `Step.updatedAt`（既存 step は `nil`。過去の編集時刻を作らない。判定には使わない）
  - V11〜V19 の `Routine` と V19 の `Step` を freeze し、V1〜V19 の fingerprint は変えていない。
- **既存 Routine の owner**（`RoutineOwnershipBackfill`、起動時に1回・冪等・失敗しても止めない）: ログイン中の account には割り当てない。使った session の owner で決める。
  - 1つの account だけ → その account
  - guest だけ / 未使用 / 履歴削除済み → **account の痕跡が端末に一切ないときだけ** guest（移行承認で account に入る）。account の session・step result・DayLog、同期の cursor・outbox・tombstone、削除 cleanup の marker、最終確認 account・移行回答の UserDefaults のどれかが残っていれば `undetermined`（削除された workout で別 account が使っていた可能性を否定できないため）
  - 複数の owner（guest と account の両方を含む） → `undetermined`（ローカルではそのまま使える。同期・移行の対象にしない。設定に「同期しません」と件数を表示）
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
- **表示と実行の範囲**（`WorkoutDataScope.canAccess`）: account の Routine はその account の scope だけ、guest の Routine は guest の scope だけで一覧・編集・実行できる。`undetermined` と未分類は V20 以前と同じく全 scope で使える（同期はしない）。scope 未確定の間は `undetermined` と未分類だけ。Runner の `start(routine:)` も同じ規則で拒否する。
- **guest の移行**: guest の Routine だけがあり guest の workout がなくても、移行の確認を出す。承認しなければ guest のまま（送らない）。承認すると Routine と Step の owner を同じ transaction で更新する（失敗時は元に戻す）。
- **account 削除**: server は `routines` を `users` の ON DELETE CASCADE で消す。削除要求の時点で session が失効するので、古い端末・古い outbox からの書き込みは 401 になる。端末では `AccountLocalDataCleanup` が、その account の Routine（hidden を含む）と Step、outbox・tombstone・cursor・journal（conflict・未解決・保留中の適用を含む）を消す。guest・`undetermined`・他 account の Routine と、他 account の workout 履歴は残す。削除 marker がある account の Routine 削除は outbox に積まない。
- **書き込み経路**: Routine / Step の保存はすべて main thread（model actor・background context はない）。別 thread の保存に Routine / Step が含まれると、debug build では assert で止まる。

## 7. タイミング・UI・feature gate

- **同期するタイミング**: account scope の変化（ログイン）、起動時（`wire`）、foreground 復帰、Workout の完了・終了、手動同期。
  - debounce は 3 秒。セットごとの同期や定期 polling はしない。
  - 通信失敗時は、30 秒から始めて最大 30 分までの指数 backoff で再試行する。
  - HTTP 429 は `rateLimited` として扱い、`Retry-After`（上限 1 時間）と backoff の長い方を待って再試行する。1 回の同期の中では再試行しない。cursor と ack は保存が成功したときだけ進むため、429 で未同期の変更は失われない。
  - 認証エラー、server 非対応、拒否のときは自動で再試行しない。
- **設定画面の表示**（設定 → アカウント、サインイン中だけ）: クラウド同期のスイッチ / 同期中 / 最終同期日時 / 未同期の変更 N 件 / 競合 N 件 / 未解決 N 件 / 失敗の理由（通信・一時停止中・サーバー未対応など）/ 今すぐ同期。対応が要るときだけ「競合している記録」「所有者が未確定のルーティン」の詳細画面への行を出す。
  - server が `503 sync_paused`（`SYNC_PAUSED` または allowlist 外）を返したときは `serverPaused` として「一時停止中。記録はこの端末に保存され、再開後に同期」と出し、`Retry-After` と backoff の長い方を待って再試行する。他の 503 は通信失敗。
  - 「すべて同期済み」と出すのは、直近の同期が成功し、未同期・競合・未解決・トレーニング終了待ちがすべて 0 で、server が routine 同期に対応しているときだけ。
  - server が routine 同期に未対応（404）のときは「トレーニング記録は同期済み。ルーティンは未対応」と出す。
  - 進行中の workout のために保留している remote 変更は、「未解決」ではなく「トレーニング終了後に反映 N件」と出す。
- **公開制御**: `WorkoutSyncAvailability`。build が同期を提供するかどうかを決める。
  - 正式提供の承認までは `generallyReleased = false` とする。提供するのは DEBUG と内部 install だけ（StoreKit の `AppTransaction.environment` が `.sandbox`（TestFlight）または `.xcode`）。App Store 版（`.production`）と、判定できなかった場合は提供しない。
  - 提供しない build では、設定に同期の行を出さない。保存された選択が ON でも、起動引数があっても同期しない。選択・記録・journal は消さず、提供される build になれば続きから同期する。
  - これは「アプリが何を提供するか」を決めるもので、セキュリティ境界ではない。誰が同期できるかは server の `SYNC_PAUSED` と allowlist が決め、client 側とは独立に効く。
  - channel は起動時に一度判定する。判定が済むまでは提供しない扱いになる。
- **feature gate**: `WorkoutSyncFeature`。既定は off。
  - **利用者の選択（全 build）**: 設定 → アカウント の「クラウド同期」スイッチ。account ごとの key（`workoutSync.userEnabled.<account id>`）に保存し、再起動後も残る。別の account がサインインしても、その account の選択だけを読む。サインアウト中は表示しない。オンにするときだけ確認する。
  - **オフにしても何も消さない**: ローカルの記録・journal（ack・cursor・conflict）は残る。実行中の pass は次の確認で止まり、それ以上何も適用しない。再びオンにすると続きから同期し、送信済みの record は再送しない。
  - 起動引数 `-workoutSync.enabled YES|NO` が最優先。DEBUG build だけ、開発者ツールのスイッチ（`workoutSync.debugEnabled`）でも強制的に on にできる（Release では読まない。開発者ツール自体が Release にない）。
  - account 削除の cleanup は、その account の選択 key も消す。
  - 本番の保護（`SYNC_PAUSED`、allowlist、capability、revision）は client の選択と独立に効く。

## 8. deploy 順序と rollback

本番の手順書は [sync-production-rollout.md](sync-production-rollout.md)。要点:

- migration（0007・0008）を先に適用し、その後で Worker を deploy する。逆順にすると、Worker が存在しない列・table を読む。
- `SYNC_REQUIRE_REVISION` は、旧形式の client がいないと確認してから有効にする。
- rollback では Worker を戻す。schema は DROP しない。iOS は gate を off にする。
- **V20 は V19 に戻せない**。V20 で開いた store は V19 の build では開けない。

## 9. 残っているリスク

- 旧形式（base なし）の送信をする client が現れた場合、`SYNC_REQUIRE_REVISION` を設定するまでは、その client が無条件に上書きする（互換性のため）。現在の iOS は使っていない。
- server に旧形式で保存された record は、server の値のまま ack する（app が保持しない `title` / `completedAt` だけは空にして比べる）。そのため、この端末が補った値は、未同期として一度送られる。
- `undetermined` の Routine は、利用者が 設定 →「所有者が未確定のルーティン」で 1 件ずつ確認して「このアカウントのルーティンにする」を選んだときだけ、サインイン中の account のものになる（`RoutineOwnershipClaim`）。自動では決めない。変わるのは Routine と Step の owner だけで、Routine / Step の id、Step の `updatedAt`、その Routine を使った session（他 account・guest のものを含む）は変えない。他 account の session は引き続き送らない。選ばない限り、従来どおり同期しない。
- account を削除して痕跡がすべて消えた端末では、その account が使っていなかった Routine は guest と判定されうる。V20 以前から Routine は端末内で共有されていたため、新たに見えるようになる情報はない。
- 進行中の Routine の判定は `endedAt == nil` の session に絞ってから status を見る。進行中なのに `endedAt` が入っている session（server の異常データ）は、使用中とみなされない。

## 10. v1.2 の機能との整合性（2026-12-24、`main` = `6fc0f4e` で確認）

ローカルの Worker・D1（`server/scripts/local-sync-it-accounts.sh`）と単体テストで確認した。本番には触れていない。

- **バックアップ・復元**（`LocalBackupRestore`）:
  - 復元は追加だけで、現在の scope の記録として入れる。この account の `SyncTombstone`・outbox の delete にある id は戻さない（`aWorkoutThisAccountDeletedIsNotBroughtBack`）。
  - 復元した記録は新規として 1 回だけ送られ、同じファイルの再復元では何も追加・送信されない（`restoredWorkoutsAreSentOnceAndARepeatRestoreSendsNothing`）。
  - 入れ直した端末で復元してから初回 pull で同じ行が届いても、ack になり重複も競合も起きない（`aRestoreThenTheFirstPullOfTheSameRowsAgrees`）。
  - 他の端末で削除され、この端末がまだ tombstone を pull していない記録が復元で戻っても、server では復活しない。upload は conflict になり、ローカルの行は利用者が選ぶまで残り、再送しない（`aRestoredWorkoutTheServerAlreadyDeletedIsNotRevived`）。
  - 復元の `apply` と同期の適用はどちらも main actor 上の同期処理なので、途中で入れ替わらない。
  - **修正**: Step の `updatedAt` はバックアップに含まれず、復元時の保存で stamping が現在時刻を入れていた。routine 同期はこの値も比べるため、入れ直した端末で復元すると、すべての Routine が初回同期で競合になっていた。`BackupStep.updatedAt`（nil のときは書かない。既存ファイルの digest は変わらない）を追加し、復元の保存は sync の書き込みと同じく stamping を止めて行う（`aRestoredRoutineMatchesTheServersCopyAfterAReinstall`）。
    - 制約: `updatedAt` を持たない旧ファイル（この修正より前に作ったバックアップ）から復元した Routine は、server の copy と値が違うため、初回同期で競合になりうる。値がファイルにないので避けられない（バックアップは v1.2 で追加され、まだ一般公開していない）。
    - 新しいファイルを修正前の build で読むと、未知の項目を落として digest を計算するため「破損」として拒否される。何も書き込まないので安全側の失敗になる。
- **週間プランと削除済み Day の記録**: `SavedTrainingPlan`・`savedTrainingPlanId`/`planDayIndex`・`WeeklyPlanDayMemory` は端末内だけで、同期しない。Day の routine id は作成時と表示時に記録されるので、別の端末で Routine が削除され tombstone で消えても、過去の達成は残る。プランの削除は送信対象の項目を変えないので、再送は起きない。
- **履歴の編集・削除**: v1.2 の範囲に、終了済みの記録を削除する UI はない（§1 のまま）。今後追加する場合は、§3 のとおり同じ save で `SyncOutboxItem(.delete)` を積むこと。
- **自己ベスト・成長分析・Progressive Overload v2**: 記録を読んで計算するだけで、同期対象の model に書き込まない。同期で届いた記録は次の表示で再計算される。
- **アカウント間の分離**: バックアップは現在の scope の記録だけを書き出し、別 account のファイルは拒否する。account 削除の cleanup は復元前の自動コピーも消す（`LocalBackupSafetyCopies.removeAll`）。
- **既存の同期**（対象・対象外・競合・tombstone・オフライン・一時停止）: server 807 件、iOS の同期・account・バックアップ関連 11 suite と、ローカル Worker との E2E（一時停止中の server を含む）で確認した。

