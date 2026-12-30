# App Store Connect 入力シート（1.2 アップデート）

App Store Connect にそのまま入力する値をまとめたもの。2026-12-18 時点の `main` の挙動と、クラウド同期を**提供しない** build（`generallyReleased = false`）を前提にしている。同期を提供すると決めた場合は、末尾「同期を提供する場合の差分」を適用する。

**既存 App のアップデートとして出す**（新規 App は作らない）。App Store ID `6827976006`、Bundle ID `com.kounishiyuuki.pulsecue`、1.1 は build 3。今回は **1.2（build 4）**。App 本体と Widget の `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` を揃えてある。upload 前に、App Store Connect の TestFlight で build 4 が未使用であることを確認する（2026-12-31 に API で確認: 既存は 1.0 (1)・1.0 (2)・1.1 (3) のみ）。

根拠: 掲載文 `app-store-listing-draft.md`、App Privacy `app-store-privacy-answers.md`、公開ページ `site/`。

---

## 1. App 情報

| 項目 | 入力値 |
|---|---|
| 名前 | `PulseCue` |
| サブタイトル | `使えるマシンで組む筋トレ記録` |
| プライマリカテゴリ | ヘルスケア／フィットネス |
| セカンダリカテゴリ | ライフスタイル（任意） |
| 著作権 | `© 2026 Yuuki Kounishi` |
| サポート URL | `https://portfolio-6grb.vercel.app/pulsecue/support`（登録済み。変更しない） |
| プライバシーポリシー URL | `https://portfolio-6grb.vercel.app/pulsecue/privacy`（登録済み。変更しない。内容は `site/privacy.html` に合わせて portfolio 側で更新する） |
| マーケティング URL（任意） | 入力しない |
| 価格 | 無料（2026-12-18 確定）。App 内課金なし |

## 2. プロモーションテキスト

```
ジムにある「使えるマシン」からその日のメニューを組み、種目・セット・休憩・記録までを一画面で。データは端末内に保存。ログインは任意です。
```

## 3. 説明

`app-store-listing-draft.md` §3 の本文をそのまま使う（550 字）。

## 4. キーワード（69 字）

```
筋トレ,トレーニング,記録,ワークアウト,ジム,マシン,メニュー,休憩タイマー,インターバル,フィットネス,セット,ルーティン,運動,ログ
```

## 5. このバージョンの新機能

`app-store-listing-draft.md` §5 の本文。

## 6. スクリーンショット

- 必須サイズ: iPhone 6.1"（Dynamic Island 中）。1206×2622、JPEG、アルファなし。
- 任意: iPhone 6.9"（1320×2868）。入れない場合は App Store Connect が縮小して使う。
- ファイル: `~/PulseCue-release-assets/screenshots-20261217-40732d5plus/iphone-6.1/` と `iphone-6.9/`（repo 外）
- 並び順: `01-home` → `02-weekly-plan` → `03-runner-active` → `04-nutrition` → `05-progress` → `06-my-gym`。`07` と `08` は予備。
- iPad: 不要（iPhone 専用）。

## 7. 年齢レーティング

`app-store-listing-draft.md`「年齢レーティング回答案」の表のとおり。「Health or Wellness Topics」だけを「あり（Frequent）」、それ以外はすべて「なし」。区分は App Store Connect の算出結果を使う。

## 8. App のプライバシー

**データを収集しますか？ → はい**

| データタイプ | 用途 | ユーザーに紐付け | トラッキング |
|---|---|---|---|
| 連絡先情報 › メールアドレス | App の機能 | はい | いいえ |
| 識別子 › ユーザ ID | App の機能 | はい | いいえ |
| その他のデータ › その他のデータタイプ（端末名） | App の機能 | はい | いいえ |

上記以外はすべて「収集しない」。公開中の 1.0 と同じ 3 項目。OFF へのバーコード照会を申告しない理由は `app-store-privacy-answers.md` §6。`PrivacyInfo.xcprivacy` も同じ 3 項目。

## 9. App Review に関する情報

- サインインが必要: **いいえ**（ゲストで全機能を使える）
- 連絡先: 幸西優希 / `kounishi.dev@gmail.com` / 電話番号は**ユーザーが入力**
- メモ:

