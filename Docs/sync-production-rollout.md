# Workout / Routine 同期: 本番反映の手順書

この文書は手順の整理だけで、まだどれも実行していない。本番 D1・Worker・gate を変える各手順は、所有者が個別に承認してから行う。

対象: migration 0007（workout の列追加）・0008（`routines` table）、#309（`SYNC_REQUIRE_REVISION`）、#311（routine 同期の Worker）、V20 の iOS client。

## 現在わかっていること（2026-12-11 時点、読み取りのみ）

- 本番環境の状態は**まだ確認できていない**。この端末の Wrangler（4.149.0）の認証が期限切れで、対話できない環境では更新できなかったため（`wrangler whoami` が "Not logged in"）。
- 対話できる端末で `npx wrangler login` を実行した後、次の読み取り専用 command で確認する（いずれも `server/` で実行し、`--config wrangler.api.jsonc` を付ける）。
  - `npx wrangler whoami`
  - `npx wrangler deployments list`
  - `npx wrangler versions list`
  - `npx wrangler d1 migrations list pulsecue-api --remote`
- **#309 と #311 は textual に衝突する**（`server/src/api/routes/syncWorkouts.ts` の `reject` の宣言）。解決の仕方は、#309 の `revisionRequiredResponse` を残し、#311 の `export function reject` にすること。この解決を入れた tree で server 776/776 を確認済み。後に merge する方の PR で、同じ解決をする。

## 同期 gate の方針

- **現状**: gate は runtime 設定。`UserDefaults` の `workoutSync.enabled`（既定 false）で、build 設定や server の値ではない。切り替える UI はない。
- **開発者・限定 account での検証**: 既存の仕組みを使う。起動引数で設定すると、UserDefaults の argument domain に入り、その起動のあいだだけ有効になる（保存されない）。
  - 例: `xcrun devicectl device process launch --device <DEVICE> com.kounishiyuuki.pulsecue -workoutSync.enabled YES`
  - 引数を付けずに起動すれば off に戻る。
  - 一般の利用者は、この引数を付けて起動できない。
- **一般提供**: 判定を「build に埋めた既定値 on」に変える小さな変更を、独立した PR にする。on の後は、ログインすると自動で同期する。設定画面には、同期の状態と手動同期だけを出す。
- **障害時の停止**:
  - まず使えるのは Worker の rollback。
    - `revisionVersion` を返さない版に戻すと、client は `serverNotSupported` で送信を止める。
    - routine endpoint がない版に戻すと、client は workout だけを同期する。
  - 一般提供の前に、server 側の停止スイッチを独立した Draft PR で用意する。
    - Worker の変数（例: `SYNC_PAUSED="true"`）が設定されていると、`/v1/sync/*` が `503 sync_paused` を返す。
    - client は 503 を通信失敗として扱う。pending を残し、backoff で再試行し、「すべて同期済み」とは出さない。
- **gate を off にしても、ローカルの記録・journal・outbox は消さない**（gate は通信を止めるだけ）。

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
- `npx wrangler deploy --config wrangler.api.jsonc`（または承認済みの Workers Builds）。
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

## 6. 限定 account での同期

1. V20 の build（gate off）を TestFlight で配る。
2. 内部の account だけ gate を on にする。
   - 現在 gate は UserDefaults の `workoutSync.enabled` で、本番に切り替え UI はない。
   - 切り替え方法（debug メニューや remote 設定など）は、別途承認を得てから実装する。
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

次のどれかに当てはまったら、gate を off にして Worker を戻す。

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
