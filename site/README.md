# 公開用ページ（GitHub Pages）

サポートページとプライバシーポリシーの公開用ソース。配信されるのは `index.html` / `support.html` / `privacy.html` / `style.css` の 4 つだけ（`.github/workflows/pages.yml`）。`Docs/` や repo の他のファイルは配信物に入らない。

- 運営者: 幸西優希（Yuuki Kounishi）、© 2026 Yuuki Kounishi
- 連絡先: `kounishi.dev@gmail.com`（つりめぐりのサポートページで公開済みの開発者用アドレスを共用）
- 制定日: **公開した日**。リポジトリでは `【未確定: 日付】` のままにしておき、公開の操作で入力する。

## 自動チェック（公開はしない）

`site/` を変える push / PR では `Pages` workflow の `check` job だけが動く。次のどれかがあれば失敗する。

- 制定日以外の `【未確定】`（`class="pending"`）
- `<script>` / `<iframe>`、`api_key`・`secret`・`token` という文字列
- 開発者用アドレス以外のメールアドレス
- 配信する 4 ファイルの欠落やシンボリックリンク

## 公開手順（ユーザー操作）

1. （初回のみ）GitHub の repo → **Settings → Pages → Build and deployment → Source** を **GitHub Actions** にする。
2. **Actions → Pages → Run workflow**。Branch は `main`、`effective_date` に公開日（例 `2026-12-20`）を入れて実行する。
3. 完了すると `https://kounishiyuuki.github.io/pulsecue-ios/` で公開される（`support.html` / `privacy.html`）。
4. 公開後、リポジトリの `privacy.html` の `【未確定: 日付】` を同じ日付に置き換える PR を出す。以後の再公開でも `effective_date` には同じ日付を入れる（制定日が変わらないようにするため）。

内容の根拠は `Docs/app-store-privacy-answers.md`（コードで確認した実挙動）。どちらかを変えたら両方を揃えること。
