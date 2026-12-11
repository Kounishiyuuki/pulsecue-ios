# V20 実機 migration: 準備と復旧手順

この文書は準備のための手順です。まだ実行していません。V20 build を install する作業は、別に承認を得てから行います。

## 前提

- V18・V19 のときは、署名済み build を `devicectl device install app` で上書きし、`devicectl device process launch` で起動しただけでした。事前にバックアップは取っていません。今回はバックアップを先に取ります。
- **V20 は V19 に戻せません**。V20 で開いた store は、V19 の build では開けません。戻す方法は「V19 を入れ直したうえで、バックアップを書き戻す」だけです。
- バックアップからの復旧手順は、**まだ実際に試していません**。下の「復旧」は手順の整理だけです。
- bundle id は `com.kounishiyuuki.pulsecue`。App Group は使っておらず、データはすべて app の data container にあります。

## 1. 現在の V19 build を特定する

```sh
xcrun devicectl list devices
xcrun devicectl device info apps --device <DEVICE> --bundle-id com.kounishiyuuki.pulsecue
```

- 表示された version と build 番号を記録します。
- V19 の build に対応する commit（V20 の前の `main`、`8ced68f`）から、同じ署名の build を作れることを確認しておきます。これが戻し先になります。

## 2. アプリを止める

- 端末で app switcher から PulseCue を終了します。
- 実行中の workout や休憩タイマーがないことを、先に確認します。
- 終了したことは次のコマンドで確かめます。PulseCue が一覧に出なければ止まっています。

```sh
xcrun devicectl device info processes --device <DEVICE> | grep -i "Pulse Cue"
```

- 止まった状態で取ると、SQLite の WAL / SHM も中身が揃った状態でコピーできます。

## 3. バックアップ（端末のデータは変更しません）

```sh
B=~/PulseCue-backups/v19-$(date +%Y%m%d-%H%M%S); mkdir -p "$B"
for d in "Library/Application Support" "Library/Preferences" "Documents"; do
  xcrun devicectl device copy from --device <DEVICE> \
    --domain-type appDataContainer --domain-identifier com.kounishiyuuki.pulsecue \
    --source "$d" --destination "$B/$d"
done
( cd "$B" && find . -type f -exec shasum -a 256 {} + | sort -k2 ) > "$B/SHA256SUMS"
```

バックアップに入るもの:

| 対象 | 場所（data container 内） |
|---|---|
| SwiftData store | `Library/Application Support/default.store`、`-wal`、`-shm`（3 つ揃いで1組） |
| Runner snapshot・rest snapshot | `Library/Application Support/RunnerState/*.json` |
| sync journal（ack・conflict・未解決） | `Library/Application Support/WorkoutSync/<account>.json` |
| UserDefaults | `Library/Preferences/com.kounishiyuuki.pulsecue.plist`（設定、Free Workout の draft、スコープ付きの各キー、移行の回答、最終確認 account） |

バックアップできないもの:

- **Keychain** にあるサインイン session。復旧したら、もう一度サインインします。
- 通知の予約。
- HealthKit 側のデータ。これは app の外にあり、migration では変わりません。

`SHA256SUMS` はバックアップ内のファイルの hash です。後で書き戻すときの照合に使います。

## 4. 件数と ID の比較

- バックアップの store（コピーした方）を、読み取り専用で開きます。

```sh
S="$B/Library/Application Support/default.store"
sqlite3 -readonly "file:$S?mode=ro" "SELECT 'routine',COUNT(*) FROM ZROUTINE UNION ALL SELECT 'step',COUNT(*) FROM ZSTEP UNION ALL SELECT 'session',COUNT(*) FROM ZSESSION UNION ALL SELECT 'result',COUNT(*) FROM ZSTEPRESULT;"
sqlite3 -readonly "file:$S?mode=ro" "SELECT hex(ZID) FROM ZROUTINE ORDER BY 1;" > "$B/routine-ids.txt"
sqlite3 -readonly "file:$S?mode=ro" "SELECT hex(ZID) FROM ZSTEP ORDER BY 1;" > "$B/step-ids.txt"
```

- 端末の store には直接触らず、必ずコピーしたものを使います。
- migration の後に同じ手順で 2 回目のコピーを取り、次を比べます。
  - 件数
  - ID の一覧（`diff`）
  - 既存の列（名前、順番、セット数、回数、休憩、メモ、superset、AtExecution）
- V20 で増える列は `ZOWNERACCOUNTID`、`ZOWNERSHIPRAW`、`ZUPDATEDAT` だけです。
  - Routine は 1 回目の起動で、account・guest・undetermined のどれかに分類されます。
  - Step の `updatedAt` は空のままです。
- 列の名前は Core Data が決めるので、実際の名前は `.schema ZROUTINE` で確認してから使います。

## 5. migration（承認を得てから）

1. V20 の署名済み build を install します。
2. 1 回だけ起動し、起動したことを確かめたら終了します。
3. 2 回目のコピーを取って、4 の比較をします。
4. Routine の一覧、Workout の履歴、Runner の再開を、画面で確認します。

## 6. 復旧（まだ試していない）

1. V19 の build（1 で特定したもの）を、もう一度 install します。
   - これで store が消えるわけではありません。V20 で開いた store が端末に残っているので、V19 は起動時に失敗するはずです。
2. 端末の data container を、バックアップで上書きします。
   - store・WAL・SHM は必ず3つ揃えて戻します。
   - 戻す前に `SHA256SUMS` を照合します。

```sh
xcrun devicectl device copy to --device <DEVICE> \
  --domain-type appDataContainer --domain-identifier com.kounishiyuuki.pulsecue \
  --source "$B/Library/Application Support" --destination "Library/Application Support"
```

3. `devicectl` で上書きできなかった場合に残る方法は、app を削除して入れ直すことだけです。その場合、端末のデータは戻せません。
4. 起動して、件数と画面を確認します。もう一度サインインします。

**この復旧は検証していません。** 本番の端末で V20 を入れる前に、データを消してもよい端末か simulator で、「バックアップ → V20 → V19 に書き戻す」を一度通しておくことを勧めます。
