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
- **再起動をまたぐ（cold start 対応）。** Runner の identity と開始時刻は `RunnerPersistentState` に optional の `restIdentity` / `restStartedAt` として保存する（休憩中だけ。SwiftData schema は変えない）。
  - `startRest` で新しい identity を作り、同じ同期処理の中で `saveState()` する。Activity の request はそのあとの refresh で行われるので、保存より前に Activity ができることはない。
  - ±15 と通知の OFF / ON では identity を変えず、既存の `saveState()` でそのまま保存される。
  - 手動終了、自然終了、Session の終了・破棄では phase が変わるか state が消えるので、その identity の休憩は復元されない。
  - 復元では保存された identity だけを使う。旧データ（identity なし）は新しい identity を割り当て、すぐ保存する。古い Activity の identity を推測して補うことはしない。
  - UserDefaults への書き込みがディスクに耐久的に残るとは仮定しない。古い state が残った場合は、deadline の不一致か binding の不一致で操作を拒否する（下記）。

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
- **process 起動時**: 「起動時の照合」（下記）で、前の process の Activity を最大1件だけ採用し、それ以外を `.immediate` で終了する。照合が終わるまでは何も request せず、ボタンも受け付けない。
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
- deadline が偶然一致する別の休憩（休憩の識別に deadline は使わない。cold start の採用では、identity が一致したうえでの追加条件としてだけ使う）

### process の起動と kill / restart（cold start 対応）

#### UI に依存しない共有初期化（`AppRuntime`、`Pulse_CueApp.swift`）

- `AppRuntime.shared` が `ModelContainer`、`SettingsStore`、`RunnerViewModel`、`ServerAccountStore`、`WorkoutDataScopeResolver` を1つずつ持つ。`Pulse_CueApp.init` も Intent もこれを使うので、container や ViewModel が2つできることはない。UI test 用の in-memory 判定もここに移した。
- `wire()`（同期、process で1回）: Runner の `configure`、`RestTimerStore.observe`、scope の変化に Runner の `applyScope` を登録、`coordinator.start`。登録順により、scope が変わるたびに Free Workout と Runner が自分の保存状態を復元してから coordinator が照合する。
- `restoreAccount()`: account の restore を1回だけ行う `Task` を、最初に呼んだ側が作り、後から来た側も同じものを待つ（single-flight）。待つのをやめた側が cancel することはない。
- `ContentView.task` は `wire()` と `restoreAccount()` を呼ぶだけになった。seed と Runner の表示同期、`authSession.restoreLinkedAccount()` は従来どおり `ContentView` に残る。

#### Intent の待機

- `RestActivityIntentHandler` は `AppRuntime.shared.prepareInBackground()`（wire と restore の開始）を呼んだあと、coordinator の照合完了を **最大 5 秒** 待つ。5 秒はアプリが決めた待機時間で、Apple が保証する実行時間の上限ではない。
- 時間内に照合が終わらなければ拒否して return する。共有の初期化はそのまま続き、通常の起動は普通に完了する。timeout した Intent が後から操作を適用することはない（変更は待機のあとの同期処理だけで行う）。
- 照合が終わったら、MainActor 上で従来の検証（下記）をすべてやり直してから既存の経路で操作する。
- 失敗は Intent ごとに独立している。restore の結果がその process で scope を確定できなくても、次の Intent や次の起動は改めて判断する。

#### 認証と offline fallback

- 外部操作は、この起動で owner を確認できた場合だけ受け付ける（`WorkoutDataScopeResolver.isOwnerVerified`）。
  - 受け付ける: `/me` 成功（`.authenticated`）、token なし（`.guest`）、account 機能なしの build（`.notConfigured`）。
  - 拒否する: token はあるが通信に失敗、Keychain を読めない（初回 unlock 前を含む）。どちらも `.unreachable` で、scope は最後に確認できた account になる。Workout の表示と復元は従来どおり続くが、外部操作は拒否する。
  - scope 未確定（`.unresolved`、`.restoring`、`.signingIn`、`.localCleanupFailed`、削除待ちの account）は従来どおり拒否する。
  - token 失効と logout は `.guest` になり、guest の scope で判断される（account の保存状態は読まれない）。
- 判定は process ごとに1回。account の restore は process で1回だけ（single-flight）で、`.authenticated` になったあとは通信が切れても状態は変わらない（`ServerAccountStore` は restore とサインイン以外で `.unreachable` に移らず、`holdsSession` の間は上書きしない）。そのため、この process で確認済みなら、通信切断後も Activity のボタンは使える。毎回の操作に通信は要求しない。
- 逆に、起動時に offline だった process（`.unreachable`）は、その process の間ずっと拒否する。以前の process の確認結果は持ち越さない。アプリ内のボタンと Workout の復元は通常どおり使える。
- logout（`.guest`）、account の変更、cleanup の失敗（`.localCleanupFailed`）、削除待ちは、scope の変更として binding を同期的に消すので、変更前の Activity は以後拒否される。token の失効がわかるのは次の restore（次の process）。
- ネットワーク障害を理由に、Workout、Runner の保存状態、snapshot を削除することはない。

