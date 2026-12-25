# Workout / Routine 同期: 本番反映の手順書

本番 D1・Worker・gate を変える各手順は、所有者が個別に承認してから行う。下の「現在の本番状態」がいま本番にあるもの、「今後必要な操作」がまだ行っていないもの。それより下の節は、そこに至るまでの手順と記録。

## 現在の本番状態（2026-12-16 時点、読み取りのみで確認）

確認に使った command（すべて読み取り専用、`server/` で `--config wrangler.api.jsonc`）: `deployments list`・`versions view <id> --json`・`d1 migrations list pulsecue-api --remote`。値は表示せず、allowlist は件数と QA account との一致だけを確かめた。

- **Worker**: version `aa3483d0-d8d6-4514-b2e4-9f8e03d95961` が 100%（2026-12-14 作成）。
- **D1**: remote は「No migrations to apply」。0007・0008 を含め、repo の migration はすべて適用済み。**再適用はしない**。
- **sync の変数**:
  - `SYNC_PAUSED=true`: すべての `/v1/sync/*` は `503 sync_paused`。
  - `SYNC_REQUIRE_REVISION=true`: base のない書き込みは拒否。**無効にしない**。
  - `SYNC_ALLOWED_USER_IDS`: 1 件で、QA account と一致。
- **iOS（main）**: 同期は `WorkoutSyncAvailability` の公開制御の内側。正式提供を承認するまで、App Store 版の build には同期スイッチがなく、同期もしない。DEBUG と内部 build（TestFlight・Xcode install）だけが同期を提供する（[workout-sync-design.md](workout-sync-design.md) の feature gate）。
- **整合性**: 本番の Worker と D1 は整合している。client の公開制御と server の停止・allowlist は互いに独立で、どちらか一方だけでは本番に同期は流れない。

## 今後必要な操作（未実行。それぞれ所有者の承認が必要）

1. **QA account での限定検証**: allowlist は QA account だけのまま、`SYNC_PAUSED` を外す（`--keep-vars`）。内部 TestFlight build と 2 台の実機で総合 QA を行う。
2. **段階的な拡大**: 結果を見て allowlist に内部 account を加える。監視項目は §7、中止条件は §8 を見る。
3. **一般提供**: 次の 3 つを行う。
   - `WorkoutSyncAvailability.generallyReleased = true` の build を出す。
   - その build の審査が通ってから、allowlist を外す。
   - `SYNC_REQUIRE_REVISION` は true のまま維持する。
4. **中止・rollback**: `SYNC_PAUSED=true` に戻す。client の公開制御は、次の build まで変えられない。

対象: migration 0007（workout の列追加）・0008（`routines` table）、#309（`SYNC_REQUIRE_REVISION`）、#311（routine 同期の Worker）、V20 の iOS client。

## 記録: 反映前の状態（2026-12-11 時点。上の「現在の本番状態」で置き換え済み）

- 認証: Wrangler 4.149.0 で OAuth ログイン済み（`wrangler whoami`）。
- **自動 deploy**: なし。dashboard の Settings → Build で Git repository が未接続、Production branch も未設定（所有者が確認）。repo の workflow も typecheck と test だけ。そのため main への merge は本番に反映されない。
- **本番 Worker**: 最新の deployment は version `ac3d6fa8-53a6-4d9d-8132-a20d89ce97ff`（2026-10-27、Source: Secret Change）。これが rollback 先になる。
  - Variables は `GOOGLE_AUDIENCE` だけ。`SYNC_REQUIRE_REVISION`・`SYNC_PAUSED`・`SYNC_ALLOWED_USER_IDS` は未設定。
- **本番 D1**: `d1 migrations list --remote` で、未適用は `0007_workout_record_fields.sql` と `0008_routine_sync.sql` の 2 件。0006 までは適用済み。
- **整合性**: 本番 Worker は 2026-10-27 の build で、0007・0008 を使う code（#308・#311）より前のもの。未適用の列や table を参照しないので、**現在の Worker と D1 は整合している**。
- **main の状態**: #309 と #311 は merge 済み。今の main を deploy すると 0007・0008 の列と table を使うので、**deploy の前に手順 2・3 が必須**。
- 確認に使った command（いずれも読み取り専用。`server/` で `--config wrangler.api.jsonc` を付ける）: `whoami`・`deployments list`・`versions view <id>`・`d1 migrations list pulsecue-api --remote`。
- #309 と #311 の衝突（`syncWorkouts.ts` の `reject`）は、#309 の `revisionRequiredResponse` を残し、#311 の `export function reject` を採る形で解決して merge 済み。

