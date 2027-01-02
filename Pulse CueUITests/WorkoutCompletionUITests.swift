//
//  WorkoutCompletionUITests.swift
//  Pulse CueUITests
//
//  Drives the real app end to end over the DEBUG completion fixture (an
//  in-memory store holding one one-set, zero-rest routine): start a workout,
//  finish it, read the Workout Completion screen, close it, and confirm
//  History gained exactly one entry.
//
//  The fixture only supplies data and skips onboarding — the Runner's
//  semantics, session finalization, and completion flow are the production
//  ones.
//

import XCTest

final class WorkoutCompletionUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func launchCompletionFixture() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-completion-flow"]
        app.launchFresh()
        return app
    }

    /// Opens the トレーニング tab and starts the fixture routine.
    private func startFixtureWorkout(_ app: XCUIApplication) {
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20), "training tab not found")
        trainingTab.tap()

        let start = app.buttons["このまま開始"].firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15), "start button not found")
        start.tap()

        XCTAssertTrue(
            app.staticTexts["現在の回数"].waitForExistence(timeout: 15),
            "Runner did not open"
        )
    }

    private func assertCompletionScreen(_ app: XCUIApplication) {
        XCTAssertTrue(
            app.staticTexts["ワークアウト完了"].waitForExistence(timeout: 15),
            "completion screen not shown"
        )
        XCTAssertTrue(app.staticTexts["実施時間"].exists, "duration metric missing")
        XCTAssertTrue(app.staticTexts["種目"].exists, "exercise count metric missing")
        XCTAssertTrue(app.staticTexts["セット"].exists, "set count metric missing")
    }

    @MainActor
    func testCompletingFinalSetShowsCompletionThenRecordsOneWorkout() throws {
        let app = launchCompletionFixture()
        startFixtureWorkout(app)

        let complete = app.buttons["このセットを完了して休憩へ"]
        XCTAssertTrue(complete.waitForExistence(timeout: 10), "Complete action not found")
        complete.tap()

        assertCompletionScreen(app)

        let done = app.buttons["workout-completion-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10), "completion CTA not found")
        done.tap()

        // The Runner cover closes, revealing the tab bar again. History is no
        // longer a tab: it is reached from Training, which is where the
        // completed workout came from.
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 15), "Runner cover did not dismiss")
        trainingTab.tap()

        let historyEntry = app.buttons["履歴"].firstMatch
        XCTAssertTrue(historyEntry.waitForExistence(timeout: 15), "History entry not found in Training")
        historyEntry.tap()

        XCTAssertTrue(
            app.staticTexts["最近のトレーニング"].waitForExistence(timeout: 15),
            "History did not list any workout"
        )
        let rows = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "完了フローテスト")
        )
        XCTAssertEqual(rows.count, 1, "expected exactly one History entry")
    }

    /// Runner drop set: a drop added to the (only) set follows it, named
    /// after the set, and the workout completes once the drop is done.
    @MainActor
    func testARunnerDropFollowsItsSetAndThenTheWorkoutCompletes() throws {
        let app = launchCompletionFixture()
        startFixtureWorkout(app)

        let addDrop = app.buttons["runner.addDrop"]
        XCTAssertTrue(addDrop.waitForExistence(timeout: 10), "add drop not offered")
        addDrop.tap()
        XCTAssertTrue(app.staticTexts["runner.queuedDrops"].waitForExistence(timeout: 5), "queued drop not shown")

        let complete = app.buttons["このセットを完了して休憩へ"]
        XCTAssertTrue(complete.waitForExistence(timeout: 10), "Complete action not found")
        complete.tap()

        let caption = app.staticTexts["runner.dropCaption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 10), "the drop did not open")
        XCTAssertEqual(caption.label, "セット 1のドロップ1")
        XCTAssertFalse(app.staticTexts["ワークアウト完了"].exists, "finished before the drop")

        XCTAssertTrue(complete.waitForExistence(timeout: 10))
        complete.tap()
        assertCompletionScreen(app)
    }

    /// A Free Workout left open shows in History as 進行中, and tapping it
    /// reopens that workout rather than the ordinary detail.
    @MainActor
    func testHistoryReopensAnInProgressFreeWorkout() throws {
        let app = launchCompletionFixture()
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20), "training tab not found")
        trainingTab.tap()

        // The card combines its title and subtitle into one label.
        let start = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")
        ).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15), "Free Workout start not found")
        for _ in 0..<6 where !start.isHittable { app.swipeUp() }
        start.tap()

        let close = app.buttons["閉じる"]
        XCTAssertTrue(close.waitForExistence(timeout: 15), "Free Workout screen did not open")
        close.tap()

        let historyEntry = app.buttons["履歴"].firstMatch
        XCTAssertTrue(historyEntry.waitForExistence(timeout: 15), "History entry not found in Training")
        for _ in 0..<6 where !historyEntry.isHittable { app.swipeUp() }
        historyEntry.tap()

        let row = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "フリーワークアウト", "進行中")
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "in-progress Free Workout row not in History")
        row.tap()

        XCTAssertTrue(app.buttons["閉じる"].waitForExistence(timeout: 15), "History did not reopen the Free Workout")
        XCTAssertTrue(app.buttons["終了"].exists, "Free Workout finish action missing")
    }

    @MainActor
    func testSkippingFinalExerciseShowsCompletion() throws {
        let app = launchCompletionFixture()
        startFixtureWorkout(app)

        let skip = app.buttons["この種目をスキップして次の種目へ"]
        XCTAssertTrue(skip.waitForExistence(timeout: 10), "Skip action not found")
        skip.tap()

        assertCompletionScreen(app)
    }
}