#### 起動時の照合（`reconcileIfPossible`）

1. scope が確定するまで待つ。その間は Activity を採用も終了もせず、ボタンは拒否する。
2. Free Workout と Runner がそれぞれ保存状態から休憩を復元する（`wire()` の登録順）。
3. 表示すべき休憩（Runner 優先）を決める。
4. 次の条件をすべて満たす Activity を1件だけ採用する。
   - owner が確認済み
   - binding（下記）があり、その kind / sessionId / restId が表示すべき休憩と一致
   - その休憩を指す active な Activity がちょうど1件で、その id と `presentationId` が binding と一致
   - Activity の表示中の deadline が、保存された deadline と 1 秒未満の差
     - 厳密な一致にしない理由: ActivityKit は content state を自前で serialize して保持し、その精度は文書化されていない。保存側も Runner（UserDefaults の JSON）と Free Workout（snapshot）で経路が違う。端数の丸めで正当な Activity を終了させないための幅。
     - 1 秒あっても古い状態と取り違えない理由: 調整は 15 秒単位なので、±15 前後の状態は必ず外れる。加えて binding、restId、presentationId、active な候補が1件であることも必要。
     - 照合は採用の判断にだけ使う。Intent の操作は常に source of truth（Runner / `RestTimerStore`）の現在の deadline に対して行い、Activity の値は使わない。
5. 採用した Activity 以外はすべて `.immediate` で終了する。採用しなければ binding も消す。
6. 以降は通常の refresh。採用した Activity はそのまま更新され、ボタンも使える。

- Activity からは何も復元しない。採用は、保存済みのタイマー状態との照合にだけ使う。
- scope が 20 秒たっても確定しない場合、前の process の Activity を終了する（種目名が Lock Screen に長く残らないように）。scope があとで確定すれば、休憩には新しい Activity が作られる。この 20 秒は Intent の 5 秒とは別で、Intent の timeout で Activity を終了することはない。

#### presentation binding（`RestActivityBinding`）

- 保存先: UserDefaults の `liveActivity.rest.binding`（新しいファイルではない）。version 1。中身は Activity の id、`presentationId`、kind、sessionId、restId だけ。owner、account ID、種目名、時刻は含めない。
- 書き込み順: Activity の request が成功した直後に保存する（存在しない Activity を指すことはない）。表示中の Activity が変わる瞬間（新しい休憩、終了、scope の変更、Runner 優先への切り替え）に、end を queue に積む前に同期的に消す。
- Free Workout の snapshot が置き換えも削除もできなかった場合（`RestTimerStore.onUntrustedSnapshot`）は、Free Workout の binding を同期的に消す。表示中の Activity はその process では使えるが、次の process では採用されない。
- binding がないことは、操作を許す根拠にならない。採用には binding があることが必要。
- 再起動をまたぐ A → B → A: B に変わった時点で A の Activity の binding が消え、A に戻ると新しい Activity が binding される。古い Activity の end が届く前に process が終了しても、古い Activity は binding と一致しない（または同じ休憩を指す Activity が2件になる）ので採用されない。owner、restId、deadline が一致していても拒否される。

#### 途中で process が終了した場合

| 終了した時点 | 次の起動での結果 |
|---|---|
| identity の保存前 | 休憩自体が保存されていない。Activity も未作成。 |
| 保存後、Activity の request 前 | 休憩は復元され、新しい Activity が作られる。 |
| request 後、binding の保存前 | binding がないので採用されず終了し、作り直す。 |
| deadline 変更の保存前（±15） | 保存も Activity も古いまま一致するので採用される。±15 は失われ、アプリ内でも適用されていない状態。 |
| deadline 変更の保存後、Activity の update 前 | deadline が一致しないので採用せず、作り直す。 |
| 手動終了の保存前 | Runner は休憩のまま、Free Workout は snapshot が古いまま残る。binding も残るので採用される（終了は適用されていない状態と一致）。 |
| snapshot の削除失敗後 | binding が消えているので採用されない。休憩はタイマーとして戻る（#278 の制約）。 |
| scope 失効後、Activity の end 前 | binding が消えているので採用されない。 |
| presentation の置き換え途中 | 新旧の Activity が同じ休憩を指せば2件になって採用しない。古い方だけが残れば binding と一致せず採用しない。 |
| UserDefaults に古い state が残った | deadline か identity が一致しなければ拒否。保存と Activity の両方が古いまま一致する場合は、同じ休憩の同じ表示として採用される。 |

