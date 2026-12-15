//
//  MeRouteUITests.swift
//  Pulse CueUITests
//
//  That every section of マイページ actually opens, and shows its own content.
//
//  The failure this guards against has already happened in this project: a
//  screen kept compiling after its only entry point stopped being referenced,
//  and nothing noticed. Four entrances into one settings screen is the same
//  shape of risk.
//
//  Two rules these follow, both learned the hard way.
//
//  **One launch per test.** An earlier version walked all four sections in a
//  single launch, tapping the Me tab between them and assuming that returns to
//  the root. Whether it does is a SwiftUI implementation detail, not a promise
//  — and when it does not, the "no gym route here" assertions become vacuously
//  true on whatever screen happens to be showing. Each test now starts from
//  its own launch and shares navigation state with nothing.
//
//  **Assert something only that destination has.** A navigation title is a
//  string any row could set. Each route checks for content that belongs to it,
//  so opening the wrong section fails instead of passing.
//

import XCTest

final class MeRouteUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Launch


    /// A freshly launched app, already inside the named section of マイページ.
    private func appShowing(_ section: String) -> XCUIApplication {
        let app = launchedApp()

        let tab = app.tabBars.buttons["マイページ"]
        XCTAssertTrue(tab.waitForExistence(timeout: 20), "Me tab not found")
        tab.tap()

        let row = app.buttons[section].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "\(section) not found on Me")
        if !row.isHittable { app.swipeUp() }
        row.tap()

        XCTAssertTrue(
            app.navigationBars[section].waitForExistence(timeout: 15),
            "\(section) did not open"
        )
        return app
    }

    // MARK: - Each section opens and shows its own content

    func testBodyAndGoalsShowsDerivedBodyFigures() {
        let app = appShowing("体と目標")

        XCTAssertTrue(
            app.otherElements["bmr-summary"].waitForExistence(timeout: 10),
            "体と目標 opened without its BMR figure"
        )
    }

    func testHealthShowsTheHealthKitIntegration() {
        let app = appShowing("ヘルスケア")

        // One element carrying the label and its status: the row reports a
        // state, so it reads as a sentence rather than as a heading followed
        // by a loose word.
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", "ヘルスデータ連携")
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "ヘルスケア opened without the HealthKit row")
        XCTAssertTrue(
            row.label.contains("未対応") || row.label.contains("許可済み"),
            "the HealthKit row does not report a status: \(row.label)"
        )
    }

    func testHealthKitStatusIsNotOfferedAsASwitch() {
        // It used to end in a disabled `Toggle` bound to a literal — a switch
        // no action could move, which VoiceOver announced as a dimmed control.
        // This build has no HealthKit integration to turn on, so the row
        // reports state and offers no control at all.
        //
        // Safe to assert as an absence: this screen's only other control is
        // the AI transmission scope, which is a segmented picker rather than
        // a switch.
        let app = appShowing("ヘルスケア")

        XCTAssertTrue(
            app.staticTexts["AI 送信範囲"].waitForExistence(timeout: 10),
            "ヘルスケア did not finish rendering"
        )
        XCTAssertEqual(
            app.switches.count, 0,
            "the health section still offers a switch"
        )
    }

    func testAccountShowsTheServerAccountState() {
        let app = appShowing("アカウント")

        XCTAssertTrue(
            app.staticTexts["PulseCueアカウント"].waitForExistence(timeout: 10),
            "アカウント opened without the server account section"
        )
    }

    func testAppSettingsShowsTheAppInformation() {
        let app = appShowing("アプリ設定")

        XCTAssertTrue(
            app.staticTexts["バージョン"].waitForExistence(timeout: 10),
            "アプリ設定 opened without the app information card"
        )
    }

    // MARK: - Login sheet can be closed explicitly

    func testLoginSheetHasACloseButtonThatDismisses() {
        let app = appShowing("アカウント")
        openLoginSheet(in: app)

        let close = app.buttons["閉じる"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the login sheet has no close button")
        XCTAssertTrue(app.buttons["ゲストで続ける"].exists, "the guest route is gone")
        XCTAssertGreaterThanOrEqual(close.frame.width, 44)
        XCTAssertGreaterThanOrEqual(close.frame.height, 44)

        close.tap()
        XCTAssertTrue(
            app.staticTexts["PulseCueにログイン"].waitForNonExistence(timeout: 10),
            "閉じる did not dismiss the login sheet"
        )
    }

    func testLoginCloseButtonDoesNotOverlapTitleAtAccessibilitySize() {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-quick-plan-flow",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launchFresh()
        let tab = app.tabBars.buttons["マイページ"]
        XCTAssertTrue(tab.waitForExistence(timeout: 20), "Me tab not found")
        tab.tap()
        let row = app.buttons["アカウント"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "アカウント not found on Me")
        if !row.isHittable { app.swipeUp() }
        row.tap()
        openLoginSheet(in: app)

        let close = app.buttons["閉じる"]
        let title = app.staticTexts["PulseCueにログイン"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the login sheet has no close button")
        XCTAssertTrue(title.waitForExistence(timeout: 10), "login title missing")
        XCTAssertFalse(close.frame.intersects(title.frame), "閉じる overlaps the title at AX size")
    }

    private func openLoginSheet(in app: XCUIApplication) {
        // The row's label is its title and caption joined, so match the title.
        let entry = app.buttons
            .matching(NSPredicate(format: "label BEGINSWITH %@", "ログイン・アカウント設定"))
            .firstMatch
        for _ in 0..<4 where !(entry.exists && entry.isHittable) { app.swipeUp() }
        XCTAssertTrue(entry.waitForExistence(timeout: 10), "login entry not found")
        entry.tap()
        XCTAssertTrue(
            app.staticTexts["PulseCueにログイン"].waitForExistence(timeout: 10),
            "the login sheet did not open"
        )
    }

    // MARK: - Account deletion
    //
    //  The destructive control renders only for an authenticated account, and
    //  these run as a guest. So this asserts the guest contract — the account
    //  section is present and correctly offers nothing destructive — rather
    //  than claiming to have found a delete button it cannot reach. The name
    //  says what it checks.
    //
    //  Covering the authenticated case needs a signed-in fixture, which is a
    //  follow-up rather than something to fake here.

    func testAGuestAccountSectionOffersNoDestructiveAction() {
        let app = appShowing("アカウント")

        XCTAssertTrue(
            app.staticTexts["PulseCueアカウント"].waitForExistence(timeout: 10),
            "account section did not render"
        )
        XCTAssertFalse(
            app.buttons["アカウントを削除"].exists,
            "a guest was offered account deletion"
        )
    }

    // MARK: - Gym belongs to Training, checked from every section
    //
    //  One test per section, each from its own launch. The duplicate that
    //  survived an earlier pass was in Account — not where anyone was looking
    //  — so every section is checked, and none can mask another by leaving the
    //  navigation stack somewhere unexpected.

    private func assertNoGymRoute(in app: XCUIApplication, section: String) {
        for label in ["プロフィールとジムの設定", "マイジム", "マシンカタログ"] {
            XCTAssertFalse(
                app.buttons[label].exists,
                "\(label) is reachable from Me > \(section)"
            )
        }
    }

    func testBodyAndGoalsHasNoGymRoute() {
        assertNoGymRoute(in: appShowing("体と目標"), section: "体と目標")
    }

    func testHealthHasNoGymRoute() {
        assertNoGymRoute(in: appShowing("ヘルスケア"), section: "ヘルスケア")
    }

    func testAccountHasNoGymRoute() {
        // 「プロフィールとジムの設定」 lived here and was not a profile screen:
        // it registered gyms and opened My Gym, so Account — authentication,
        // sync and deletion — was a way into gym management.
        assertNoGymRoute(in: appShowing("アカウント"), section: "アカウント")
    }

    func testAppSettingsHasNoTrainingFeatures() {
        // They moved to Training in #178. A duplicate here would undo that
        // quietly, and duplicates are what made the old screen sprawl.
        let app = appShowing("アプリ設定")

        for label in ["マイジム", "種目ライブラリ", "マシンカタログ", "週間プラン", "AI プラン相談"] {
            XCTAssertFalse(
                app.buttons[label].exists,
                "\(label) is still reachable from Me"
            )
        }
    }

    func testGymRemainsReachableFromTraining() {
        // Removing the duplicates must not remove the real one.
        let app = launchedApp()

        let training = app.tabBars.buttons["トレーニング"]
        XCTAssertTrue(training.waitForExistence(timeout: 20), "training tab not found")
        training.tap()

        // Behind その他の機能 now: the destinations moved off the root so
        // their distance stops growing with the routine library. Still
        // reachable from Training, and from nowhere else.
        openTrainingMore(in: app)
        XCTAssertTrue(
            app.buttons["マイジム"].firstMatch.waitForExistence(timeout: 15),
            "My Gym is no longer reachable from Training"
        )
    }

    // MARK: - Derived figures follow the profile being edited

    func testBodyMetricsUpdateWhileEditingTheProfile() {
        // BMR, TDEE and the target were once cached alongside the weight and
        // refreshed only on appear or on a DayLog change, so editing height on
        // this very screen left them showing figures from before the edit.
        // Only a UI test can see that: the values are rendered, and the
        // staleness lives in the view's state.
        let app = appShowing("体と目標")

        let bmr = app.otherElements["bmr-summary"].firstMatch
        XCTAssertTrue(bmr.waitForExistence(timeout: 15), "BMR summary not found")
        let before = bmr.label

        // Addressed by identifier rather than `buttons.firstMatch`, which
        // silently becomes a different control the moment one is added above.
        let heightCell = app.buttons["height-wheel"].firstMatch
        XCTAssertTrue(heightCell.waitForExistence(timeout: 10), "height cell not found")
        if !heightCell.isHittable { app.swipeUp() }
        heightCell.tap()
        let wheel = app.pickerWheels.firstMatch
        XCTAssertTrue(wheel.waitForExistence(timeout: 5), "height wheel not shown")
        // Well away from the current value, so the change is larger than any
        // rounding whatever the fixture's height is.
        let current = Int((wheel.value as? String ?? "").split(separator: " ").first ?? "") ?? 170
        wheel.adjust(toPickerWheelValue: "\(current >= 200 ? current - 10 : current + 10) cm")
        app.buttons["height-wheel-done"].tap()

        let updated = NSPredicate(format: "label != %@", before)
        expectation(for: updated, evaluatedWith: bmr)
        waitForExpectations(timeout: 10) { error in
            XCTAssertNil(
                error,
                "BMR did not update after editing height (was \(before), still \(bmr.label))"
            )
        }
    }
}

/// Appearance (ダーク / ライト / システム). XCUITest cannot read a colour
/// scheme, so these judge it the way a person would: by how bright the screen
/// is. A dark screen averages well under 0.35, a light one well over 0.55.
final class AppearanceUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// App state persists across UI-test launches on a simulator, so a
    /// failure after choosing ライト must not leave every later test light.
    override func tearDownWithError() throws {
        let app = XCUIApplication()
        app.launchArguments.append("-pulsecue-ui-test-quick-plan-flow")
        app.launchFresh(pinDarkAppearance: false)
        openAppSettings(app)
        let dark = app.buttons["ダーク"].firstMatch
        if dark.waitForExistence(timeout: 10) { dark.tap() }
        app.terminate()
    }

    /// Mean luminance (0…1) of the whole screen, by downscaling it to one pixel.
    private func brightness() -> Double {
        guard let image = XCUIScreen.main.screenshot().image.cgImage else { return -1 }
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.interpolationQuality = .medium
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
    }

    private func expect(_ light: Bool, _ screen: String, file: StaticString = #filePath, line: UInt = #line) {
        sleep(1)
        let value = brightness()
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "\(light ? "light" : "dark")-\(screen)"
        shot.lifetime = .keepAlways
        add(shot)
        print("appearance-brightness \(shot.name ?? "") \(value)")
        if light {
            XCTAssertGreaterThan(value, 0.55, "\(screen) is not light (\(value))", file: file, line: line)
        } else {
            XCTAssertLessThan(value, 0.35, "\(screen) is not dark (\(value))", file: file, line: line)
        }
    }

    private func openAppSettings(_ app: XCUIApplication) {
        let tab = app.tabBars.buttons["マイページ"]
        XCTAssertTrue(tab.waitForExistence(timeout: 20))
        tab.tap()
        let row = app.buttons["アプリ設定"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        if !row.isHittable { app.swipeUp() }
        row.tap()
        XCTAssertTrue(app.navigationBars["アプリ設定"].waitForExistence(timeout: 15))
    }

    private func choose(_ app: XCUIApplication, _ title: String) {
        let option = app.buttons[title].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 10), "\(title) not offered")
        option.tap()
    }

    /// The choice applies at once, survives a relaunch, and is left at ダーク.
    func testAChoiceAppliesAtOnceAndSurvivesARelaunch() {
        let app = XCUIApplication()
        app.launchArguments.append("-pulsecue-ui-test-quick-plan-flow")
        app.launchFresh(pinDarkAppearance: false)
        openAppSettings(app)
        choose(app, "ダーク")
        expect(false, "settings-dark")
        choose(app, "ライト")
        expect(true, "settings-light")

        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["ホーム"].waitForExistence(timeout: 20))
        expect(true, "home-after-relaunch")

        openAppSettings(app)
        XCTAssertTrue(app.buttons["ライト"].firstMatch.isSelected, "ライト not kept")
        choose(app, "ダーク")
        expect(false, "settings-back-to-dark")
    }

    /// The main screens in both appearances. The launch argument only
    /// overrides what is read; nothing is written.
    func testTheMainScreensFollowBothAppearances() {
        for light in [false, true] {
            let app = XCUIApplication()
            app.launchArguments += ["-pulsecue-ui-test-completion-flow",
                                    "-appearance.preference", light ? "light" : "dark"]
            app.launchFresh()
            XCTAssertTrue(app.tabBars.buttons["ホーム"].waitForExistence(timeout: 20))
            expect(light, "home")

            app.tabBars.buttons["トレーニング"].tap()
            XCTAssertTrue(app.buttons["このまま開始"].firstMatch.waitForExistence(timeout: 15))
            expect(light, "training")

            let routine = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "完了フローテスト")).firstMatch
            XCTAssertTrue(routine.waitForExistence(timeout: 10))
            for _ in 0..<6 where !routine.isHittable { app.swipeUp() }
            routine.tap()
            XCTAssertTrue(app.navigationBars["ルーティン詳細"].waitForExistence(timeout: 10))
            expect(light, "routine-editor")
            app.navigationBars["ルーティン詳細"].buttons.firstMatch.tap()
            let quickStart = app.buttons["このまま開始"].firstMatch
            XCTAssertTrue(quickStart.waitForExistence(timeout: 10))
            for _ in 0..<6 where !quickStart.isHittable { app.swipeUp() }
            quickStart.tap()
            XCTAssertTrue(app.staticTexts["現在の回数"].waitForExistence(timeout: 15))
            expect(light, "runner")


            let complete = app.buttons["このセットを完了して休憩へ"]
            XCTAssertTrue(complete.waitForExistence(timeout: 10))
            for _ in 0..<10 where !complete.isHittable { sleep(1) }
            complete.tap()
            XCTAssertTrue(app.staticTexts["ワークアウト完了"].waitForExistence(timeout: 15))
            expect(light, "completion")
            app.buttons["workout-completion-done"].tap()

            let history = app.buttons["履歴"].firstMatch
            XCTAssertTrue(history.waitForExistence(timeout: 15))
            history.tap()
            XCTAssertTrue(app.staticTexts["最近のトレーニング"].waitForExistence(timeout: 15))
            expect(light, "history")
            let entry = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "完了フローテスト")).firstMatch
            XCTAssertTrue(entry.waitForExistence(timeout: 10))
            entry.tap()
            sleep(1)
            expect(light, "history-detail")
            app.terminate()

            // Free Workout with a logged set, its rest bar and the RIR / kind controls.
            let free = XCUIApplication()
            free.launchArguments += ["-pulsecue-ui-test-completion-flow",
                                     "-appearance.preference", light ? "light" : "dark"]
            free.launchFresh()
            free.tabBars.buttons["トレーニング"].tap()
            let start = free.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "フリーワークアウトを開始")).firstMatch
            XCTAssertTrue(start.waitForExistence(timeout: 15))
            for _ in 0..<6 where !start.isHittable { free.swipeUp() }
            start.tap()
            free.buttons["種目を追加"].tap()
            let field = free.textFields["種目を検索"]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap(); field.typeText("ベンチ")
            let row = free.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "ベンチプレス")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.tap()
            free.buttons["セット1を完了"].firstMatch.tap()
            XCTAssertTrue(free.otherElements["freeWorkout.restBar"].waitForExistence(timeout: 10))
            expect(light, "free-workout")
            // Finish it: an open Free Workout is a draft on disk, and later
            // suites expect 「フリーワークアウトを開始」, not 「再開」.
            free.buttons["休憩を終了"].firstMatch.tap()
            free.buttons["終了"].firstMatch.tap()
            let save = free.buttons["終了して保存"]
            XCTAssertTrue(save.waitForExistence(timeout: 10))
            save.tap()
            let finished = free.buttons["workout-completion-done"]
            XCTAssertTrue(finished.waitForExistence(timeout: 15))
            finished.tap()
            free.terminate()

            let settings = XCUIApplication()
            settings.launchArguments += ["-pulsecue-ui-test-quick-plan-flow",
                                         "-appearance.preference", light ? "light" : "dark"]
            settings.launchFresh()
            openAppSettings(settings)
            expect(light, "settings")
            settings.terminate()
        }
    }
}
