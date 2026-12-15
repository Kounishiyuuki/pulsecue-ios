//
//  AppThemeContrastTests.swift
//  Pulse CueTests
//
//  Regression guard for the shared filled-accent token used by primary
//  buttons AND selected-state surfaces (chips, tiles, checkboxes, badges).
//  White text/icons sit on `AppTheme.accentFilled`, so both the light- and
//  dark-mode *resolved* colours must clear WCAG AA for normal text (4.5:1).
//
//  Non-circular by construction: the test resolves the ACTUAL UIColor the
//  app ships for each interface style and computes the WCAG contrast with the
//  standard formula — it never asserts a value produced by the code under
//  test.
//

import Testing
import UIKit
import SwiftUI
@testable import Pulse_Cue

@MainActor
struct AppThemeContrastTests {

    /// WCAG relative luminance of a resolved (opaque) colour.
    private func luminance(_ color: UIColor) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        func channel(_ v: CGFloat) -> Double {
            let d = Double(v)
            return d <= 0.03928 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
    }

    /// Contrast ratio of the given colour against pure white foreground.
    private func contrastWithWhite(_ color: UIColor) -> Double {
        (1.0 + 0.05) / (luminance(color) + 0.05)
    }

    private func resolved(_ color: Color, _ style: UIUserInterfaceStyle) -> UIColor {
        UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
    }

    @Test func accentFilledLightModeClearsAA() {
        let ratio = contrastWithWhite(resolved(AppTheme.accentFilled, .light))
        #expect(ratio >= 4.5)
    }

    @Test func accentFilledDarkModeClearsAA() {
        let ratio = contrastWithWhite(resolved(AppTheme.accentFilled, .dark))
        #expect(ratio >= 4.5)
    }

    /// The plain `accent` tint is intentionally *not* contrast-safe for white
    /// text in dark mode — this pins the reason `accentFilled` must exist, so
    /// a future refactor can't silently collapse the two tokens.
    @Test func plainAccentIsInsufficientForWhiteInDark() {
        let ratio = contrastWithWhite(resolved(AppTheme.accent, .dark))
        #expect(ratio < 4.5)
    }

    // MARK: - Two-colour contrast (Appearance)

    private func contrast(_ a: Color, on b: Color, _ style: UIUserInterfaceStyle) -> Double {
        let la = luminance(resolved(a, style)), lb = luminance(resolved(b, style))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func textRolesClearAAOnBothSurfaces(_ style: UIUserInterfaceStyle) {
        for bg in [AppTheme.surface, AppTheme.surfaceCard] {
            #expect(contrast(AppTheme.textPrimary, on: bg, style) >= 7)
            #expect(contrast(AppTheme.textSecondary, on: bg, style) >= 4.5)
        }
    }

    @Test func lightAccentReadsAsTextOnACard() {
        #expect(contrast(AppTheme.accent, on: AppTheme.surfaceCard, .light) >= 4.5)
    }

    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func onAccentClearsAAOnTheAccent(_ style: UIUserInterfaceStyle) {
        #expect(contrast(AppTheme.onAccent, on: AppTheme.accent, style) >= 4.5)
    }

    /// Dark is what shipped: its resolved values must not drift.
    @Test func darkPaletteIsUnchanged() {
        func rgb(_ c: Color) -> [Int] {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            resolved(c, .dark).getRed(&r, green: &g, blue: &b, alpha: &a)
            return [r, g, b, a].map { Int(($0 * 1000).rounded()) }
        }
        #expect(rgb(AppTheme.surface) == [27, 63, 67, 1000])
        #expect(rgb(AppTheme.surfaceCard) == [55, 118, 122, 1000])
        #expect(rgb(AppTheme.accent) == [322, 820, 820, 1000])
        #expect(rgb(AppTheme.textPrimary) == [902, 941, 929, 1000])
        #expect(rgb(AppTheme.textSecondary) == [596, 690, 675, 1000])
        #expect(rgb(AppTheme.deepSpace) == [12, 35, 39, 1000])
        #expect(rgb(AppTheme.overlay(0.08)) == [1000, 1000, 1000, 80])
        #expect(rgb(AppTheme.screenBottom) == [0, 0, 0, 1000])
        #expect(rgb(AppTheme.onAccent) == [0, 0, 0, 1000])
    }

    // MARK: - Appearance preference

    @Test func nothingStoredOrAnUnknownValueIsDark() {
        #expect(AppearancePreference(stored: nil) == .dark)
        #expect(AppearancePreference(stored: "") == .dark)
        #expect(AppearancePreference(stored: "sepia") == .dark)
        #expect(AppearancePreference(stored: "Light") == .dark)
        #expect(AppearancePreference.defaultValue == .dark)
    }

    @Test func eachChoiceRoundTripsAndMapsToItsScheme() {
        for option in AppearancePreference.allCases {
            #expect(AppearancePreference(stored: option.rawValue) == option)
        }
        #expect(AppearancePreference.dark.colorScheme == .dark)
        #expect(AppearancePreference.light.colorScheme == .light)
        #expect(AppearancePreference.system.colorScheme == nil)
        #expect(AppearancePreference.allCases.map(\.title) == ["ダーク", "ライト", "システム"])
    }

    /// Stored in standard defaults under its own key, so signing in or out
    /// (which clears account state, never this key) leaves it alone.
    @Test func theChoiceIsKeptInDefaultsUnderItsOwnKey() throws {
        let suite = "appearance-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(AppearancePreference.light.rawValue, forKey: AppearancePreference.storageKey)
        let reread = try #require(UserDefaults(suiteName: suite))
        #expect(AppearancePreference(stored: reread.string(forKey: AppearancePreference.storageKey)) == .light)
        #expect(AppearancePreference.storageKey == "appearance.preference")
    }
}