- 限界: binding と Runner の state はどちらも UserDefaults にある。`set` / `removeObject` はディスクへの書き込み完了を保証しない（cfprefsd が非同期に書く）。電源断に限らず、通常の process 終了や OS の終了の直後でも、binding の削除が永続化されていない可能性は否定できない。その場合に古い Activity が採用されうるのは、さらに Free Workout の snapshot の置き換えと削除の両方に失敗していて、かつ binding・休憩の identity・deadline がすべて一致するときだけ。この組み合わせまでは保証しない（tombstone などの追加はしていない）。

#### OS の状態ごとの扱い

- foreground / background で動作中 / suspend: process に状態が残っているので、照合は済んでいて、そのまま検証して操作する。
- OS による終了、force quit、端末の再起動: OS が Intent のために process を起動した場合だけ、上記の cold start の経路で動く。OS が Intent を実行するかどうかはアプリ側では保証できない。force quit 後や再起動後の挙動は実機で確認する必要がある。
- device locked: Keychain（`AfterFirstUnlockThisDeviceOnly`）と snapshot（`completeUntilFirstUserAuthentication`）は初回 unlock 後なら読める。
- 初回 unlock 前（protected data が使えない）: Keychain を読めないので owner を確認できず、拒否する。snapshot も読めない。
- ログには拒否の理由の種類だけを出し、account ID、token、種目名は出さない。

### coordinator の変更

- Activity ごとの `presentationId` と、request したときの scope generation を保持する。
- 表示中の Activity を `RestActivityBinding` として保存し、cold start で照合する（上記）。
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
- 調整ボタンは「−15秒」「+15秒」と単位まで表示する（アプリ内の Runner / Free Workout も同じ）。VoiceOver は「休憩を15秒短縮」「休憩を15秒延長」。
- リングの向き: 12時を起点に、消化済みの部分が時計回りに広がる（残りの青い弧は12時で終わる）。システムの `ProgressView(timerInterval:countsDown:)` は終端が反時計回りに戻るため、リングだけを `scaleEffect(x: -1)` で左右反転している。テキストやボタンは反転しない。毎秒の update はしない。アプリ内の `RestTimerDial` は `trim(from: 1 - fraction, to: 1)` で同じ向き。
- ボタンは休憩中だけ表示する。`isEnded`（アプリが自然終了を反映済み）と `isStale`（deadline を過ぎたが、アプリがまだ反映していない）のどちらでも隠す。
- 0:00 のとき:
  - `isEnded`: 空のリング、「0:00」、「休憩終了」
  - suspend 中で `isEnded` が未反映の場合: システムのカウントダウンが 0:00 で止まり、リングも空になる（負の値は出ない）。staleDate に達するとボタンは消える。
- Runner のアプリ内の円形時計は、残り時間を「休憩の開始から現在の deadline まで」で割る（Live Activity と同じ分母）。
- VoiceOver:
  - ボタンのラベルは「休憩を15秒短縮」「休憩を15秒延長」「休憩を終了」
  - Lock Screen は「PulseCue 休憩中、種目名、残り …」または「休憩終了」と読む
  - リングは装飾として扱い、情報はテキストでも示す

## Simulator での cold start 検証（実施済み、2026-12-03）

環境: iPhone 17 Pro Simulator（iOS 26）、Debug。commit しない一時的な UI test から操作した。休憩を開始し、Home へ移り、`XCUIApplication.terminate()` で process を終了してから、通知センターに残った Activity のボタンを springboard 経由で押した。

| 操作 | Free Workout | Runner |
|---|---|---|
| +15 | 1:44 → 3.7 秒後に 1:55（反映） | 1:46 → 15.8 秒後に 1:45（反映）、アプリを開くと 96 秒 |
| −15 | 1:34 → 15.7 秒後に 1:03（反映） | 1:23 → 15.8 秒後に 0:52（反映）、アプリを開くと 43 秒 |
| 終了 | Activity が消え、アプリの休憩もなし | Activity が消え、Runner は次のセット（「このセットを完了して休憩へ」）に戻った |