## 同期 gate の方針

- **現状**: gate は runtime 設定（既定 false）で、build 設定や server の値ではない。起動引数 `-workoutSync.enabled YES|NO` が最優先（argument domain だけを読み、保存された `workoutSync.enabled` は無視する）。引数がなければ、サインイン中の account について利用者が 設定 → アカウント の「クラウド同期」をオンにしたときだけ on（Release を含む全 build、account ごとに保存）。DEBUG build は開発者ツールのスイッチ（`workoutSync.debugEnabled`）でも on にできる。
- **注意**: この UI を含む build を配布すると、利用者は自分でオンにできる。本番を止めている間（`SYNC_PAUSED=true`、または allowlist 外）は、オンにしても `503 sync_paused` で何も保存されず、設定に「一時停止中」と出る。記録は端末に残り、再開後に同期する。
- **開発者・限定 account での検証**: 既存の仕組みを使う。起動引数で設定すると、UserDefaults の argument domain に入り、その起動のあいだだけ有効になる（保存されない）。
  - 例: `xcrun devicectl device process launch --device <DEVICE> com.kounishiyuuki.pulsecue -workoutSync.enabled YES`
  - 引数を付けずに起動すれば off に戻る。
  - 一般の利用者は、この引数を付けて起動できない。
  - 確認済み（Foundation 単体の probe）: 引数なしは false、引数ありは true（argument domain に `YES`）、もう一度引数なしで起動すると false。どの場合も persistent domain には書かれない。
  - local Worker で試すときは、DEBUG build に `-PulseCueAPIBaseURLOverride http://127.0.0.1:8799/` を付ける（#313）。loopback しか受け付けず、保存もされない。
  - Simulator での確認済み（#313）: ログインしていない状態では、gate が on でも off でも `/v1/sync` への要求は 0 件。終了後、gate の key は保存されていない。
  - 未確認: ログインした状態で gate を on にしたときの app 全体の同期。local Worker には Sign in with Apple でログインできないため。
  - **起動引数は端末単位の有効化で、account 単位ではない**。その端末でログインした account なら、どれでも同期する。限定検証で account を絞る方法は 6 を参照。
- **一般提供**: 判定を「build に埋めた既定値 on」に変える小さな変更を、独立した PR にする。on の後は、ログインすると自動で同期する。設定画面には、同期の状態と手動同期だけを出す。
- **障害時の停止**:
  - まず使えるのは Worker の rollback。
    - `revisionVersion` を返さない版に戻すと、client は `serverNotSupported` で送信を止める。
    - routine endpoint がない版に戻すと、client は workout だけを同期する。
  - server 側の停止スイッチ `SYNC_PAUSED`（Draft PR #312）。手順は「5b. SYNC_PAUSED」を参照。
- **gate を off にしても、ローカルの記録・journal・outbox は消さない**（gate は通信を止めるだけ）。

## 最終的な反映順序（2026-12-11 に整理。まだ実行していない）

前提: 本番は Worker version `ac3d6fa8-53a6-4d9d-8132-a20d89ce97ff`、0007・0008 は未適用、`SYNC_*` 変数は未設定、Workers Builds の Git 連携はなし。各手順は所有者が個別に承認してから行う。

1. **本番 DB の backup**（手順 1）。Time Travel の bookmark を記録し、export を repo の外に暗号化して保管する。
2. **0007・0008 の migration**（手順 2・3）。`migrations list --remote` で、2 件とも適用済みになったことを確認する。
3. **Worker の deploy。制限を最初から有効にして出す**。
   - 次の形で 1 回だけ実行する。
     `npx wrangler deploy --config wrangler.api.jsonc --keep-vars --var SYNC_ALLOWED_USER_IDS:<内部 user UUID のカンマ区切り>`
   - **`--keep-vars` は必須**。付けないと、Wrangler は「deploy 前に vars をすべて削除」する（`wrangler deploy --help` の記載）。本番の `GOOGLE_AUDIENCE` は dashboard で設定した変数なので消えてしまい、Google sign-in が止まる。
   - allowlist を同じ deploy で渡すので、新しい Worker が制限なしで動く時間はない。新しい Worker に合う client を持つ利用者がまだいない（gate は既定 off）が、念のため。
   - 慎重に進めるなら、最初は `--var SYNC_PAUSED:true` も付けて deploy する。疎通を確認してから、`SYNC_PAUSED` を外して限定同期を始める。
   - deploy 直後に確認すること:
     - dashboard の Variables に、`GOOGLE_AUDIENCE` と `SYNC_ALLOWED_USER_IDS` があること。
     - 認証なしの `GET /v1/sync/routines` が 401（`SYNC_PAUSED` 中なら 503）。
     - 一覧にない account の sync が 503 になること。
   - 戻すときは手順 9 の rollback。
