# Live Activity（休憩タイマー）設計メモ

対象 Issue: #281。PR-3（基盤）と PR-4（外部操作・表示の仕上げ）で実装した内容と、未実装の内容を分けて記録する。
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

- `Shared/RestActivityAttributes.swift` — アプリと extension の両方に含める共有型
- `Shared/RestActivityIntents.swift` — ボタンの `LiveActivityIntent`（アプリと extension の両方に含める。実行はアプリの process）
- `PulseCueWidgets/RestActivityIntentHandler.swift` — extension 側の空の handler（コンパイル用。呼ばれない）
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
RestActivityAttributes(kind: .runner | .freeWorkout, sessionId: UUID, restId: UUID, presentationId: UUID)
ContentState(startedAt: Date, deadline: Date, exerciseTitle: String, isEnded: Bool)
```

- 1つの Activity は1つの休憩に対応する。`restId` は attributes に入っていて不変なので、新しい休憩は必ず新しい Activity になる。
- `presentationId` は Activity を request するたびに新しくなる（同じ休憩でも、再起動や scope の変更で作り直した Activity は別の値になる）。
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

## 外部操作（PR-4 で実装済み）

### Intent architecture

- `AdjustRestIntent`（±15）と `EndRestIntent`（休憩終了）。いずれも `LiveActivityIntent` で、システムがアプリの process で `perform()` を実行する。extension では実行されない。
- Intent が持つのは `kind`、`sessionId`、`restId`、`presentationId`（と秒数）だけ。どの値も信用せず、照合のためだけに使う。
- 流れ: `perform()` → `RestActivityIntentHandler`（MainActor）→ `RestLiveActivityCoordinator.perform(_:on:)` → 各タイマーの正規の経路
  - Free Workout: `RestTimerStore.adjust(by:sessionId:token:)` / `finish(sessionId:token:)`（アプリ内の ±15 / 休憩終了と同じメソッド）
  - Runner: `RunnerViewModel.performLiveActivityCommand` → 既存の `adjustRest(by:)` / `finishRest()`（アプリ内の ±15 / 休憩中の「休憩終了」と同じ遷移）
- 通知、snapshot の保存、Activity の更新は、それぞれのタイマーとアプリ内操作と同じ既存の経路で反映される。外部操作専用の休憩ロジックや timer engine はない。
- 操作は「Activity に表示された deadline」ではなく、その時点のタイマーの deadline に対して行う。

### 検証（すべて MainActor 上で、変更の直前に同期的に行う）

1. coordinator が起動済みで、scope が確定している（`.undetermined` ではない）
2. 秒数が ±15 のどちらか
3. `presentationId` が、いま表示している Activity のもの
4. その Activity を request したときの scope generation から変わっていない（A → B → A を含むすべての scope 変更で古い Activity を置き換える）
5. kind / sessionId / restId が、いま表示している Activity と、いま表示対象の休憩（Runner 優先）の両方に一致する
6. 休憩が deadline 前
7. 最後にタイマー自身が検証する
   - Free Workout: session、token、scope grant、期限
   - Runner: phase が rest、session、restIdentity、scope が session の owner に一致、期限

どれかが満たされなければ何も変更しない。拒否した操作で、他の休憩や Activity を終了することはない。
非同期の待ちを挟まないので、検証と変更の間に別の操作が割り込むことはない。

### 拒否される古い操作の例

- 手動終了・自然終了した休憩、同じ Session 内の前の休憩、別の Session、破棄済み Workout
- Runner と Free Workout の取り違え、Runner 優先の表示に切り替わったあとの Free Workout Activity からの操作
- scope 変更前（A → B → A を含む）の Activity からの操作、作り直された Activity からの操作
- deadline が偶然一致する別の休憩（deadline は照合に使わない）

### process の起動と kill / restart

- 休憩の状態、scope の確定、snapshot の復元、coordinator の起動は、すべて `ContentView` の `.task` で行われる。Intent のためにアプリが UI なしで起動された場合、この処理が走る保証はない。
- そのため、**coordinator が起動していない process では、すべての操作を拒否する。**
  - アプリが suspend されているだけの場合（通常の使い方）は process に状態が残っているので、操作できる。
  - kill されたあとに Activity のボタンを押した場合、操作は適用されない。アプリを開くと、起動時の照合で古い Activity は終了し、新しい Activity が作られて、そちらは操作できる。
- Runner の `restIdentity` は保存しない（`RunnerPersistentState` は変更していない）。再起動後の Runner の休憩と古い Activity を対応付けることはしない。
- **未実装（#281 に残す）:** kill 後の Activity からの直接操作。実現するには、UI なしでの scope 確定と休憩の復元、Runner の identity の永続化（`RunnerPersistentState` の変更）が必要で、事前の承認が必要。

### coordinator の変更

- Activity ごとの `presentationId` と、request したときの scope generation を保持する。
- end を queue に積んだ Activity について、まだ始まっていない update は送らない。実行中の update は待つので、順序は崩れない。

## 表示（PR-4 で仕上げ）

- 黒の背景にアイスブルー（`AppTheme.restIce` と同じ値を extension 側に複製）。
- Lock Screen: 60本の目盛りの円形時計とシステムの円形 progress、「PulseCue」、休憩中 / 休憩終了、種目名、大きな残り時間。下段に −15 / +15 / 終了。
- Dynamic Island:
  - compact leading：小さな円形 progress
  - compact trailing：残り時間
  - minimal：小さな円形 progress
  - expanded：円形時計、残り時間、休憩中と種目名、−15 / +15 / 終了
- 終了ボタンは右端に離して置き、文字付きで調整ボタンと区別する。
- ボタンは休憩中だけ表示する。`isEnded`（アプリが自然終了を反映済み）と `isStale`（deadline を過ぎたが、アプリがまだ反映していない）のどちらでも隠す。
- 0:00 のとき:
  - `isEnded`: 空のリング、「0:00」、「休憩終了」
  - suspend 中で `isEnded` が未反映の場合: システムのカウントダウンが 0:00 で止まり、リングも空になる（負の値は出ない）。staleDate に達するとボタンは消える。
- Runner のアプリ内の円形時計は、残り時間を「休憩の開始から現在の deadline まで」で割る（Live Activity と同じ分母）。
- VoiceOver:
  - ボタンのラベルは「休憩を15秒短縮」「休憩を15秒延長」「休憩を終了」
  - Lock Screen は「PulseCue 休憩中、種目名、残り …」または「休憩終了」と読む
  - リングは装飾として扱い、情報はテキストでも示す

## 実機 QA 手順（未実施）

前提: Dynamic Island 対応の iPhone（iOS 17 以上）。Xcode から Debug build をインストールする（Automatic signing）。

1. Free Workout で休憩を開始し、ホームに戻る。Dynamic Island を長押しして展開し、−15 / +15 / 終了を順に押す。アプリに戻り、残り時間と休憩の有無が一致していること。
2. 同じ操作を Lock Screen で行う。
3. Runner でも 1、2 を行う。最後のセットのあとの休憩で終了を押すと、Workout Completion になること。
4. 休憩中にアプリを kill し、Activity のボタンを押す。何も変わらないこと。アプリを開くと Activity が作り直され、新しい Activity では操作できること。
5. 通知 OFF / ON、Live Activity を設定で無効にした場合、OS の通知と音・触覚が重複しないこと。
6. staleDate に達したあとの表示（ボタンが消えること）、StandBy、minimal（別のアプリの Live Activity と同時に表示）、VoiceOver、Dynamic Type を確認する。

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