/// Set kinds in a real Free Workout, end to end: the kind menu, the "W" /
/// working numbering, changing a logged set, finishing, and History.
final class FreeWorkoutSetTypeUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func element(_ app: XCUIApplication, labelBeginsWith prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    /// Opens a Free Workout and adds `exercise`; its first row is selected.
    private func openWorkout(adding exercise: String, search: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-completion-flow"]
        app.launchFresh()
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20), "training tab not found")
        trainingTab.tap()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15), "Free Workout start not found")
        for _ in 0..<6 where !start.isHittable { app.swipeUp() }
        start.tap()
        let add = app.buttons["種目を追加"]
        XCTAssertTrue(add.waitForExistence(timeout: 15), "Free Workout screen did not open")
        add.tap()
        let field = app.textFields["種目を検索"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "exercise search not found")
        field.tap()
        field.typeText(search)
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", exercise)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(exercise) not in picker")
        row.tap()
        return app
    }

    /// Kept for PR review of the rows as rendered.
    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func chooseKind(_ app: XCUIApplication, _ name: String) {
        let menu = app.buttons["freeWorkout.setTypeMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "set type menu not found")
        menu.tap()
        let option = app.buttons[name]
        XCTAssertTrue(option.waitForExistence(timeout: 5), "\(name) option not found")
        option.tap()
    }

    /// The rows as shown: a set added with ＋ starts from the weight shown on
    /// the working set above it, and keeps it for later ＋ (#298).
    @MainActor
    func testAddedSetsCarryTheWeightShownAbove() throws {
        let app = openWorkout(adding: "ベンチプレス", search: "ベンチ")
        let plus = app.buttons["2.5キログラム増やす"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 10), "weight stepper not found")
        for _ in 0..<12 where !element(app, labelBeginsWith: "セット 1、15キログラム").exists { plus.tap() }
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、15キログラム").exists, "set 1 is not 15 kg")
        app.buttons["セットを追加"].firstMatch.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "セット 2、15キログラム").waitForExistence(timeout: 5), "set 2 did not take 15 kg")
        app.buttons["セットを追加"].firstMatch.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "セット 3、15キログラム").waitForExistence(timeout: 5), "set 3 did not take 15 kg")
        plus.tap(); plus.tap()                                           // set 3 (selected) → 20 kg
        XCTAssertTrue(element(app, labelBeginsWith: "セット 3、20キログラム").waitForExistence(timeout: 5), "set 3 is not 20 kg")
        app.buttons["セットを追加"].firstMatch.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "セット 4、20キログラム").waitForExistence(timeout: 5), "set 4 did not take 20 kg")
        app.buttons["セットを追加"].firstMatch.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "セット 5、20キログラム").waitForExistence(timeout: 5), "set 5 did not take 20 kg")
        XCTAssertTrue(element(app, labelBeginsWith: "セット 2、15キログラム").exists, "an existing row changed")
        snapshot("carried-weights")
    }

    @MainActor
    func testWarmupAndWorkingSetsAreNumberedLoggedAndShownInHistory() throws {
        let app = openWorkout(adding: "ベンチプレス", search: "ベンチ")

        chooseKind(app, "ウォームアップ")
        XCTAssertTrue(element(app, labelBeginsWith: "ウォームアップセット、").waitForExistence(timeout: 5), "row did not become a warm-up")
        XCTAssertEqual(app.buttons["freeWorkout.setTypeMenu"].value as? String, "ウォームアップ")
        app.buttons["ウォームアップセットを完了"].firstMatch.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "ウォームアップセット、").label.contains("完了"), "warm-up not logged")

        app.buttons["セットを追加"].firstMatch.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、").waitForExistence(timeout: 5), "new row is not working set 1")
        snapshot("1-warmup-done-and-working-row")

        // Change the logged warm-up to working and back: numbers follow.
        element(app, labelBeginsWith: "ウォームアップセット、").tap()
        chooseKind(app, "通常セット")
        XCTAssertTrue(element(app, labelBeginsWith: "セット 2、").waitForExistence(timeout: 5), "numbers did not follow")
        XCTAssertFalse(element(app, labelBeginsWith: "ウォームアップセット、").exists)
        chooseKind(app, "ウォームアップ")
        XCTAssertTrue(element(app, labelBeginsWith: "ウォームアップセット、").waitForExistence(timeout: 5))

        element(app, labelBeginsWith: "セット 1、").tap()
        let complete = app.buttons["セット1を完了"].firstMatch
        XCTAssertTrue(complete.waitForExistence(timeout: 5), "working set complete not found")
        complete.tap()
        snapshot("2-mixed-rows-done")
        element(app, labelBeginsWith: "ウォームアップセット、").tap()
        let menu = app.buttons["freeWorkout.setTypeMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        XCTAssertTrue(app.buttons["ウォームアップ"].waitForExistence(timeout: 5))
        snapshot("3-set-type-menu")
        app.buttons["ウォームアップ"].tap()                  // the current kind: no change

        app.buttons["終了"].tap()
        let save = app.buttons["終了して保存"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        let done = app.buttons["workout-completion-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15), "completion not shown")
        done.tap()

        let history = app.buttons["履歴"].firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 15), "History entry not found")
        for _ in 0..<6 where !history.isHittable { app.swipeUp() }
        history.tap()
        let entry = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "フリーワークアウト")).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 15), "finished Free Workout not in History")
        entry.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "ウォームアップセット、完了").waitForExistence(timeout: 10), "History lost the warm-up")
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、完了").exists, "History working set 1 missing")
        XCTAssertTrue(app.staticTexts["W"].exists, "W label missing in History")
        snapshot("4-history")
    }

    @MainActor
    func testAnOpenRowKindSurvivesCloseAndResumeAndTimedRowsHaveNone() throws {
        let app = openWorkout(adding: "ベンチプレス", search: "ベンチ")
        chooseKind(app, "ウォームアップ")
        app.buttons["セットを追加"].firstMatch.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、").waitForExistence(timeout: 5))
        // Removing the warm-up renumbers the row below.
        element(app, labelBeginsWith: "ウォームアップセット、").tap()
        app.buttons["ウォームアップセットを削除"].firstMatch.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、").waitForExistence(timeout: 5))
        XCTAssertFalse(element(app, labelBeginsWith: "ウォームアップセット、").exists)
        chooseKind(app, "ウォームアップ")

        app.buttons["閉じる"].tap()
        let resume = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "再開")).firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 15), "resume not offered")
        for _ in 0..<6 where !resume.isHittable { app.swipeUp() }
        resume.tap()
        XCTAssertTrue(element(app, labelBeginsWith: "ウォームアップセット、").waitForExistence(timeout: 10), "kind lost on resume")

        app.buttons["種目を追加"].tap()
        let field = app.textFields["種目を検索"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("トレッドミル")
        let tread = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "トレッドミルウォームアップ")).firstMatch
        XCTAssertTrue(tread.waitForExistence(timeout: 10))
        tread.tap()
        // The timed row is selected: its editor has no kind menu.
        XCTAssertTrue(app.staticTexts["トレッドミルウォームアップ"].waitForExistence(timeout: 10), "timed card not added")
        XCTAssertFalse(app.buttons["freeWorkout.setTypeMenu"].exists, "timed row offers a set type")
        snapshot("5-timed-row")
    }
}