4. **限定 account の allowlist**: 3 で設定済み。値の規則は手順 6 を参照（不正値なら全員拒否）。
5. **`SYNC_REQUIRE_REVISION`**（手順 5）。
   - 旧 client の有無を確認してから有効にする。gate を on にした端末が、すべて #308 以降の build であることが条件。
   - 変数を追加すると新しい version が作られる。その後も既存の変数が残っていることを確認する。
6. **限定同期の QA**（手順 6）。2 台以上の端末で、gate を on にして確認する。
7. **一般提供の判断**。
   - gate を既定 on にする小さな PR を出す。
   - allowlist を削除する前に、旧 client と監視項目（手順 7）を確認する。

## 0. 所有者が先に確認すること（Cloudflare dashboard）

1. **Workers Builds（Git 連携の自動 deploy）が `pulsecue-api` に設定されているか**。
   - Workers & Pages → `pulsecue-api` → Settings → Build。
   - repo の `.github/workflows/server-ci.yml` は typecheck と test だけで、deploy はしない。dashboard 側の設定は repo からは分からない。
   - 設定されている場合:
     - 対象 branch と build watch paths を確認する。
     - 「main への merge = 本番 deploy」になるので、下の順序を守れるよう、反映期間中は自動 deploy を止める。
   - **#308 は merge 済み**。自動 deploy があれば、0007 の列を使う Worker が既に本番で動いている可能性がある。その場合は手順 2 を先に確認する。
2. **本番 D1 の migration 状況**: `npx wrangler d1 migrations list pulsecue-api --remote --config wrangler.api.jsonc`。
   - 一覧を見るだけのコマンドで、D1 は変更しない。
   - どの番号まで適用済みかを記録する。
3. 現在の本番 Worker の version を記録する: `npx wrangler deployments list --config wrangler.api.jsonc`。rollback 先になる。
4. `SYNC_REQUIRE_REVISION` が未設定であることを確認する（Settings → Variables）。

## 1. backup

- Time Travel（D1 は 30 日分の時点復元ができる）: `npx wrangler d1 time-travel info pulsecue-api --config wrangler.api.jsonc` で現在の bookmark を記録する。
- export: `npx wrangler d1 export pulsecue-api --remote --config wrangler.api.jsonc --output pulsecue-api-<日付>.sql`。
  - 出力には利用者のデータが含まれる。repo の外で暗号化して保管し、commit しない。

## 2. 0007 を適用する（まだなら）

`npx wrangler d1 migrations apply pulsecue-api --remote --config wrangler.api.jsonc`

- 0007 は `ALTER TABLE ... ADD COLUMN` だけ。既存の行は変わらず、旧 Worker はこれらの列を読まない。
- 適用後、`migrations list` で 0007 が適用済みになっていることを確認する。

## 3. 0008 を適用する

- 同じコマンドで 0008 も適用される。0008 の中身は次のとおりで、旧 Worker はどれも参照しない。
  - `routines` table・index・trigger の作成
  - `user_storage_usage.routine_count` の追加（既定値 0）
- **0007 と 0008 は同じ工程で適用してよい**。どちらも追加だけで、既存の行・列を書き換えない。
- 失敗したときは apply を中止し、どの番号まで記録されたかを `migrations list` で確認する。D1 は migration ごとに記録する。

## 4. Worker を deploy する（#309・#311 を含む main）

- **前提: 2 と 3 が本番で適用済みであること**。列や table がないまま deploy すると、sync の endpoint が 500 を返す。
- `npx wrangler deploy --config wrangler.api.jsonc --keep-vars`（`--keep-vars` がないと、dashboard で設定した変数がすべて消える）。限定同期の段階では、上の「最終的な反映順序」の 3 の形で実行する。
- deploy 直後に確認すること:
  - 認証なしの `GET /v1/sync/routines` が 401 を返す（404 なら routine 同期の Worker になっていない）。
  - log に `sync_rejected` と 5xx が増えていない。

## 5. `SYNC_REQUIRE_REVISION` の有効化

有効にする条件（すべて満たすこと）:

