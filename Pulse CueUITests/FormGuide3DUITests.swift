//
//  FormGuide3DUITests.swift
//  Pulse CueUITests
//
//  Uses the DEBUG-only deterministic launch route
//  (`-pulsecue-ui-test-form-guide-3d`) to open the 3D Form Guide directly,
//  so the guide's structure can be asserted (and screenshots captured)
//  without the multi-step gym→plan navigation. Does not assert pixel-level
//  3D correctness — only that the surrounding UI is present and usable.
//

import XCTest

final class FormGuide3DUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    @MainActor
    func testFormGuide3DRouteOpensAndHasControls() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-pulsecue-ui-test-form-guide-3d",
                                "-pulsecue-ui-test-exercise-id", "machine_chest_press"]
        app.launchFresh()

        // Guide opened.
        XCTAssertTrue(app.navigationBars["フォームガイド"].waitForExistence(timeout: 8),
                      "Form Guide did not open via the deterministic route")

        // Attach a screenshot for manual review.
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "form-guide-3d-chest-press"
        shot.lifetime = .keepAlways
        add(shot)

        // Playback + speed + camera controls exist.
        XCTAssertTrue(app.buttons["再生"].exists || app.buttons["一時停止"].exists,
                      "play/pause control missing")
        XCTAssertTrue(app.buttons["再生速度 0.5x"].exists, "0.5x control missing")
        XCTAssertTrue(app.buttons["再生速度 1.0x"].exists, "1.0x control missing")

        // The camera row sits below the fixed-height 3D canvas. On compact
        // heights SwiftUI does not materialize it until the sheet scrolls.
        app.swipeUp()
        let frontCamera = app.buttons["視点 正面"]
        let sideCamera = app.buttons["視点 側面"]
        XCTAssertTrue(frontCamera.waitForExistence(timeout: 3) || sideCamera.waitForExistence(timeout: 3),
                      "camera preset control missing")

        // Text guide remains accessible through progressive disclosure.
        let textGuide = app.buttons["テキストガイドを表示"]
        XCTAssertTrue(textGuide.waitForExistence(timeout: 3),
                      "text guide disclosure missing")
        textGuide.tap()
        XCTAssertTrue(app.staticTexts["基本の動き"].waitForExistence(timeout: 3),
                      "expanded text guide section missing")

        // Dismiss works: closing returns to the isolated debug fixture root
        // (mutable state, not a constant binding).
        app.buttons["閉じる"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Form Guide 3D デバッグルート"].waitForExistence(timeout: 5),
                      "did not return to debug fixture root after dismiss")

        // Reopening works.
        app.buttons["debug-open-form-guide"].tap()
        XCTAssertTrue(app.navigationBars["フォームガイド"].waitForExistence(timeout: 5),
                      "guide did not reopen")
        app.buttons["閉じる"].firstMatch.tap()
    }
}