/// The Free Workout rest timer, end to end: a completed set starts it, the
/// bar's −15 / +15 / 終了 work, the record stays, and it survives close and
/// resume. No assertion depends on exact seconds.
final class FreeWorkoutRestTimerUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func element(_ app: XCUIApplication, labelBeginsWith prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    private func openBenchWorkout() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-completion-flow"]
        app.launchFresh()
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20))
        trainingTab.tap()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        for _ in 0..<6 where !start.isHittable { app.swipeUp() }
        start.tap()
        let add = app.buttons["種目を追加"]
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        add.tap()
        let field = app.textFields["種目を検索"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("ベンチ")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "ベンチプレス")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        return app
    }

    @MainActor
    func testACompletedSetStartsARestThatCanBeAdjustedAndEnded() throws {
        let app = openBenchWorkout()
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        XCTAssertFalse(rest.exists, "rest shown before any set")
        app.buttons["セット1を完了"].firstMatch.tap()
        XCTAssertTrue(rest.waitForExistence(timeout: 5), "rest bar not shown after completing a set")
        XCTAssertEqual(rest.label, "残り休憩時間")

        let plus = app.buttons["休憩を15秒延長"]
        let minus = app.buttons["休憩を15秒短縮"]
        XCTAssertTrue(plus.exists && minus.exists)
        plus.tap()
        minus.tap()
        XCTAssertTrue(rest.exists, "rest ended by ±15")
        // Kind change and the logged set coexist with the running rest.
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、").label.contains("完了"))

        app.buttons["休憩を終了"].tap()
        XCTAssertFalse(rest.waitForExistence(timeout: 2), "rest still shown after 休憩を終了")
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、").label.contains("完了"), "the logged set was lost")
    }

    @MainActor
    func testTheRestKeepsRunningAcrossCloseAndResume() throws {
        let app = openBenchWorkout()
        app.buttons["セット1を完了"].firstMatch.tap()
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        XCTAssertTrue(rest.waitForExistence(timeout: 5))
        app.buttons["閉じる"].tap()
        let resume = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "再開")).firstMatch
        XCTAssertTrue(resume.waitForExistence(timeout: 15))
        for _ in 0..<6 where !resume.isHittable { app.swipeUp() }
        resume.tap()
        XCTAssertTrue(rest.waitForExistence(timeout: 10), "rest lost on close and resume")
        app.buttons["休憩を終了"].tap()
        XCTAssertFalse(rest.waitForExistence(timeout: 2))
    }

    private func snapshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testTheTimerExpandsAndTheRestMenuSetsOnlyTheNextRests() throws {
        let app = openBenchWorkout()
        app.buttons["セット1を完了"].firstMatch.tap()
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        XCTAssertTrue(rest.waitForExistence(timeout: 5))
        snapshot(app, "freeWorkout-compact")

        rest.tap()
        let collapse = app.buttons["タイマーを小さく表示"]
        XCTAssertTrue(collapse.waitForExistence(timeout: 5), "the timer did not expand")
        XCTAssertTrue(app.buttons["休憩を15秒延長"].exists && app.buttons["休憩を終了"].exists)
        XCTAssertTrue(element(app, labelBeginsWith: "この休憩").exists)
        snapshot(app, "freeWorkout-expanded")
        collapse.tap()
        XCTAssertFalse(collapse.waitForExistence(timeout: 2))

        let menu = app.descendants(matching: .any)["freeWorkout.restMenu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        XCTAssertEqual(menu.value as? String, "02:00")
        menu.tap()
        let oneMinute = app.buttons["01:00"].firstMatch
        XCTAssertTrue(oneMinute.waitForExistence(timeout: 5), "the rest presets are not offered")
        snapshot(app, "freeWorkout-restSetting")
        oneMinute.tap()
        XCTAssertTrue(NSPredicate(format: "value == %@", "01:00").evaluate(with: menu) || menu.value as? String == "01:00")
        XCTAssertTrue(rest.exists, "changing the setting ended the running rest")
        app.buttons["休憩を終了"].tap()
        XCTAssertFalse(rest.waitForExistence(timeout: 2))
    }

    /// A drop added after a set holds that set's rest back until the drop is
    /// done: no rest mid-group, one once the group's last set is logged.
    @MainActor
    func testADropHoldsTheRestUntilItIsDone() throws {
        let app = openBenchWorkout()
        addTeardownBlock { [weak self] in self?.discardFreeWorkout(app, asserting: false) }
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        app.buttons["セット1を完了"].firstMatch.tap()
        XCTAssertTrue(rest.waitForExistence(timeout: 5))
        let addDrop = app.buttons["ドロップを追加"]
        for _ in 0..<4 where !addDrop.isHittable { app.swipeUp() }
        addDrop.tap()
        XCTAssertFalse(rest.waitForExistence(timeout: 2), "the rest kept running into the drop")
        let completeDrop = app.buttons["セット1のドロップ1を完了"].firstMatch
        XCTAssertTrue(completeDrop.waitForExistence(timeout: 5), "no drop row")
        snapshot(app, "freeWorkout-drop")
        completeDrop.tap()
        XCTAssertTrue(rest.waitForExistence(timeout: 5), "no rest after the drop")
        app.buttons["休憩を終了"].tap()
    }

    // MARK: Swipe to resize — one responsibility per test, so a failure
    // says which one broke. Each discards its workout so the next starts clean.

    /// Opens the bench workout with a running rest, compact.
    private func openRestingWorkout() -> XCUIApplication {
        let app = openBenchWorkout()
        addTeardownBlock { [weak self] in self?.discardFreeWorkout(app, asserting: false) }
        app.buttons["セット1を完了"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["freeWorkout.restTime"].waitForExistence(timeout: 5))
        return app
    }

    /// A slow vertical-or-sideways drag from `element`'s normalized point.
    private func drag(_ element: XCUIElement, at point: CGVector, dx: CGFloat = 0, dy: CGFloat = 0) {
        let from = element.coordinate(withNormalizedOffset: point)
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: dx, dy: dy)),
                   withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    private func restBar(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["freeWorkout.restBar"].firstMatch
    }

    /// The ring, clear of −15 / +15 / 終了.
    private let ring = CGVector(dx: 0.1, dy: 0.3)

    @MainActor
    func testSwipeUpExpandsAndSwipeDownCollapsesTheRest() throws {
        let app = openRestingWorkout()
        let collapse = app.buttons["タイマーを小さく表示"]
        for round in 1...2 {
            drag(restBar(app), at: ring, dy: -160)
            XCTAssertTrue(collapse.waitForExistence(timeout: 3), "swipe up did not expand (round \(round))")
            drag(restBar(app), at: CGVector(dx: 0.5, dy: 0.05), dy: 240)
            XCTAssertFalse(collapse.waitForExistence(timeout: 2), "swipe down did not collapse (round \(round))")
            XCTAssertTrue(app.descendants(matching: .any)["freeWorkout.restTime"].exists, "resizing ended the rest")
        }
        // The buttons still open and close it.
        app.descendants(matching: .any)["freeWorkout.restTime"].tap()
        XCTAssertTrue(collapse.waitForExistence(timeout: 3), "the tap no longer expands")
        XCTAssertTrue(app.descendants(matching: .any)["freeWorkout.restBar"].exists)
        snapshot(app, "freeWorkout-expandedWithHandle")
        collapse.tap()
        XCTAssertFalse(collapse.waitForExistence(timeout: 2), "the chevron no longer collapses")
    }

    /// A short drag on the ring is neither a tap nor a resize; nor is a
    /// sideways one, either way round.
    @MainActor
    func testShortAndSidewaysDragsChangeNothing() throws {
        let app = openRestingWorkout()
        let collapse = app.buttons["タイマーを小さく表示"]
        drag(restBar(app), at: ring, dy: -25)
        XCTAssertFalse(collapse.waitForExistence(timeout: 1.5), "a short drag on the ring expanded the timer")
        drag(restBar(app), at: ring, dx: 120, dy: -50)
        XCTAssertFalse(collapse.waitForExistence(timeout: 1.5), "a sideways drag expanded the timer")

        app.descendants(matching: .any)["freeWorkout.restTime"].tap()
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        drag(restBar(app), at: CGVector(dx: 0.5, dy: 0.05), dy: 40)
        XCTAssertTrue(collapse.waitForExistence(timeout: 1.5), "a short drag collapsed the timer")
        drag(restBar(app), at: CGVector(dx: 0.5, dy: 0.05), dx: -150, dy: 90)
        XCTAssertTrue(collapse.waitForExistence(timeout: 1.5), "a sideways drag collapsed the timer")
        XCTAssertEqual(element(app, labelBeginsWith: "この休憩").label, "この休憩 02:00", "a drag changed the rest")
    }

    /// A drag that starts on −15 / +15 / 終了 is not a press of it.
    @MainActor
    func testDragsStartingOnTheButtonsDoNotPressThem() throws {
        let app = openRestingWorkout()
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        let center = CGVector(dx: 0.5, dy: 0.5)
        // Compact: off the end of the bar's own drags (short, or sideways).
        drag(app.buttons["休憩を終了"], at: center, dy: -25)
        drag(app.buttons["休憩を終了"], at: center, dx: -60)
        XCTAssertTrue(rest.exists, "a drag from 終了 ended the rest")

        rest.tap()
        let collapse = app.buttons["タイマーを小さく表示"]
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        drag(app.buttons["休憩を15秒短縮"], at: center, dy: -30)
        drag(app.buttons["休憩を15秒延長"], at: center, dy: 30)
        drag(app.buttons["休憩を15秒延長"], at: center, dx: 60)
        drag(app.buttons["休憩を終了"], at: center, dy: -30)
        XCTAssertTrue(rest.exists, "a drag from 終了 ended the rest")
        XCTAssertTrue(collapse.exists, "a short drag from a button collapsed the timer")
        XCTAssertEqual(element(app, labelBeginsWith: "この休憩").label, "この休憩 02:00",
                       "a drag from −15 / +15 changed the rest")
    }

    /// After resizing, ±15 still move this rest by exactly 15 s each (the
    /// summary is the deadline's offset, so time passing does not blur it),
    /// and 終了 still ends it.
    @MainActor
    func testTheRestAdjustsNormallyAfterResizing() throws {
        let app = openRestingWorkout()
        let collapse = app.buttons["タイマーを小さく表示"]
        drag(restBar(app), at: ring, dy: -160)
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        drag(restBar(app), at: CGVector(dx: 0.5, dy: 0.05), dy: 240)
        XCTAssertFalse(collapse.waitForExistence(timeout: 2))
        drag(restBar(app), at: ring, dy: -160)
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))

        func summary(_ text: String) -> Bool {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", text)).firstMatch
                .waitForExistence(timeout: 3)
        }
        app.buttons["休憩を15秒延長"].tap()
        XCTAssertTrue(summary("この休憩 02:00（+15秒）"), "+15 did not add 15 s")
        app.buttons["休憩を15秒短縮"].tap()
        app.buttons["休憩を15秒短縮"].tap()
        XCTAssertTrue(summary("この休憩 02:00（−15秒）"), "−15 did not take 15 s off")
        app.buttons["休憩を終了"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["freeWorkout.restTime"].waitForExistence(timeout: 2),
                       "終了 after resizing did not end the rest")
    }

    /// A real process exit and relaunch (terminate, not uninstall: the
    /// store and the rest snapshot stay). The quick-plan fixture keeps the
    /// persistent store, unlike the completion fixture, so the workout is
    /// still there to hold the rest.
    @MainActor
    func testARestSurvivesARelaunchAndReopensItsWorkout() throws {
        let app = XCUIApplication()
        app.launchArguments.append("-pulsecue-ui-test-quick-plan-flow")
        app.launchFresh()
        // The quick-plan fixture keeps its store, so a workout left by a
        // failure below would leak into later tests: it is discarded the way
        // a user discards it, whatever happens.
        addTeardownBlock { [weak self] in self?.discardFreeWorkout(app, asserting: false) }
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20))
        trainingTab.tap()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        for _ in 0..<6 where !start.isHittable { app.swipeUp() }
        start.tap()
        let add = app.buttons["種目を追加"]
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        add.tap()
        let field = app.textFields["種目を検索"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("ベンチ")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "ベンチプレス")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        app.buttons["セット1を完了"].firstMatch.tap()
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        XCTAssertTrue(rest.waitForExistence(timeout: 5))
        app.buttons["閉じる"].tap()

        app.terminate()
        app.launch()

        let home = app.tabBars.buttons["ホーム"]
        XCTAssertTrue(home.waitForExistence(timeout: 20))
        home.tap()
        let pill = app.descendants(matching: .any)["home.restPill"].firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 15), "the rest did not come back after the relaunch")
        XCTAssertTrue(pill.label.contains("ベンチプレス"))
        snapshot(app, "home-restPill-afterRelaunch")
        pill.tap()
        XCTAssertTrue(rest.waitForExistence(timeout: 10), "the pill did not reopen the workout with its rest")
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、").label.contains("完了"), "not the same workout")
        app.buttons["休憩を終了"].tap()
        XCTAssertFalse(rest.waitForExistence(timeout: 2))

        discardFreeWorkout(app)
        home.tap()
        XCTAssertFalse(pill.waitForExistence(timeout: 2), "the pill outlived the discarded workout")
        trainingTab.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 10), "the discarded workout is still offered")
        XCTAssertFalse(app.buttons["再開"].exists, "the discarded workout is still resumable")
        // And nothing comes back from disk either.
        app.terminate()
        app.launch()
        XCTAssertTrue(home.waitForExistence(timeout: 20))
        home.tap()
        XCTAssertFalse(pill.waitForExistence(timeout: 3), "a rest came back after the workout was discarded")
        trainingTab.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 10), "the discarded workout came back after a relaunch")
        XCTAssertFalse(app.buttons["再開"].exists)
    }

    /// 終了 → 記録せずに破棄 from the open workout, or 破棄 → 破棄 on its
    /// トレーニング card: the session is deleted and its rest ends with it.
    private func discardFreeWorkout(_ app: XCUIApplication, asserting: Bool = true) {
        guard app.state == .runningForeground else { return }
        let finish = app.buttons["終了"].firstMatch
        if finish.waitForExistence(timeout: asserting ? 5 : 1) {
            finish.tap()
            let discard = app.buttons["記録せずに破棄"].firstMatch
            if discard.waitForExistence(timeout: 5) { discard.tap() } else if asserting { XCTFail("no 記録せずに破棄") }
            if asserting {
                XCTAssertFalse(app.buttons["種目を追加"].waitForExistence(timeout: 2), "the workout screen did not close")
            }
            return
        }
        if asserting { XCTFail("the workout screen is not open"); return }
        let trainingTab = app.tabBars.buttons["トレーニング"]
        guard trainingTab.waitForExistence(timeout: 2) else { return }
        trainingTab.tap()
        let card = app.buttons["破棄"].firstMatch
        guard card.waitForExistence(timeout: 2) else { return }
        for _ in 0..<6 where !card.isHittable { app.swipeUp() }
        card.tap()
        let confirm = app.sheets.buttons["破棄"].firstMatch
        if confirm.waitForExistence(timeout: 3) { confirm.tap() }
    }

    @MainActor
    func testHomesRestPillReopensTheWorkout() throws {
        let app = openBenchWorkout()
        app.buttons["セット1を完了"].firstMatch.tap()
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        XCTAssertTrue(rest.waitForExistence(timeout: 5))
        app.buttons["閉じる"].tap()
        let home = app.tabBars.buttons["ホーム"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        home.tap()
        let pill = app.descendants(matching: .any)["home.restPill"].firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "Home shows no rest pill")
        XCTAssertTrue(pill.label.contains("ベンチプレス"))
        snapshot(app, "home-restPill")
        pill.tap()
        XCTAssertTrue(rest.waitForExistence(timeout: 10), "the pill did not reopen the workout with its rest")
        app.buttons["休憩を終了"].tap()
        XCTAssertFalse(rest.waitForExistence(timeout: 2))
        app.buttons["閉じる"].tap()
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        XCTAssertFalse(pill.waitForExistence(timeout: 2), "the pill outlived the rest")
    }

    /// Starts the one-routine fixture's Runner and completes a set, so it
    /// rests. `largeText` launches at an accessibility text size.
    private func runnerResting(largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-training-routines", "1"]
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        app.launchFresh()
        // Whatever happens below, the Runner session does not outlive the
        // test: it is ended the way a user ends it.
        addTeardownBlock { [weak self] in self?.endRunnerSession(app, asserting: false) }
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20))
        trainingTab.tap()
        // The library is lazy: below the fold at large text sizes it does
        // not exist until scrolled to.
        let start = app.buttons["このまま開始"].firstMatch
        _ = start.waitForExistence(timeout: 5)
        for _ in 0..<10 where !(start.exists && start.isHittable) { app.swipeUp() }
        XCTAssertTrue(start.exists, "このまま開始 not found")
        start.tap()
        let complete = app.buttons["このセットを完了して休憩へ"]
        XCTAssertTrue(complete.waitForExistence(timeout: 15), "the Runner did not open")
        for _ in 0..<4 where !complete.isHittable { app.swipeUp() }
        complete.tap()
        return app
    }

    /// 終了 (navigation bar) → 終了: the session is saved as abandoned, the Runner
    /// closes and nothing is left to restore on the next launch.
    private func endRunnerSession(_ app: XCUIApplication, asserting: Bool = true) {
        guard app.state == .runningForeground else { return }
        let end = app.buttons["セッションを中断して終了"].firstMatch
        guard end.waitForExistence(timeout: asserting ? 5 : 1) else {
            if asserting { XCTFail("no セッション終了 on the Runner") }
            return
        }
        for _ in 0..<6 where !end.isHittable { app.swipeUp() }
        end.tap()
        let confirm = app.alerts.buttons["終了"].firstMatch
        if confirm.waitForExistence(timeout: 5) { confirm.tap() } else if asserting { XCTFail("no end confirmation") }
        guard asserting else { return }
        XCTAssertFalse(app.descendants(matching: .any)["runner.restDial"].waitForExistence(timeout: 2), "the Runner is still resting")
        XCTAssertTrue(app.tabBars.buttons["ホーム"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.tabBars.buttons["ホーム"].isHittable, "the Runner still covers the tabs")
    }

    /// 終了 is in the navigation bar: reachable with no scrolling, and it
    /// still only asks first.
    @MainActor
    func testTheRunnersEndIsReachableWithoutScrolling() throws {
        let app = runnerResting()
        let end = app.navigationBars.buttons["セッションを中断して終了"]
        XCTAssertTrue(end.waitForExistence(timeout: 5), "終了 is not in the navigation bar")
        XCTAssertTrue(end.isHittable)
        end.tap()
        let cancel = app.alerts.buttons["キャンセル"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "終了 did not ask first")
        cancel.tap()
        XCTAssertTrue(app.descendants(matching: .any)["runner.restDial"].waitForExistence(timeout: 5), "cancelling left the rest")
        endRunnerSession(app)
    }

    @MainActor
    func testAMinimizedWorkoutKeepsRunningAndComesBackFromTheBar() throws {
        let app = runnerResting()
        let minimize = app.navigationBars.buttons["ワークアウトを最小化"]
        XCTAssertTrue(minimize.waitForExistence(timeout: 5), "no minimize button")
        minimize.tap()

        let bar = app.buttons["runner.sessionBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "no session bar after minimizing")
        XCTAssertTrue(bar.label.contains("休憩の残り"), "the bar does not show the rest: \(bar.label)")
        XCTAssertFalse(app.descendants(matching: .any)["runner.restDial"].exists, "the Runner is still covering")

        // Another tab, with the workout still there.
        app.tabBars.buttons["栄養"].tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "the bar is gone on another tab")
        snapshot(app, "runner-minimized-bar")

        // Free Workout does not start over it.
        app.tabBars.buttons["トレーニング"].tap()
        let startFree = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
        if startFree.waitForExistence(timeout: 5) {
            for _ in 0..<8 where !startFree.isHittable { app.swipeUp() }
            startFree.tap()
            let ok = app.alerts.buttons["OK"].firstMatch
            XCTAssertTrue(ok.waitForExistence(timeout: 5), "a free workout start was not refused")
            ok.tap()
            XCTAssertFalse(app.navigationBars.buttons["閉じる"].exists, "a free workout opened anyway")
        }

        bar.tap()
        XCTAssertTrue(app.descendants(matching: .any)["runner.restDial"].waitForExistence(timeout: 5), "the bar did not bring the same rest back")
        XCTAssertFalse(bar.exists)
        endRunnerSession(app)
        XCTAssertFalse(app.buttons["runner.sessionBar"].waitForExistence(timeout: 2), "the bar outlived the workout")
    }

    @MainActor
    func testTheRunnersRestShowsTheBigClock() throws {
        let app = runnerResting()
        let dial = app.descendants(matching: .any)["runner.restDial"]
        XCTAssertTrue(dial.waitForExistence(timeout: 5), "no rest clock")
        XCTAssertTrue(dial.label.hasPrefix("残り"))
        XCTAssertTrue(app.buttons["休憩を15秒延長"].exists && app.buttons["休憩を15秒短縮"].exists, "the Runner is not ±15")
        snapshot(app, "runner-rest")
        endRunnerSession(app)
        // Relaunched, nothing comes back.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["ホーム"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.descendants(matching: .any)["runner.restDial"].waitForExistence(timeout: 3), "the Runner was restored")
        XCTAssertTrue(app.tabBars.buttons["ホーム"].isHittable)
    }

    @MainActor
    func testTheRunnersClockKeepsItsControlsAtALargeTextSize() throws {
        let app = runnerResting(largeText: true)
        let dial = app.descendants(matching: .any)["runner.restDial"]
        XCTAssertTrue(dial.waitForExistence(timeout: 5))
        // The whole clock shows on the first screen, clear of the action bar.
        let endRest = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "休憩を終了")).firstMatch
        XCTAssertTrue(endRest.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(dial.frame.maxY, endRest.frame.minY, "the action bar covers the rest clock")
        snapshot(app, "runner-rest-largeText-clock")
        let plus = app.buttons["休憩を15秒延長"], minus = app.buttons["休憩を15秒短縮"]
        XCTAssertTrue(plus.exists && minus.exists)
        for _ in 0..<4 where !plus.isHittable { app.swipeUp() }
        XCTAssertTrue(plus.isHittable && minus.isHittable, "±15 out of reach at a large text size")
        snapshot(app, "runner-rest-largeText")
        endRunnerSession(app)
    }

    @MainActor
    func testFreeWorkoutsRestKeepsItsControlsAtALargeTextSize() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-completion-flow",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launchFresh()
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20))
        trainingTab.tap()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        for _ in 0..<8 where !start.isHittable { app.swipeUp() }
        start.tap()
        let add = app.buttons["種目を追加"]
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        add.tap()
        let field = app.textFields["種目を検索"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("ベンチ")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "ベンチプレス")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let done = app.buttons["セット1を完了"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        for _ in 0..<4 where !done.isHittable { app.swipeUp() }
        done.tap()
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        XCTAssertTrue(rest.waitForExistence(timeout: 5))
        for label in ["休憩を15秒短縮", "休憩を15秒延長", "休憩を終了"] {
            XCTAssertTrue(app.buttons[label].isHittable, "\(label) out of reach at a large text size")
        }
        snapshot(app, "freeWorkout-compact-largeText")
        app.buttons["休憩を終了"].tap()
        XCTAssertFalse(rest.waitForExistence(timeout: 2))
    }
}