- 本番で sync gate を on にした client が、すべて `baseChangeSeq` を送る版（#308 以降）である。
- 7 日間、log に `baseChangeSeq` のない upload が出ていない。
  - 確認方法: 一時的な log を足すか、`revisionRequired=false` のまま `sync_rejected` を監視する。
  - 現在の iOS は常に `baseChangeSeq` を送り、gate は既定で off。
- 有効化: Variables に `SYNC_REQUIRE_REVISION = "true"` を追加する。
- 戻すときは、この変数を削除する。

## 5b. SYNC_PAUSED（同期の停止スイッチ、#312）

- 停止: Variables に `SYNC_PAUSED = "true"` を追加する。値が厳密に `"true"` のときだけ止まり、`"TRUE"`・`"1"`・`"false"`・未設定では動き続ける。
- 停止中:
  - `/v1/sync/*`（workouts・routines の pull と upload）は `503 sync_paused`（`Retry-After: 300`）を返す。
  - body limit・session 確認・rate limiter より前に返すので、D1 は読まず、部分的な書き込みも起きない。認証なしの要求にも同じ 503 を返す。
  - ログイン、`/v1/me`、logout、account 削除は止まらない。
  - client は 503 を `.unavailable`（通信失敗）として扱う。pending・cursor・ack を残したまま backoff で再試行し、「同期済み」とは表示しない。
- 再開: 変数を削除する。client は次の再試行から通常どおり同期する。
- 停止中は、deploy 直後の確認（認証なしの `GET /v1/sync/routines` が 401）が 503 になる。確認は再開してから行う。
- 隔離環境での確認済み: local Worker（`--var SYNC_PAUSED:true`）で、停止中は 503 で D1 は変化なし。再開後は 401・200 で、pull の changeSeq は 1。

## 6. 限定 account での同期

1. V20 の build（gate off）を TestFlight で配る。
2. 内部の端末だけ gate を on にする。
   - gate は 設定 → アカウント の「クラウド同期」スイッチ（account ごと）、または起動引数で決まる。配布 build の利用者もスイッチを操作できるため、絞り込みは server 側（`SYNC_PAUSED` と allowlist）で行う。
   - 起動引数（`-workoutSync.enabled YES`）は Xcode や `devicectl` から起動した開発端末でしか使えず、TestFlight の端末では使えない。
   - **起動引数で絞れるのは端末で、account は絞れない**。account は server 側の `SYNC_ALLOWED_USER_IDS`（#312）で絞る。
     - 値は、許可する内部 user id（`users.id`）のカンマ区切り。
     - 一覧にない user の `/v1/sync/*` は `503 sync_paused` になる。client は「一時停止中」（`serverPaused`）として扱い、pending を残して `Retry-After` 後に再試行する。
     - **全員を許可するのは、変数が未設定のときだけ**。設定されている場合は、user UUID のカンマ区切りでなければならない。空文字・空白だけ・区切り文字だけ・空の要素・UUID でない要素が 1 つでもあると、一覧の user も含めて全員を拒否する（打ち間違いで全員に開かないため）。
     - 比較に使うのは `requireSession` で認証した user id だけ。client が送る値は使わない。
     - `SYNC_PAUSED = "true"` は allowlist より優先し、一覧の user も止める。
     - 判定は `requireSession` の後、user rate limiter の前。拒否された要求は token を使わず、同期データも書かない。
     - **一般提供の前に、この変数を削除する**。
3. 2 台以上の端末で、次を確認する。
   - Workout と Routine の往復
   - 競合
   - 削除
   - account の切り替え
   - account の削除
   - 進行中 workout の保留
4. 止めるときは gate を off にする。client は通信をやめ、端末内のデータはそのまま残る。

## 7. 監視項目

- 5xx の率と、`/v1/sync/*` の p95 latency。
- 429（`rate_limited`）の件数。client は backoff するので、同じ利用者から連続して出ていないかを見る。
- `sync_rejected`（`revision_required`・`malformed_request`）の件数。
- `user_storage_usage` の quota 超過（409）の件数。
- D1 の読み書きの量と storage。

## 8. 中止する条件

次のどれかに当てはまったら、まず `SYNC_PAUSED = "true"` で同期を止める（#312 が本番に入っていれば）。そのうえで、gate を off にして Worker を戻す。

- 5xx が、反映前より目に見えて増えた。
- 端末で記録が消えた、重複した、または別 account に見えた。
- conflict や未解決が、想定（同時編集）を超えて増えた。
- migration の適用が途中で失敗した。

## 9. rollback

