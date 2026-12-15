//
//  AppTheme.swift
//  Pulse Cue
//
//  Created by Codex.
//

import SwiftUI
import UIKit

enum AppTheme {
    /// Midnight Pulse foundation. The aliases at the top are intentionally
    /// kept because older screens still use them directly.
    static let background = surface
    static let cardBackground = surfaceCard
    static let cardBorder = overlay(0.08)
    static let shadow = dynamicColor(light: (0, 0, 0, 0.10), dark: (0, 0, 0, 0.28))
    static let highlight = accent

    // MARK: - Midnight Pulse foundation

    /// Deep blue-green app background in dark; a cool, faintly teal paper in
    /// light. Which one is shown follows `AppearancePreference`, applied once
    /// per presentation, so a sheet never disagrees with the screen under it.
    static let surface = dynamicColor(
        light: (0.937, 0.957, 0.953, 1.0),
        dark: (0.027, 0.063, 0.067, 1.0)
    )

    /// Flat elevated surface for ordinary cards.
    static let surfaceCard = dynamicColor(
        light: (1.0, 1.0, 1.0, 1.0),
        dark: (0.055, 0.118, 0.122, 1.0)
    )

    /// Quiet teal-gray hairline border for structure without glow.
    static let separator = dynamicColor(
        light: (0.10, 0.27, 0.28, 0.16),
        dark: (0.35, 0.49, 0.49, 0.24)
    )

    /// Restrained teal reserved for actions, selection and important values.
    /// Light uses a deeper teal of the same hue: the dark-mode teal is too pale
    /// to read as text or as a selection on a light card.
    static let accent = dynamicColor(
        light: (0.031, 0.510, 0.522, 1.0),
        dark: (0.322, 0.820, 0.820, 1.0)
    )

    /// Low-emphasis accent tint for secondary fills and badges.
    static let accentSoft = accent.opacity(0.12)

    /// Deeper teal for filled controls carrying white labels.
    static let accentFilled = dynamicColor(
        light: (0.075, 0.439, 0.451, 1.0),
        dark: (0.075, 0.439, 0.451, 1.0)
    )

    // MARK: - PulseCue Glass palette

    /// Atmospheric colors inspired by the product's calm teal identity.
    /// These are background/light roles, never replacements for semantic text.
    static let deepSpace = dynamicColor(light: (0.910, 0.937, 0.933, 1.0), dark: (0.012, 0.035, 0.039, 1.0))
    static let deepGlass = dynamicColor(light: (0.780, 0.900, 0.890, 1.0), dark: (0.035, 0.157, 0.165, 1.0))
    static let reflectedBlue = dynamicColor(light: (0.700, 0.860, 0.870, 1.0), dark: (0.180, 0.390, 0.396, 1.0))
    static let edgeBlue = dynamicColor(light: (0.200, 0.460, 0.470, 1.0), dark: (0.290, 0.570, 0.570, 1.0))
    static let iceLight = dynamicColor(light: (0.110, 0.470, 0.470, 1.0), dark: (0.690, 0.900, 0.890, 1.0))
    /// The rest timer's arc: a colder blue than `iceLight`, so the countdown
    /// reads as its own instrument against the teal glass.
    static let restIce = Color(red: 0.560, green: 0.860, blue: 1.000)
    static let restIceDeep = Color(red: 0.200, green: 0.520, blue: 0.860)
    /// The rest colour where it sits on an ordinary card rather than inside
    /// the dark rest instrument: `restIce` in dark, a deeper blue in light.
    static let restAccent = dynamicColor(light: (0.090, 0.420, 0.720, 1.0), dark: (0.560, 0.860, 1.000, 1.0))

    static let atmosphericBase = dynamicColor(
        light: (0.937, 0.957, 0.953, 1.0),
        dark: (0.027, 0.063, 0.067, 1.0)
    )
    static let glassEdge = dynamicColor(
        light: (0.10, 0.30, 0.30, 0.14),
        dark: (0.60, 0.90, 0.88, 0.16)
    )

