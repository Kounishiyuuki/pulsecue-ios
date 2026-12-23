//
//  HomeProgressUITests.swift
//  Pulse CueUITests
//
//  Drives the real screens over the seeded-history fixture: Home surfaces a
//  トレーニング section, and the Progress screen shows this-week volume and
//  per-exercise progress.
//

import XCTest

final class HomeProgressUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func launch(route: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-debug-glass-ui-route", route]
        app.launchFresh()
        return app
    }

    @MainActor
    func testHomeShowsTrainingSection() throws {
        let app = launch(route: "home")
        // The workout-progress block appears once there is history.
        XCTAssertTrue(app.staticTexts["トレーニング"].waitForExistence(timeout: 12), "training section not shown on Home")
    }

    @MainActor
    func testProgressScreenShowsWeeklyAndExerciseProgress() throws {
        let app = launch(route: "progress")
        XCTAssertTrue(app.staticTexts["今週"].waitForExistence(timeout: 12), "weekly summary not shown")
        XCTAssertTrue(app.staticTexts["種目の進捗"].waitForExistence(timeout: 6), "exercise progress section not shown")
        // An exercise row opens that exercise's history.
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "チェストプレス")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 6), "no exercise progress row shown")
        row.tap()
        XCTAssertTrue(app.navigationBars["チェストプレス"].waitForExistence(timeout: 6), "exercise history did not open")
        XCTAssertTrue(app.staticTexts["自己ベスト"].waitForExistence(timeout: 6), "personal bests not shown")
    }

    @MainActor
    func testProgressWithWeightsShowsVolumeRecordsAndStrengthHistory() throws {
        let app = launch(route: "progress-strength")
        XCTAssertTrue(app.staticTexts["総ボリューム"].waitForExistence(timeout: 12), "weekly volume not shown")
        XCTAssertTrue(app.staticTexts["最近の自己ベスト"].waitForExistence(timeout: 6), "recent records not shown")
        let bench = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "ベンチプレス")).firstMatch
        XCTAssertTrue(bench.waitForExistence(timeout: 6), "bench press row not shown")
        bench.tap()
        XCTAssertTrue(app.navigationBars["ベンチプレス"].waitForExistence(timeout: 6), "bench press history did not open")
        XCTAssertTrue(app.buttons["最大重量"].waitForExistence(timeout: 6), "metric picker not shown")
    }
}

/// 今日の記録: 続きを入力 walks the missing fields one sheet at a time, while a
/// card still opens a single edit. Runs on the quick-plan fixture's in-memory
/// store, which starts the day with nothing recorded.
final class DailyRecordSequenceUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func save(sheet title: String, typing text: String? = nil, in app: XCUIApplication) {
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: 10), "\(title) sheet did not open")
        if let text {
            let field = app.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5), "\(title) has no text field")
            field.tap()
            field.typeText(text)
        }
        bar.buttons["保存"].tap()
    }

    @MainActor
    func testContinueRecordingAdvancesThroughMissingFieldsToFourOfFour() throws {
        let app = launchedApp()
        let cta = app.buttons["today.record.continue"]
        XCTAssertTrue(cta.waitForExistence(timeout: 20), "続きを入力 not shown with 0 / 4")
        cta.tap()

        save(sheet: "摂取カロリー", typing: "1800", in: app)
        save(sheet: "運動消費カロリー", typing: "300", in: app)
        save(sheet: "睡眠時間", in: app)
        save(sheet: "体重（kg）", in: app)

        XCTAssertTrue(app.staticTexts["4 / 4 入力済み"].waitForExistence(timeout: 10), "count did not reach 4 / 4")
        XCTAssertFalse(app.navigationBars["体重（kg）"].exists, "flow did not end after the last field")
        XCTAssertFalse(cta.exists, "続きを入力 still shown when everything is recorded")
    }

    @MainActor
    func testCancelEndsContinuousEntry() throws {
        let app = launchedApp()
        let cta = app.buttons["today.record.continue"]
        XCTAssertTrue(cta.waitForExistence(timeout: 20))
        cta.tap()

        let bar = app.navigationBars["摂取カロリー"]
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        bar.buttons["キャンセル"].tap()

        XCTAssertTrue(cta.waitForExistence(timeout: 10))
        XCTAssertFalse(app.navigationBars["運動消費カロリー"].waitForExistence(timeout: 2), "cancel advanced to the next field")
        XCTAssertTrue(app.staticTexts["0 / 4 入力済み"].exists)
    }

    @MainActor
    func testCardEntryIsASingleEdit() throws {
        let app = launchedApp()
        XCTAssertTrue(app.buttons["today.record.continue"].waitForExistence(timeout: 20))

        let card = app.buttons["消費 未入力"]
        scrollUntilHittable(card, in: app, named: "消費 card")
        card.tap()
        save(sheet: "運動消費カロリー", typing: "250", in: app)

        XCTAssertFalse(app.navigationBars["睡眠時間"].waitForExistence(timeout: 2), "card entry continued to another field")
        XCTAssertFalse(app.navigationBars["摂取カロリー"].exists, "card entry continued to another field")
        app.swipeDown()
        XCTAssertTrue(app.staticTexts["1 / 4 入力済み"].waitForExistence(timeout: 10))
    }
}

/// #287: the one-time 休憩終了をお知らせ card on Home.
final class RestNotificationPrimerUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaterDismissesTheCardForGood() throws {
        let app = XCUIApplication()
        app.launchArguments += [RestNotificationPrimerUITestArgument]
        app.launchFresh()
        let home = app.tabBars.buttons["ホーム"]
        XCTAssertTrue(home.waitForExistence(timeout: 20))
        home.tap()
        let card = app.descendants(matching: .any)["home.restNotificationPrimer"].firstMatch
        for _ in 0..<6 where !card.exists { app.swipeUp() }
        guard card.waitForExistence(timeout: 5) else {
            throw XCTSkip("iOS has already been asked about notifications on this simulator")
        }
        XCTAssertTrue(card.staticTexts["休憩終了をお知らせ"].exists || app.staticTexts["休憩終了をお知らせ"].exists)
        let later = app.buttons["あとで"].firstMatch
        if !later.isHittable { app.swipeUp() }
        later.tap()
        XCTAssertFalse(card.waitForExistence(timeout: 2), "あとで did not close the card")

        // A plain relaunch (no reset) does not ask again.
        app.terminate()
        let plain = XCUIApplication()
        plain.launchFresh()
        XCTAssertTrue(plain.tabBars.buttons["ホーム"].waitForExistence(timeout: 20))
        plain.tabBars.buttons["ホーム"].tap()
        for _ in 0..<6 { plain.swipeUp() }
        XCTAssertFalse(plain.descendants(matching: .any)["home.restNotificationPrimer"].firstMatch.exists,
                       "the card came back after あとで")
    }
}

private let RestNotificationPrimerUITestArgument = "-pulsecue-ui-test-notification-primer"
