//
//  UITestSupport.swift
//  Pulse CueUITests
//
//  The navigation boilerplate every route test repeats.
//
//  Four files had grown their own copy of "launch past onboarding, tap a tab,
//  wait for the screen" — and they had drifted: two skipped onboarding with a
//  fixture, two launched bare and so depended on the simulator still holding a
//  completed-onboarding flag from an earlier run.
//
//  Two rules these follow, because a bad helper is worse than a copy:
//
//  **Failures name the caller.** Every helper takes `file`/`line` and forwards
//  them, so a failure points at the test that asked rather than at this file.
//
//  **No sleeps.** Waiting is always on a condition with a timeout. A helper
//  that papered over a slow screen with a fixed delay would make every test
//  slower and still be flaky.
//

import XCTest

extension XCUIApplication {
    /// The first launch of a test: from a known state, in Dark.
    ///
    /// `-pulsecue-ui-test-fresh-state` makes the app delete what an earlier
    /// test can leave outside its fixture store (Runner / Free Workout
    /// recovery, the rest binding, the Quick Plan fixture's on-disk store).
    /// It is removed again after this launch, so a later `launch()` in the
    /// same test is a real relaunch that must find what was left.
    ///
    /// Dark is the app's default; it is pinned by launch argument so neither
    /// a stored choice nor the simulator decides it. Tests about the
    /// appearance setting itself pass `pinDarkAppearance: false`.
    func launchFresh(pinDarkAppearance: Bool = true) {
        // Must equal the app's `PulseCueUITestSupport.freshStateArgument`,
        // which this target cannot import. A unit test reads this line and
        // fails when the two differ (#326).
        let fresh = "-pulsecue-ui-test-fresh-state"
        launchArguments.append(fresh)
        if pinDarkAppearance && !launchArguments.contains("-appearance.preference") {
            launchArguments += ["-appearance.preference", "dark"]
        }
        launch()
        launchArguments.removeAll { $0 == fresh }
    }
}

extension XCTestCase {

    /// A launched app, past onboarding, from a fresh state.
    ///
    /// The quick-plan fixture is a DEBUG-only argument that skips onboarding
    /// and seeds a gym. It keeps an on-disk store of its own (so relaunch
    /// tests can use it), which `launchFresh()` deletes first.
    func launchedApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments.append("-pulsecue-ui-test-quick-plan-flow")
        app.launchFresh()
        return app
    }

    /// Waits until `element` stops moving: a lazy list still laying out, or a
    /// scroll still decelerating, moves it between the moment XCUITest reads
    /// its frame and the moment it taps. Polls the frame; never a fixed delay.
    @discardableResult
    func waitUntilSettled(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var last = element.exists ? element.frame : .null
        var stableReads = 0
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let now = element.exists ? element.frame : .null
            stableReads = (now == last && !now.isNull) ? stableReads + 1 : 0
            if stableReads >= 2 { return true }
            last = now
        }
        return false
    }

    /// Waits for a control to show a chosen value, e.g. a Menu after one of
    /// its options was tapped.
    @discardableResult
    func waitForLabel(_ element: XCUIElement, containing text: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@", text)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    /// Opens a bottom tab and waits for its screen.
    ///
    /// - Parameter screen: the navigation title to wait for. Defaults to the
    ///   tab's own label, which is the same string on every current tab.
    @discardableResult
    func openTab(
        _ tab: String,
        screen: String? = nil,
        in app: XCUIApplication,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIApplication {
        let button = app.tabBars.buttons[tab]
        XCTAssertTrue(
            button.waitForExistence(timeout: timeout),
            "\(tab) tab not found",
            file: file, line: line
        )
        button.tap()

        let title = screen ?? tab
        XCTAssertTrue(
            app.navigationBars[title].waitForExistence(timeout: 15),
            "\(tab) did not open",
            file: file, line: line
        )
        return app
    }

    /// Scrolls until `element` is hittable, or gives up and says so.
    ///
    /// Lazy stacks do not build rows that are far off-screen, so `exists` is
    /// not enough to reach one. Bounded rather than looping forever: a missing
    /// row should fail the test, not hang it.
    func scrollUntilHittable(
        _ element: XCUIElement,
        in app: XCUIApplication,
        maxSwipes: Int = 6,
        named name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for _ in 0..<maxSwipes {
            // Judged only once the scroll has come to rest: mid-deceleration
            // an element passing under the tab bar reads as not hittable.
            // Judged only once it has stopped: a frame still moving says
            // nothing about whether it will be hittable (#326).
            let settled = element.exists && waitUntilSettled(element)
            if settled && element.isHittable { return }
            app.swipeUp()
        }
        let settled = element.exists && waitUntilSettled(element)
        XCTAssertTrue(
            settled && element.isHittable,
            "\(name) never came into reach after \(maxSwipes) swipes"
                + (element.exists && !settled ? " (still moving when last read)" : ""),
            file: file, line: line
        )
    }

    /// Opens 「その他の機能」 from the Training root.
    ///
    /// The six occasional destinations used to be listed on the root itself,
    /// below the routine library — which put them further away the more
    /// routines the user had. They now sit behind one entry at a fixed
    /// position, so every test that wants one goes through here.
    @discardableResult
    func openTrainingMore(
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIApplication {
        let entry = app.buttons["その他の機能"].firstMatch
        XCTAssertTrue(
            entry.waitForExistence(timeout: 15),
            "the その他の機能 entry is missing from Training",
            file: file, line: line
        )
        scrollUntilHittable(entry, in: app, named: "その他の機能", file: file, line: line)
        entry.tap()

        XCTAssertTrue(
            app.navigationBars["その他の機能"].waitForExistence(timeout: 15),
            "その他の機能 did not open",
            file: file, line: line
        )
        return app
    }
}