    /// Calm, trustworthy status colors.
    static let success = dynamicColor(
        light: (0.18, 0.60, 0.36, 1.0),
        dark: (0.36, 0.78, 0.52, 1.0)
    )
    static let warning = dynamicColor(
        light: (0.85, 0.55, 0.16, 1.0),
        dark: (0.96, 0.70, 0.34, 1.0)
    )
    static let info = accent

    /// Explicit text roles remain readable even inside UIKit-backed surfaces.
    static let textPrimary = dynamicColor(light: (0.067, 0.122, 0.125, 1.0), dark: (0.902, 0.941, 0.929, 1.0))
    static let textSecondary = dynamicColor(light: (0.318, 0.400, 0.396, 1.0), dark: (0.596, 0.690, 0.675, 1.0))

    /// Softer shadow than the legacy card shadow.
    static let softShadow = dynamicColor(light: (0, 0, 0, 0.07), dark: (0, 0, 0, 0.20))

    /// Text and icons on a solid `accent` fill (badges, selected chips):
    /// black on the bright dark-mode teal, white on the deeper light teal.
    static let onAccent = dynamicColor(light: (1, 1, 1, 1), dark: (0, 0, 0, 1))

    /// The far end of a screen's vertical gradient: black in dark, a slightly
    /// deeper paper in light.
    static let screenBottom = dynamicColor(light: (0.898, 0.925, 0.922, 1.0), dark: (0, 0, 0, 1))

    /// The rest timer is an instrument and stays dark in both appearances, so
    /// its white digits and ice arc keep one look.
    static let restInstrument = Color.black

    /// The recessed well behind a focused value (the Runner's rep count, the
    /// completion summary): a darker pool in dark, a plain card in light.
    static let focusWell = dynamicColor(light: (1, 1, 1, 1), dark: (0, 0, 0, 0.34))

    /// A faint wash, hairline or divider over a surface: white on dark, an
    /// equally quiet black on light. Use instead of `Color.white.opacity(_:)`.
    static func overlay(_ opacity: Double) -> Color {
        dynamicColor(light: (0, 0, 0, min(1, opacity * 0.9)), dark: (1, 1, 1, opacity))
    }

    /// Corner radii.
    static let cardRadius: CGFloat = 22
    static let controlRadius: CGFloat = 14
    static let glassRadius: CGFloat = 22
    static let heroRadius: CGFloat = 28

    /// Consistent spacing scale.
    enum Spacing {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    /// Builds a light/dark adaptive `Color` from RGBA tuples (0...1).
    static func dynamicColor(
        light: (r: Double, g: Double, b: Double, a: Double),
        dark: (r: Double, g: Double, b: Double, a: Double)
    ) -> Color {
        Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.r, green: c.g, blue: c.b, alpha: c.a)
        })
    }
}

// MARK: - Appearance (ダーク / ライト / システム)

/// The user's appearance choice. Stored in `UserDefaults` under
/// `storageKey`, independent of any account. Dark is the default — the app
/// shipped dark-only, so an update must never turn anyone light — and any
/// unknown stored value reads as dark too.
enum AppearancePreference: String, CaseIterable, Identifiable {
    case dark
    case light
    case system

    static let storageKey = "appearance.preference"
    static let defaultValue: AppearancePreference = .dark

    var id: String { rawValue }

    init(stored raw: String?) {
        self = raw.flatMap(AppearancePreference.init(rawValue:)) ?? Self.defaultValue
    }

    /// `nil` follows the system appearance.
    var colorScheme: ColorScheme? {
        switch self {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }

    var title: String {
        switch self {
        case .dark: return "ダーク"
        case .light: return "ライト"
        case .system: return "システム"
        }
    }
}

private struct PulsePreferredColorScheme: ViewModifier {
    @AppStorage(AppearancePreference.storageKey) private var stored = AppearancePreference.defaultValue.rawValue

    func body(content: Content) -> some View {
        content.preferredColorScheme(AppearancePreference(stored: stored).colorScheme)
    }
}

extension View {
    /// The user's appearance. Applied at the root and on each presented
    /// screen that used to pin `.dark`, so sheets and covers follow it too.
    func pulsePreferredColorScheme() -> some View {
        modifier(PulsePreferredColorScheme())
    }
}