- **Worker**: `npx wrangler rollback <手順 0-3 で記録した version>`。
  - `revisionVersion` を返さない版に戻すと、client は送信を止める。
  - `/v1/sync/routines` がない版に戻すと、client は workout だけを同期する。
  - どちらの場合も、記録は失われない。
- **DB**: 0007 の列と 0008 の table は **DROP しない**。旧 Worker はこれらを無視する。
  - 0007 以前の Worker の upsert は、旧来の列だけを `DO UPDATE SET` する。そのため、rollback しても新しい metadata（RIR、set type、drop の親、superset など）は消えない。
  - ただし、rollback 中に旧 Worker が旧来の列を更新すると、metadata はその更新に合わない古い値のまま残る。rollback 中は gate を off にして、新しい client からの書き込みを止めること。
  - **revision 必須化を外した場合のリスク**: `SYNC_REQUIRE_REVISION` を外すと、`baseChangeSeq` のない古い client の upload が、無条件に上書きとして受け付けられる。別の端末で書いた新しい記録が失われうる。外すのは、古い client がいないと確認できたときだけにする。
  - データが壊れた場合だけ、所有者の判断で Time Travel（`d1 time-travel restore`）を使う。restore はその時点より後の書き込みをすべて失う。
- **`SYNC_REQUIRE_REVISION`**: 変数を削除する。
- **iOS**: gate を off にする。V20 の store は V19 に戻せないので、iOS 側の rollback は build を戻すのではなく、gate を off にすることで行う。

## 10. 限定本番テストの実施手順（2026-12-25 に確定。まだ実行していない）

前提として、ローカルでの検証はすべて済んでいる（`main` = `3e65830`）。

- **iOS のローカル E2E**（#344）: 13 件すべて通過。
  - 対象: 2 端末の往復、競合、削除、停止中と再開、アカウントの切り替え、Worker に届かない状態からの復帰、401、Worker の再起動、再インストール後のバックアップ復元、旧バックアップの復元（競合はちょうど 1 件）、アカウント削除。
  - アカウント削除では、ローカル D1 に削除したユーザーの行が残らないことを SQL で確かめた。
- **server の allowlist**（`tests/api/syncPaused.test.ts`）: 30 件通過。
  - 空文字・空白だけ・`,` だけ・UUID でない値は、全員を拒否する。

**各手順は、所有者がその手順ごとに承認してから行う。** 1 つの承認で、次の手順まで進めない。

### 10.0 テスト用アカウント

- 実施条件:
  - 普段使うアカウントとは別の Apple ID を 2 つ用意する（T1 と T2）。
    - T1: 同期を確かめる側。
    - T2: allowlist に入れず、影響が出ないことを確かめる側。
  - 端末は 2 台（D1・D2）。両方に内部 TestFlight build（`generallyReleased = false`）を入れる。
- 手順:
  1. D1 で T1 に初めてサインインする。
  2. その直後に、T1 の `users.id` を調べる。
     - アプリには id を表示する画面がない。
     - 読み取り専用の SQL で、作成時刻がサインインの時刻と一致する行を 1 件だけ選ぶ（`SELECT id, created_at FROM users ORDER BY created_at DESC LIMIT 3`）。
     - 値は、allowlist に設定するときにだけ使う。報告やログには載せない。
  3. 現在 allowlist に入っている 1 件が、普段使うアカウントかどうかを確かめる。普段使うアカウントなら、T1 に入れ替える。
- 期待結果:
  - allowlist はちょうど 1 件で、T1 の UUID と一致する。
  - 確認は件数と一致だけで行い、値は表示しない。
- 停止条件: T1 の id を確かめられない。または、普段使うアカウントを使わないと進められない。

### 10.1 allowlist の外の利用者に影響しないこと（`SYNC_PAUSED` を外す前に行う）

- 実施条件: `SYNC_ALLOWED_USER_IDS` が T1 の 1 件だけであることを、`versions view` で確かめた（値は表示しない）。
- 守りが 2 重であることを確かめる:
  - App Store 版の build には同期の UI も通信もない（`generallyReleased = false`）。
  - server は、allowlist が空、または形式が誤っていれば、全員を拒否する。
- **全員に開くのは、変数が未設定のときだけ**。そのため:
  - `SYNC_PAUSED` を外す操作では、必ず `--keep-vars` を付ける。
  - 変更した直後に、`versions view` で allowlist の件数が 1 件であることを確かめる。