- ログ: 毎回 `launchd_sim` に `Successfully spawned Pulse Cue[...] because launch job demand`（初期状態は `BG-Interactive`、scene なし）、続いて `Action finished running ... AdjustRestIntent / EndRestIntent`、アプリの process から既存 Activity の id に対する `Updating activity`。`Rest button refused` は出ていない。Activity は作り直されず、既存のものが採用された。
- 初回だけ Lock Screen に「ライブアクティビティの許可を継続しますか?」が重なり、そのときの +15 は反映を確認できなかった。許可後は上記のとおり。
- 区別: ここで確かめたのは「simctl / XCTest による process 終了」だけ。App Switcher からの force quit、メモリ負荷による OS の終了、端末の再起動は Simulator では確認していない。実機の force quit とは等価として扱わない。
- 未確認: Runner の最後の休憩を終了したときの Session 完了（unit test でのみ確認）、offline / Keychain 不可の状態での cold start。

## 休憩終了の音・通知（実機 QA の調査結果）

- OS の休憩終了通知は「設定 → 休憩終了の通知」が ON で、通知が許可されている場合だけ予約される。`settings.notificationsEnabled` の初期値は OFF（新規 install では未設定 = OFF）。
- 2026-12-03 の実機（新規 install）の UserDefaults を読むと `settings.notificationsEnabled` は未設定だった。background で通知が来なかったのはこのため（実装の不具合ではない）。
- アプリ内の音・触覚（`settings.soundEnabled` / `hapticsEnabled`、初期値 ON）は、アプリが deadline をまたいで foreground にいた場合だけ一度鳴る。background で迎えた終了は通知の役目。
- 音は `AudioServicesPlaySystemSound(1104)`（短いクリック音）で、消音モードでは鳴らない。触覚は `UINotificationFeedbackGenerator`。
- 自然終了では予約済み通知を取り消さない（#283）。手動終了と −15 で 0 になった場合は取り消す。外部操作（cold start を含む）で deadline が変わると、通知が ON なら再予約する。

実機での確認手順:
1. アプリの「設定」で休憩終了の通知を ON にし、許可ダイアログで許可する。
2. iOS の 設定 → 通知 → PulseCue で「通知を許可」がオン、ロック画面とバナーが有効なことを確認する。
3. 集中モードがオフ（または PulseCue を許可）で、消音スイッチがオフであることを確認する。
4. 休憩を開始してホームに戻り、自然終了まで待つ → 通知が届く。foreground のまま待つ → 音と触覚が一度。

## 実機 QA 手順（未実施）

準備:
1. worktree `PulseCue-live-activity`（branch `feature/live-activity-controls`）の `Pulse Cue.xcodeproj` を Xcode で開く（`PulseCue.xcodeproj` ではない）。
2. scheme `Pulse Cue`、実行先に接続した iPhone を選ぶ。
3. Signing & Capabilities で、`Pulse Cue` と `PulseCueWidgets` の両 target が同じ Team で Automatic signing になっていることを確認する（設定は変えない）。
4. ⌘R でインストールして起動する。
5. Console.app で端末を選び、`subsystem:PulseCue category:RestActivityIntent` と、プロセス `Pulse Cue` の起動ログで絞り込む。拒否時だけ `Rest button refused: ...` が出る。成功時はアプリのログは出ないが、アプリの起動と Activity の更新で確認できる。

前提: Dynamic Island 対応の iPhone（iOS 17 以上）。Xcode から Debug build をインストールする（Automatic signing）。

1. Free Workout で休憩を開始し、ホームに戻る。Dynamic Island を長押しして展開し、−15 / +15 / 終了を順に押す。アプリに戻り、残り時間と休憩の有無が一致していること。
2. 同じ操作を Lock Screen で行う。
3. Runner でも 1、2 を行う。最後のセットのあとの休憩で終了を押すと、Workout Completion になること。
4. 休憩中にアプリを kill し（App Switcher からの force quit と、メモリ負荷による OS の終了の両方）、Activity のボタンを押す。
   - OS が Intent を実行した場合: 操作が反映され、アプリを開くと同じ休憩と残り時間が表示されること。Activity は作り直されないこと。
   - Console で `RestActivityIntent` のログを見て、「OS が Intent を実行しなかった」と「アプリが拒否した」を区別する。
   - 機内モード（account を設定した build）、初回 unlock 前、端末の再起動後でも試し、拒否される場合は状態が壊れないこと。
5. 通知 OFF / ON、Live Activity を設定で無効にした場合、OS の通知と音・触覚が重複しないこと。
6. staleDate に達したあとの表示（ボタンが消えること）、StandBy、minimal（別のアプリの Live Activity と同時に表示）、VoiceOver、Dynamic Type を確認する。

## 実機 QA 項目（未実施）

- Live Activity 対応端末、Dynamic Island 対応端末、iOS 17 の端末
- ロック画面、ホーム画面、StandBy
- background への移行、kill と再起動、force quit 後と端末再起動後のボタン操作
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