```
PulseCue はローカルファーストの筋トレ記録アプリです。ログインは任意で、
サインインしなくてもすべての機能を利用できます。審査用アカウントは不要です。

■ 主要機能への到達
1. 起動後、サインイン画面で「ゲストで続ける」を選ぶと、すぐに利用できます。
2. 「トレーニング」タブでルーティンを選ぶと、ワークアウトを開始できます。
   ランナーで種目・セット・休憩を進めます。
3. 「トレーニング」タブ →「その他の機能」→「マイジム」で使えるマシンを登録し、
   「週間プラン」で1週間のプラン候補を作成できます。
4. 「栄養」タブ →「食事を記録」から、手入力またはバーコードで食事を記録できます。

■ サインイン（任意）
「マイページ」→「アカウント」から Apple または Google でサインインすると、
PulseCue アカウントが作成されます。キャンセルしてもゲストのまま使えます。
記録はこの端末に保存されます。このバージョンではクラウド同期を提供していません。

■ アカウントの削除
「マイページ」→「アカウント」→「アカウントを削除」から、アプリ内で削除できます。
サーバー上のアカウント情報を削除し、Apple でサインインしていた場合は連携も解除します。

■ 権限
- カメラ: 食品のバーコードと栄養表示の読み取りに使います。画像は保存・送信しません。
  バーコードの番号で、公開の食品データベース Open Food Facts を照会します。
- 位置情報: 「近くのジム」を探すときだけ、Apple マップの検索範囲の中心として使います。
  PulseCue のサーバーには送らず、保存もしません。
- ヘルスケア: 許可された場合に、体重と睡眠を読み取って入力の補助に使います。

■ オフライン
ワークアウトの作成・実行・記録は、ネットワークに接続していなくても行えます。
```

## 10. 同期を提供する場合の差分

同期を提供すると決めた場合（`generallyReleased = true` の build）だけ適用する。

- App のプライバシーに 2 行追加: フィットネス › フィットネス、ユーザーコンテンツ › その他のユーザーコンテンツ（どちらも App の機能・紐付けあり・トラッキングなし）。`PrivacyInfo.xcprivacy` にも追加する。
- 説明の「現時点でクラウド同期・バックアップはありません」と、審査メモの「このバージョンではクラウド同期を提供していません」を書き換える。
- 公開ページ（`site/`）は同期がある場合も書いてあるので、変更は不要。

## 11. 入力前に残っていること

- [ ] 登録済みの Vercel のポリシー／サポートページを `site/privacy.html`・`site/support.html` の内容に更新する（portfolio repo 側。連絡先は `kounishi.dev@gmail.com`、制定日は公開日）。
- [ ] 実機 QA の後、1.2 (4) の Archive を作り、TestFlight に upload する。
- [ ] 審査用の電話番号、配信国（**ユーザーが App Store Connect で入力**）。価格は無料で確定。
- [ ] App Store Connect の既存 App に新しいバージョン「1.2」を追加し（ユーザー操作）、build 4 を選ぶ。同期を提供しない build なので、App のプライバシーは 1.1 と同じ回答で変更不要。輸出コンプライアンス（下記）は build ごとに回答する。

### 輸出コンプライアンス（暗号化）
通信は Apple 標準の HTTPS（URLSession）だけで、独自の暗号化はない。CryptoKit は Sign in with Apple の nonce のハッシュ（SHA-256、`Auth/AppleSignInNonce.swift`）にだけ使っていて、認証目的のため免除の範囲（**前提**: 最終判断は Apple の質問文に沿ってユーザーが行う）。App Store Connect の質問には「標準の暗号化のみ（免除対象）」で答える想定。Info.plist に `ITSAppUsesNonExemptEncryption` はなく（Info.plist は変更しない方針）、upload のたびに App Store Connect で同じ回答をする。

### OpenFoodFacts の利用目的の届出（任意）
- 必要性: 読み取りだけの利用では**不要**（OFF の /data ページ: "not mandatory, but we would very much appreciate it"）。書き込み API を使う場合だけ必須。
- メリット: OFF がアクセス元を識別できるので、アクセスが急に増えたときに誤って遮断される可能性を減らせる。User-Agent に連絡先を入れたので、問題があれば OFF から連絡が来る。
- 推奨: 公開前に一度出しておく（費用も義務もない）。出すのはユーザー（フォーム: https://forms.gle/hwaeqBfs8ywwhbTg8 、または reuse@openfoodfacts.org）。