/// The free workout's own modal screens must actually appear and stay up,
/// not just be tapped: its screen was once presented from a card inside a
/// ScrollView, and every sheet over it was torn down as soon as it showed.
final class FreeWorkoutModalUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func element(_ app: XCUIApplication, labelBeginsWith prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    private func waitHittable(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let hittable = expectation(for: NSPredicate(format: "isHittable == true"), evaluatedWith: element)
        return XCTWaiter.wait(for: [hittable], timeout: timeout) == .completed
    }

    /// Discards any in-progress free workout an earlier run left: the
    /// simulator keeps it across launches, and it replaces the start button.
    private func discardLeftovers(_ app: XCUIApplication) {
        let prompt = app.staticTexts["このフリーワークアウトを破棄しますか？"]
        for _ in 0..<3 {
            let discard = app.buttons["破棄"].firstMatch
            guard discard.waitForExistence(timeout: 3) else { return }
            for _ in 0..<6 where !discard.isHittable { app.swipeUp() }
            XCTAssertTrue(waitHittable(discard), "破棄 out of reach")
            let cardFrame = discard.frame
            discard.tap()
            XCTAssertTrue(prompt.waitForExistence(timeout: 5), "no discard confirmation")
            // The dialog's 破棄, not the card's own button behind it.
            let confirm = app.buttons.matching(NSPredicate(format: "label == %@", "破棄"))
                .allElementsBoundByIndex.first { $0.frame != cardFrame && $0.isHittable }
            XCTAssertNotNil(confirm, "no tappable 破棄 in the discard confirmation")
            confirm?.tap()
            _ = prompt.waitForNonExistence(timeout: 5)
        }
    }

    /// A free workout left with 閉じる is still in progress: a routine
    /// start is refused with an explanation instead of opening a second
    /// workout, and the free workout is still there to resume or discard.
    @MainActor
    func testARoutineDoesNotStartOverAnOpenFreeWorkout() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-training-routines", "1"]
        app.launchFresh()
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20))
        trainingTab.tap()
        discardLeftovers(app)
        let startFree = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
        XCTAssertTrue(startFree.waitForExistence(timeout: 15), "Free Workout start not found")
        for _ in 0..<8 where !startFree.isHittable { app.swipeUp() }
        startFree.tap()
        let close = app.navigationBars.buttons["閉じる"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the free workout did not open")
        close.tap()

        let startRoutine = app.buttons["このまま開始"].firstMatch
        XCTAssertTrue(startRoutine.waitForExistence(timeout: 10), "このまま開始 not found")
        for _ in 0..<10 where !(startRoutine.exists && startRoutine.isHittable) { app.swipeUp() }
        startRoutine.tap()
        let alert = app.alerts["フリーワークアウトが進行中です"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "the routine start was not refused")
        alert.buttons["OK"].tap()
        XCTAssertFalse(app.buttons["このセットを完了して休憩へ"].waitForExistence(timeout: 2), "a Runner opened anyway")
        XCTAssertTrue(app.tabBars.buttons["ホーム"].isHittable)
        for _ in 0..<10 { app.swipeDown() }
        discardLeftovers(app)
    }

    /// Opens a free workout from `tab` with ベンチプレス added.
    private func openBench(from tab: String) -> XCUIApplication {
        openWorkout(from: tab, adding: "ベンチプレス", search: "ベンチ")
    }

    /// Opens a free workout from `tab` with `exercise` added. `appearance`
    /// nil keeps the pinned Dark; otherwise it is the stored setting.
    private func openWorkout(from tab: String, adding exercise: String, search: String,
                             appearance: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-completion-flow"]
        if let appearance { app.launchArguments += ["-appearance.preference", appearance] }
        app.launchFresh(pinDarkAppearance: appearance == nil)
        let tabButton = app.tabBars.buttons[tab]
        XCTAssertTrue(tabButton.waitForExistence(timeout: 20), "\(tab) tab not found")
        tabButton.tap()
        discardLeftovers(app)
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15), "Free Workout start not found on \(tab)")
        for _ in 0..<8 where !start.isHittable { app.swipeUp() }
        XCTAssertTrue(waitHittable(start), "Free Workout start out of reach")
        start.tap()
        let add = app.buttons["種目を追加"]
        XCTAssertTrue(add.waitForExistence(timeout: 15), "Free Workout screen did not open")
        add.tap()
        pick(app, exercise, search: search)
        return app
    }

    /// Picks `exercise` in the pushed exercise picker.
    private func pick(_ app: XCUIApplication, _ exercise: String, search: String) {
        let field = app.textFields["種目を検索"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "exercise search not found")
        field.tap()
        field.typeText(search)
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", exercise)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(exercise) not in picker")
        row.tap()
    }

    /// Leaves the workout screen and discards it, so nothing leaks into the
    /// next test.
    private func closeAndDiscard(_ app: XCUIApplication) {
        let close = app.buttons["閉じる"].firstMatch
        XCTAssertTrue(waitHittable(close), "workout 閉じる out of reach")
        close.tap()
        discardLeftovers(app)
    }

    /// A control of the calculator's target row, not the workout's own
    /// stepper behind the sheet (they share labels).
    private func plateButton(_ app: XCUIApplication, labelBeginsWith prefix: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", "plateCalculator.target", prefix)).firstMatch
    }

    /// "1分45秒" → 105.
    private func seconds(_ text: String?) -> Int? {
        guard let text, !text.isEmpty else { return nil }
        var total = 0, number = 0, sawUnit = false
        for ch in text {
            if let d = ch.wholeNumberValue { number = number * 10 + d; continue }
            switch ch {
            case "時": total += number * 3600
            case "分": total += number * 60
            case "秒": total += number
            default: continue
            }
            number = 0; sawUnit = true
        }
        return sawUnit ? total : nil
    }

    /// Opens the plate calculator for the selected set, proves it is on
    /// screen and usable, and closes it with キャンセル.
    private func openAndCancelPlateCalculator(_ app: XCUIApplication, round: Int) {
        let plate = app.buttons["freeWorkout.plateCalculator"]
        for _ in 0..<4 where !plate.isHittable { app.swipeDown() }
        XCTAssertTrue(waitHittable(plate), "プレート計算 out of reach (round \(round))")
        plate.tap()
        let sheet = app.navigationBars["プレート計算"]
        let target = plateButton(app, labelBeginsWith: "目標重量")
        XCTAssertTrue(sheet.waitForExistence(timeout: 8), "plate calculator did not open (round \(round))")
        // Still up and usable a moment later: the sheet used to vanish right
        // after showing.
        sleep(2)
        XCTAssertTrue(sheet.exists, "plate calculator closed by itself (round \(round))")
        XCTAssertTrue(target.exists && target.isHittable, "plate calculator not usable (round \(round))")
        sheet.buttons["キャンセル"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 8), "plate calculator did not close (round \(round))")
        XCTAssertTrue(app.buttons["種目を追加"].waitForExistence(timeout: 8), "workout screen did not come back (round \(round))")
    }

    @MainActor
    func testThePlateCalculatorOpensRepeatedlyWithoutTouchingTheWorkout() throws {
        let app = openBench(from: "トレーニング")
        let plus = app.buttons["2.5キログラム増やす"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 10), "weight stepper not found")
        for _ in 0..<12 where !element(app, labelBeginsWith: "セット 1、15キログラム").exists { plus.tap() }
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、15キログラム").exists, "set 1 is not 15 kg")
        app.buttons["セットを追加"].firstMatch.tap()
        let done = app.buttons["セット1を完了"].firstMatch
        XCTAssertTrue(waitHittable(done), "セット1を完了 out of reach")
        done.tap()
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        XCTAssertTrue(rest.waitForExistence(timeout: 5), "no rest after set 1")
        let restBefore = try XCTUnwrap(seconds(rest.value as? String), "rest value unreadable: \(String(describing: rest.value))")

        for round in 0..<3 { openAndCancelPlateCalculator(app, round: round) }

        // Set 1 is still logged at 15 kg, set 2 still open, the rest still
        // running down rather than reset or ended.
        XCTAssertTrue(app.buttons["セット1は完了済み"].firstMatch.exists, "set 1 lost its done state")
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、15キログラム").exists, "set 1 lost its weight")
        XCTAssertTrue(app.buttons["セット2を完了"].firstMatch.exists, "set 2 changed")
        XCTAssertTrue(rest.exists, "the rest ended while the calculator was open")
        let restAfter = try XCTUnwrap(seconds(rest.value as? String))
        XCTAssertLessThan(restAfter, restBefore, "the rest did not keep counting down")
        XCTAssertGreaterThan(restAfter, 0)

        // And the calculator works: a new target applied to the selected set.
        let plate = app.buttons["freeWorkout.plateCalculator"]
        XCTAssertTrue(waitHittable(plate))
        plate.tap()
        let sheet = app.navigationBars["プレート計算"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 8), "plate calculator did not open to apply")
        XCTAssertTrue(plateButton(app, labelBeginsWith: "目標重量 15キログラム").waitForExistence(timeout: 5),
                      "the calculator did not start from set 2's 15 kg")
        let up = plateButton(app, labelBeginsWith: "2.5キログラム増やす")
        XCTAssertTrue(waitHittable(up), "the calculator's +2.5 out of reach")
        // 25 kg: the 20 kg bar and 2.5 kg a side, so the loadout is exact
        // (what is applied is the loadout's total, not the target).
        for _ in 0..<4 { up.tap() }
        XCTAssertTrue(plateButton(app, labelBeginsWith: "目標重量 25キログラム").waitForExistence(timeout: 5), "+2.5 ×4 did not reach 25 kg")
        let apply = app.descendants(matching: .any)["plateCalculator.apply"]
        XCTAssertTrue(waitHittable(apply), "apply out of reach")
        apply.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 8), "plate calculator did not close after applying")
        XCTAssertTrue(element(app, labelBeginsWith: "セット 2、25キログラム").waitForExistence(timeout: 5), "set 2 did not take the calculator's 25 kg")
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、15キログラム").exists, "set 1 changed when set 2 was set")

        closeAndDiscard(app)
    }

    /// Home hosts the same screen through its own launcher.
    @MainActor
    func testThePlateCalculatorOpensFromAWorkoutStartedOnHome() throws {
        let app = openBench(from: "ホーム")
        openAndCancelPlateCalculator(app, round: 0)
        closeAndDiscard(app)
    }

    // MARK: Form Guide

    private let guideEntry = "freeWorkout.formGuide.machine_chest_press"

    /// Opens the Form Guide from the card, proves it is on screen and
    /// usable (its 3D demo answers a control), and closes it.
    private func openUseAndCloseFormGuide(_ app: XCUIApplication, round: Int) {
        let entry = app.buttons[guideEntry]
        for _ in 0..<4 where !entry.isHittable { app.swipeDown() }
        XCTAssertTrue(waitHittable(entry), "フォームを見る out of reach (round \(round))")
        entry.tap()
        let guide = app.navigationBars["フォームガイド"]
        XCTAssertTrue(guide.waitForExistence(timeout: 8), "Form Guide did not open (round \(round))")
        sleep(2)
        XCTAssertTrue(guide.exists, "Form Guide closed by itself (round \(round))")
        let slow = app.buttons["再生速度 0.5x"]
        XCTAssertTrue(waitHittable(slow), "3D demo controls not usable (round \(round))")
        slow.tap()
        XCTAssertTrue(app.buttons["再生"].exists || app.buttons["一時停止"].exists, "3D demo play control missing (round \(round))")
        guide.buttons["閉じる"].tap()
        XCTAssertTrue(guide.waitForNonExistence(timeout: 8), "Form Guide did not close (round \(round))")
        XCTAssertTrue(app.buttons["種目を追加"].waitForExistence(timeout: 8), "workout screen did not come back (round \(round))")
    }

    /// Only an exercise with a Form Guide offers it; opening and closing it
    /// again and again leaves the logged set, its weight, the open set, the
    /// running rest and the workout clock as they were.
    @MainActor
    func testTheFormGuideOpensRepeatedlyWithoutTouchingTheWorkout() throws {
        let app = openWorkout(from: "トレーニング", adding: "チェストプレス", search: "チェストプレス")
        let plus = app.buttons["2.5キログラム増やす"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 10), "weight stepper not found")
        for _ in 0..<12 where !element(app, labelBeginsWith: "セット 1、15キログラム").exists { plus.tap() }
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、15キログラム").exists, "set 1 is not 15 kg")
        app.buttons["セットを追加"].firstMatch.tap()
        let done = app.buttons["セット1を完了"].firstMatch
        XCTAssertTrue(waitHittable(done), "セット1を完了 out of reach")
        done.tap()
        let rest = app.descendants(matching: .any)["freeWorkout.restTime"]
        XCTAssertTrue(rest.waitForExistence(timeout: 5), "no rest after set 1")
        let restBefore = try XCTUnwrap(seconds(rest.value as? String), "rest value unreadable: \(String(describing: rest.value))")
        let clock = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "経過時間")).firstMatch
        XCTAssertTrue(clock.exists, "no workout clock")
        let clockBefore = clock.label

        // An exercise without a guide offers none.
        app.buttons["種目を追加"].tap()
        pick(app, "ベンチプレス", search: "ベンチ")
        XCTAssertTrue(element(app, labelBeginsWith: "ベンチプレス").waitForExistence(timeout: 10), "bench card missing")
        let entries = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "freeWorkout.formGuide."))
        XCTAssertEqual(entries.count, 1, "only チェストプレス has a Form Guide")
        XCTAssertTrue(app.buttons[guideEntry].exists)
        snapshot(app, "freeWorkout-formGuide-entry")

        for round in 0..<3 { openUseAndCloseFormGuide(app, round: round) }

        XCTAssertTrue(app.buttons["セット1は完了済み"].firstMatch.exists, "set 1 lost its done state")
        XCTAssertTrue(element(app, labelBeginsWith: "セット 1、15キログラム").exists, "set 1 lost its weight")
        XCTAssertTrue(app.buttons["セット2を完了"].firstMatch.exists, "set 2 changed")
        XCTAssertTrue(rest.exists, "the rest ended while the guide was open")
        let restAfter = try XCTUnwrap(seconds(rest.value as? String))
        XCTAssertLessThan(restAfter, restBefore, "the rest did not keep counting down")
        XCTAssertGreaterThan(restAfter, 0)
        XCTAssertNotEqual(clock.label, clockBefore, "the workout clock stopped")

        closeAndDiscard(app)
    }

    /// The guide opens and shows its 3D demo under each appearance setting;
    /// the screenshots are kept for review.
    @MainActor
    func testTheFormGuideOpensUnderEveryAppearance() throws {
        for appearance in ["dark", "light", "system"] {
            let app = openWorkout(from: "トレーニング", adding: "チェストプレス", search: "チェストプレス", appearance: appearance)
            let entry = app.buttons[guideEntry]
            XCTAssertTrue(waitHittable(entry), "フォームを見る missing (\(appearance))")
            snapshot(app, "freeWorkout-card-\(appearance)")
            entry.tap()
            let guide = app.navigationBars["フォームガイド"]
            XCTAssertTrue(guide.waitForExistence(timeout: 8), "Form Guide did not open (\(appearance))")
            XCTAssertTrue(waitHittable(app.buttons["再生速度 0.5x"]), "3D demo controls not usable (\(appearance))")
            sleep(2)
            snapshot(app, "freeWorkout-formGuide-\(appearance)")
            guide.buttons["閉じる"].tap()
            XCTAssertTrue(guide.waitForNonExistence(timeout: 8))
            closeAndDiscard(app)
            app.terminate()
        }
    }

    private func snapshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Finishing a workout left running (6 hours or more). The DEBUG argument
