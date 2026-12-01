# Live Activity（休憩タイマー）設計メモ

対象 Issue: #281。PR-3（基盤）で実装済みの内容と、PR-4 以降の予定を分けて記録する。
ホーム画面ウィジェットはまだ扱わない（必要になった時点で同じ extension に追加する）。

## 構成（PR-3 で実装済み）

| 項目 | 内容 |
| --- | --- |
| Extension target | `PulseCueWidgets`（Widget Extension、Live Activity のみ） |
| Bundle ID | `com.kounishiyuuki.pulsecue.PulseCueWidgets` |
| Deployment target | iOS 17.0（アプリと同じ） |
| Signing | アプリと同じ Automatic / Team |
| Info.plist | 生成（`GENERATE_INFOPLIST_FILE`）＋ `PulseCueWidgets/Info.plist` に `NSExtension`（`com.apple.widgetkit-extension`）だけを置く |
| アプリ側の設定 | build setting `INFOPLIST_KEY_NSSupportsLiveActivities = YES`（Debug / Release）。アプリの `Info.plist` は変更しない |
| App Group / entitlements | なし。extension はアプリのデータを読まず、表示に必要な値はすべて `ContentState` で受け取る |
| `NSSupportsLiveActivitiesFrequentUpdates` | 使わない。毎秒の更新をしないため不要 |

ファイル:

- `Shared/RestActivityAttributes.swift` — アプリと extension の両方に含める唯一の共有型
- `Pulse Cue/Services/RestLiveActivityCoordinator.swift` — アプリ側。ActivityKit adapter と coordinator
- `PulseCueWidgets/` — Lock Screen と Dynamic Island の表示

## Source of truth

休憩タイマーの正本は従来どおり。Live Activity は表示の写しにすぎない。

- Free Workout: `RestTimerStore`（`currentRest()`）
- Runner: `RunnerViewModel`（`liveActivityRest`、`phase == .rest` のときだけ値がある）

coordinator はこれらを読むだけで、タイマー、通知、snapshot、`RunnerPersistentState` を一切変更しない。
Activity の状態から Workout、Session、StepResult を復元しない。

## ActivityAttributes

```swift
RestActivityAttributes(kind: .runner | .freeWorkout, sessionId: UUID, restId: UUID)
ContentState(startedAt: Date, deadline: Date, exerciseTitle: String, isEnded: Bool)
```

- 1つの Activity は1つの休憩に対応する。`restId` は attributes に入っていて不変なので、新しい休憩は必ず新しい Activity になる。
- owner、account ID、メールアドレスは含めない。`sessionId` は照合用の不透明な値。
- サイズは 4 KB の上限に対して十分に小さい。

## 休憩の identity

- Free Workout: 既存の `Rest.token`（休憩ごとに新しくなる）。
- Runner: `RunnerViewModel.restIdentity`。`startRest` のたびに新しい UUID を割り当てる。±15 と通知の OFF / ON では変わらない。deadline や notification generation からは導出しない。
- **再起動をまたがない。** `RunnerPersistentState` に保存しないので、復元した休憩には新しい identity を割り当てる。前の process の Activity をこの休憩のものとみなすことはない。
- 外部操作（PR-4）で再起動をまたぐ identity が必要になった場合は、そのときに永続化を設計する。

## Coordinator の判断

- **表示する休憩**: Runner を優先する（Home の pill と同じ）。表示は原則1件。
  - Free Workout だけ → Free Workout / Runner だけ → Runner / 両方 → Runner
  - Runner が終わって Free Workout が残っている → Free Workout を新しい Activity で表示する
  - 表示していない側のタイマーと通知はそのまま動く
- **開始**: scope が確定していて（`.undetermined` ではない）、休憩が deadline 前で、`ActivityAuthorizationInfo().areActivitiesEnabled` が true のとき。
  - 開始に失敗した休憩は、次の foreground 復帰で1回だけ再試行する（1つの休憩につき最大2回。毎秒や無限の再試行はしない）。タイマーと通知は影響を受けない。
  - ユーザーやシステムが終了させた Activity は失敗とは扱わず、同じ休憩のあいだは作り直さない。
