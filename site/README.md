# 公開用ページ（GitHub Pages 用・**未公開**）

サポートページとプライバシーポリシーの公開用ソース。`index.html` / `support.html` / `privacy.html` / `style.css` の静的ファイルだけで、ビルド不要。

## 公開前にユーザーが埋めるもの

`【未確定: …】`（`class="pending"`）の箇所をすべて実在の情報に置き換える。**1 つでも残っていたら公開しない。**

```sh
grep -n 'class="pending"' site/*.html   # 何も出なければ公開できる
```

- 運営者名（個人名または屋号）、連絡先、制定日、著作権表記（年・権利者名）
- クラウド同期を v1.0 で提供するか（`privacy.html` §3 を残すか削除するか、`support.html` の機種変更の回答）

## 公開手順（ユーザー操作）

1. 上の項目を埋めて PR で main に入れる。
2. GitHub の Settings → Pages で、Source を「GitHub Actions」にするか、`site/` を配信する方法を選ぶ（repo の `Docs/` は大文字のため `/docs` 配信は使えない）。
3. 公開された URL を `Docs/app-store-listing-draft.md` のサポート URL / プライバシーポリシー URL と App Store Connect に入れる。

内容の根拠は `Docs/app-store-privacy-answers.md`（コードで確認した実挙動）。どちらかを変えたら両方を揃えること。