- 期待結果: D2 で T2 にサインインして同期をオンにすると、「一時停止中」と表示される。server には何も保存されない（T2 の `workout_sessions` は 0 件）。
- 停止条件:
  - allowlist が未設定、または 0 件になった。
  - T2 の同期が通った。
  - どちらかに当てはまったら、すぐ `SYNC_PAUSED = "true"` に戻す（10.7）。

### 10.2 `SYNC_PAUSED` を外す（allowlist は T1 だけ）

- 実施条件: 10.0 と 10.1 が済んでいる。§0 の rollback 先の version を記録してある。
- 期待結果:
  - 認証なしの `GET /v1/sync/routines` が 401 を返す。503 ではない。
  - T1 の端末で、設定に「同期済み」と表示される。
- 停止条件: 5xx が出る。または、T1 以外の要求が 200 を返す。

### 10.3 実機 2 台での確認（D1・D2 とも T1 でサインイン）

各項目の期待結果は、ローカル E2E で確かめたとおり。

| # | 操作 | 期待結果 |
|---|---|---|
| a | 初回同期: D1 で記録してから同期し、D2 で新規にサインインする | D2 に D1 の記録とルーティンが同じ件数で現れる。重複しない |
| b | 双方向: D2 で記録とルーティンを編集し、D1 で同期する | D1 に反映される |
| c | 競合: 機内モードの 2 台で同じセットを別々に編集してから、順に同期する | 後から同期した端末に競合が 1 件出る。どちらを選んでも、両端末が一致する |
| d | オフライン復帰: 機内モードで記録し、解除する | 解除後の同期で 1 回だけ届く。記録は消えない |
| e | 復元: D2 のアプリを削除して入れ直し、D1 のバックアップを復元してから同期する | 競合 0、重複 0（新しい形式のファイル）。旧形式のファイルなら、ルーティンの競合が 1 件出て解消できる |
| f | 進行中のワークアウト | 他方の端末からの変更は保留され、ワークアウトの完了後に反映される |

- 停止条件（§8 と同じ）: 記録が消えた、重複した、または別のアカウントに見えた。想定より多い競合が出た。5xx が増えた。

### 10.4 テスト用アカウントの削除（cascade の確認）

- 実施条件: 10.3 が済んでいる。**削除するのは T1 だけ**。普段使うアカウントは削除しない。
- 手順:
  1. 削除の前に、T1 の行数を数える。読み取りだけの SQL で、件数だけを見る（`workout_sessions`・`step_results`・`routines`・`user_storage_usage`）。
  2. D1 で 設定 → アカウントを削除 を行う。
  3. 削除の後に、もう一度数える。
- 期待結果:
  - T1 の行は、`users`・`sessions` を含め全テーブルで 0 件になる（ローカルの D1 で確認したのと同じ）。
  - D2 の同期は 401 になる。端末内の記録は残る。
  - ほかのユーザーの行数は変わらない。
- 停止条件: 行が残る。または、ほかのユーザーの行数が変わる。
  - その場合は `SYNC_PAUSED` に戻し、`account_deletions` の状態を調べる。
  - D1 Time Travel は所有者の判断で、最後の手段としてだけ使う。

### 10.5 終了条件

10.1〜10.4 がすべて期待どおりで、§7 の監視に異常がないこと。

- 異常の目安: 5xx がテスト前の水準のままでない。`sync_rejected` が想定外に出ている。
- 終わったら、次のどちらにするかを所有者が決める。
  - `SYNC_PAUSED = "true"` に戻す。
  - 内部アカウントに広げる（§「今後必要な操作」の 2）。

### 10.6 一般提供の前に必要なこと（別の承認と別の PR）

- `generallyReleased = true` に切り替える小さな PR を作る。
- App Privacy を更新する（`app-store-privacy-answers.md` の「同期を一般提供するときの差分」）。対象は、フィットネスのトレーニング記録と、ユーザーコンテンツ（ルーティン名・メモ）。
- プライバシーポリシー・掲載文・審査メモに、同期と保存先と削除方法を追記する。
- `PrivacyInfo.xcprivacy` を見直す。
- 審査が通ってから allowlist を外す。`SYNC_REQUIRE_REVISION` は true のまま維持する。

### 10.7 障害時の停止と復旧

- 停止: `SYNC_PAUSED = "true"`（`--keep-vars`）。すぐに効き、端末の記録は残る。
- 復旧:
  - 原因を直してから変数を削除する。
  - Worker の不具合なら、§9 の手順で rollback する。
  - DB には DROP も Time Travel もしない（データが壊れたときだけ、所有者が判断する）。