/// dates the workout's start 8 h back and its sets 7 h back, so nothing
/// waits and the device clock is untouched.
final class LongWorkoutEndTimeUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-completion-flow", "-pulsecue-ui-test-long-workout"] + extra
        app.launchFresh()
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20), "training tab not found")
        trainingTab.tap()
        return app
    }

    private func text(_ app: XCUIApplication, containing part: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func openFreeWorkoutWithOneSet(_ app: XCUIApplication) {
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15), "Free Workout start not found")
        for _ in 0..<6 where !start.isHittable { app.swipeUp() }
        start.tap()
        let add = app.buttons["種目を追加"]
        XCTAssertTrue(add.waitForExistence(timeout: 15), "Free Workout screen did not open")
        add.tap()
        let field = app.textFields["種目を検索"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "exercise search not found")
        field.tap()
        field.typeText("ベンチ")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "ベンチプレス")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "ベンチプレス not in picker")
        row.tap()
        let complete = app.buttons["セット1を完了"].firstMatch
        XCTAssertTrue(complete.waitForExistence(timeout: 10), "set 1 complete not found")
        complete.tap()
    }

    private func finishFreeWorkout(_ app: XCUIApplication) {
        let finish = app.buttons["終了"].firstMatch
        XCTAssertTrue(finish.waitForExistence(timeout: 5), "finish not found")
        finish.tap()
        let save = app.buttons["終了して保存"]
        XCTAssertTrue(save.waitForExistence(timeout: 5), "終了して保存 not found")
        save.tap()
    }

    @MainActor
    func testTheRunnersLastSetOfALongWorkoutEndsAtTheLastSetWhenChosen() throws {
        let app = launch()
        let start = app.buttons["このまま開始"].firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15), "start button not found")
        start.tap()
        let complete = app.buttons["このセットを完了して休憩へ"]
        XCTAssertTrue(complete.waitForExistence(timeout: 15), "Complete action not found")
        complete.tap()

        XCTAssertTrue(app.navigationBars["終了時刻の確認"].waitForExistence(timeout: 10), "end-time sheet not shown")
        // The workout is over: there is no finish to cancel.
        XCTAssertFalse(app.buttons["workoutEndTime.cancel"].exists)
        snapshot("runner-end-time")
        app.buttons["workoutEndTime.finishAtPicked"].tap()

        XCTAssertTrue(app.staticTexts["ワークアウト完了"].waitForExistence(timeout: 15), "completion not shown")
        XCTAssertTrue(text(app, containing: "1:00:").exists, "duration is not the hour to the last set")
        XCTAssertFalse(text(app, containing: "8:00:").exists)
    }

    @MainActor
    func testAFreeWorkoutFinishCanBeCancelledThenEndedNow() throws {
        let app = launch()
        openFreeWorkoutWithOneSet(app)
        finishFreeWorkout(app)

        XCTAssertTrue(app.navigationBars["終了時刻の確認"].waitForExistence(timeout: 10), "end-time sheet not shown")
        snapshot("free-end-time")
        app.buttons["workoutEndTime.cancel"].tap()
        XCTAssertFalse(app.navigationBars["終了時刻の確認"].waitForExistence(timeout: 2), "sheet stayed")
        // Nothing was finished and the logged set is still there.
        let set1 = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "セット 1、")).firstMatch
        XCTAssertTrue(set1.waitForExistence(timeout: 5) && set1.label.contains("完了"), "the logged set was lost")
        XCTAssertFalse(app.staticTexts["ワークアウト完了"].exists)

        finishFreeWorkout(app)
        XCTAssertTrue(app.buttons["workoutEndTime.finishNow"].waitForExistence(timeout: 10))
        app.buttons["workoutEndTime.finishNow"].tap()
        XCTAssertTrue(app.staticTexts["ワークアウト完了"].waitForExistence(timeout: 15), "completion not shown")
        // Ended now: the full 8 hours are kept, nothing shortened.
        XCTAssertTrue(text(app, containing: "8:00:").exists, "a long workout ended now was shortened")
    }

    @MainActor
    func testAFreeWorkoutWithNothingLoggedIsDiscardedWithoutAsking() throws {
        let app = launch()
        let start = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 15))
        for _ in 0..<6 where !start.isHittable { app.swipeUp() }
        start.tap()
        XCTAssertTrue(app.buttons["種目を追加"].waitForExistence(timeout: 15))
        finishFreeWorkout(app)
        XCTAssertFalse(app.navigationBars["終了時刻の確認"].waitForExistence(timeout: 3), "asked for a workout with no duration to save")
    }
}