- **更新**: 同じ休憩の内容が実際に変わったとき（±15 による deadline など）だけ。時間の経過では更新しない。
- **終了**:
  - 休憩が deadline 前に消えた（休憩終了、−15 で0、Session の終了・破棄、scope 失効、次の休憩）→ `end(.immediate)`
  - 休憩が deadline 以降に消えた（自然終了、Runner の最後の休憩で Session が自動完了した場合を含む）→ `isEnded = true` の状態で終了し、`.after(now + 30秒)` で消す
  - 他の休憩に切り替わる場合は、自然終了でも `.immediate`（終了表示と新しい Activity が重ならないように）
  - `.default`（終了後最大4時間残る）は使わない
- **順序**: 1つの Activity への update と end は、Activity ごとの queue で発行順に実行する。逆順に完了することはない。
  - 古い Activity への操作は Activity の id で行うので、新しい Activity には届かない。
- **process 起動時**: 前の process が残した Activity はすべて `.immediate` で終了する（どの休憩のものか証明できないため）。
  - タイマー自身の保存状態から休憩が復元され、scope が確定した時点で、新しい Activity を作る。
  - scope が未確定、または保存状態を読めない間は、何も作らない。Workout とタイマーの保存状態は削除しない。
- **再評価のきっかけ**: Runner と `RestTimerStore` の変化（`objectWillChange` を受けて次の runloop で読む）、foreground 復帰、scope の変化。

## システムのカウントダウンとバックグラウンドの制約

- 残り時間は `Text(timerInterval:countsDown:)` と `ProgressView(timerInterval:countsDown:)` で描く。システムが描画するので、アプリが suspend していても進み、0:00 で止まる（負の値は出ない）。
- `staleDate` には現在の deadline を設定する。到達すると、システムはその Activity を古いものとして扱う（`isStale`）。**自動では終了しない。**
- アプリが suspend または kill されている間は、deadline になってもアプリの終了処理は動かない。
  - Activity は 0:00 を表示したまま残る。
  - 次にアプリが動いたとき（foreground 復帰や起動）に整理する。
  - Activity を終わらせるためだけに background mode や定期処理を追加しない。
- システムの上限: 有効期間は最長8時間、ロック画面には最長12時間残る（Apple の資料）。

## 表示（PR-3）

- 黒の背景にアイスブルー（`AppTheme.restIce` と同じ値を extension 側に複製）。
- Lock Screen: 60本の目盛りの円形時計とシステムの円形 progress、「PulseCue」、休憩中 / 休憩終了、種目名、大きな残り時間。
- Dynamic Island:
  - compact leading：小さな円形 progress
  - compact trailing：残り時間
  - minimal：小さな円形 progress
  - expanded：円形時計、残り時間、休憩中と種目名
- 操作ボタンは置かない（動かないボタンを出さない）。

## PR-4 以降（未実装）

- −15 / ＋15 / 休憩終了（`LiveActivityIntent`、アプリの process で実行される）
- 外部操作時の検証: kind、sessionId、restId、現在の scope。古い操作は拒否する。
- kill されたあとの操作: システムがアプリの process を UI なしで起動する。Runner の状態（今は SwiftUI の `StateObject`）を UI なしで復元できるかが課題。
- 再起動をまたぐ Runner の identity
- 円形時計のデザインの仕上げ
- App Group は原則不要の見込み。必要になった場合は着手前に確認する。

## 実機 QA 項目（未実施）

- Live Activity 対応端末、Dynamic Island 対応端末、iOS 17 の端末
- ロック画面、ホーム画面、StandBy
- background への移行、kill と再起動
- 休憩中の ±15、自然終了、手動終了、scope 変更
- 通知の OFF / ON、権限の拒否 / 再許可
- OS の通知と foreground の音・触覚の重複
- staleDate 到達後の表示
- 設定で Live Activity を無効にした場合、複数の Activity の整理
- 他のアプリと同時に表示したときの minimal 表示

## 参考（Apple）

- https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities
- https://developer.apple.com/documentation/activitykit/activitycontent/staledate
- https://developer.apple.com/documentation/activitykit/activityuidismissalpolicy
- https://developer.apple.com/documentation/appintents/liveactivityintent
- https://developer.apple.com/documentation/widgetkit/adding-interactivity-to-widgets-and-live-activities