/// A routine's 「種目を追加」 picks from the same catalogue as the free
/// workout; typing a name stays available as its own action.
final class RoutineExercisePickerUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func openRoutineEditor() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-completion-flow"]
        app.launchFresh()
        let trainingTab = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(trainingTab.waitForExistence(timeout: 20))
        trainingTab.tap()
        let routine = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "完了フローテスト")).firstMatch
        XCTAssertTrue(routine.waitForExistence(timeout: 15))
        for _ in 0..<6 where !routine.isHittable { app.swipeUp() }
        routine.tap()
        XCTAssertTrue(app.navigationBars["ルーティン詳細"].waitForExistence(timeout: 10))
        return app
    }

    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable, "\(element) is not reachable")
    }

    func testAddingFromTheCatalogueAddsThatExercise() {
        let app = openRoutineEditor()
        let add = app.buttons["routineEditor.addExercise"]
        scrollTo(add, in: app)
        add.tap()

        XCTAssertTrue(app.navigationBars["種目を追加"].waitForExistence(timeout: 10), "the picker did not open")
        let search = app.textFields["種目を検索"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("ダンベルプレス")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "ダンベルプレス")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "ダンベルプレス is not offered")
        row.tap()

        XCTAssertTrue(app.navigationBars["ルーティン詳細"].waitForExistence(timeout: 10), "did not return to the routine")
        let added = app.textFields.matching(NSPredicate(format: "value == %@", "ダンベルプレス")).firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 5), "the chosen exercise was not added to the routine")
    }

    func testTypingANameStillAddsACustomExercise() {
        let app = openRoutineEditor()
        let custom = app.buttons["routineEditor.addCustomExercise"]
        scrollTo(custom, in: app)
        custom.tap()
        let added = app.textFields.matching(NSPredicate(format: "value == %@", "新しい種目")).firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 5), "名前を入力して追加 did not add an editable step")
        XCTAssertFalse(app.navigationBars["種目を追加"].exists, "the custom action opened the picker")
    }
}
