//
//  AppPreferencesSection.swift
//  Pulse Cue
//
//  アプリ設定 — how the app behaves, plus help and version.
//
//  Nothing here is about you; it is all about the app. That is the line that
//  separates this section from 体と目標 and ヘルスケア, and the reason the
//  training features that once shared this screen now live under
//  トレーニング → その他の機能: registering a gym is a training task, not app
//  configuration.
//
//  The notification permission alert and the onboarding replay sheet are
//  presented from here, because the controls that raise them are here.
//

import SwiftUI
import UserNotifications

struct AppPreferencesSection: View {
    @EnvironmentObject private var settings: SettingsStore

    @State private var notificationAuthStatus: UNAuthorizationStatus = .notDetermined
    /// What iOS lets an allowed notification do: a rest notification that is
    /// scheduled can still go unseen or unheard when these are off.
    @State private var notificationDelivery = RestNotificationDelivery()
    @State private var showNotificationAlert = false
    @State private var showOnboardingReplay = false
    @AppStorage(AppearancePreference.storageKey) private var appearance = AppearancePreference.defaultValue.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
#if DEBUG
            developerToolsSection
#endif
            appSettingsCard
            helpCard
            appInfoCard
        }
        .onAppear { refreshNotificationStatus() }
        // Back from iOS Settings: show what was decided there.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshNotificationStatus()
        }
        .alert("通知が無効です", isPresented: $showNotificationAlert) {
            Button("設定を開く") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("了解", role: .cancel) {}
        } message: {
            Text("iOS の設定アプリで通知を許可してください。")
        }
        .sheet(isPresented: $showOnboardingReplay) {
            OnboardingView(primaryTitle: "閉じる") {
                showOnboardingReplay = false
            }
        }
    }

    // MARK: - App behaviour

    private var appSettingsCard: some View {
        SettingsChrome.glassCard {
            VStack(alignment: .leading, spacing: 14) {
                SettingsChrome.sectionHeader(icon: "gearshape.fill", title: "アプリ設定")

                VStack(alignment: .leading, spacing: 8) {
                    Text("外観")
                        .font(.subheadline.weight(.semibold))
                    Picker("外観", selection: appearanceBinding) {
                        ForEach(AppearancePreference.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("settings.appearance")
                }

                Divider().opacity(0.4)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("標準の休憩時間")
                                .font(.subheadline.weight(.semibold))
                            Text("ルーティンで指定しない場合の初期値")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Text("\(settings.defaultRestSeconds) 秒")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                    }
                    Stepper(
                        "標準の休憩時間を調整",
                        value: $settings.defaultRestSeconds,
                        in: 0...600,
                        step: 15
                    )
                    .labelsHidden()
                    .accessibilityValue("\(settings.defaultRestSeconds) 秒")
                }

                Divider().opacity(0.4)

                VStack(alignment: .leading, spacing: 6) {
                    Toggle("休憩終了の通知を許可する", isOn: notificationBinding)
                    Text(notificationStatusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Divider().opacity(0.4)

                VStack(alignment: .leading, spacing: 6) {
                    Toggle("休憩終了時にビープ音を鳴らす", isOn: $settings.soundEnabled)
                    Toggle("休憩終了時に触覚で知らせる", isOn: $settings.hapticsEnabled)
                    restEndPreview
                    Toggle("ランナー表示中は画面を常時点灯", isOn: $settings.keepScreenOn)
                }
            }
        }
    }

    /// An unknown stored value shows (and is treated) as ダーク.
    private var appearanceBinding: Binding<AppearancePreference> {
        Binding(
            get: { AppearancePreference(stored: appearance) },
            set: { appearance = $0.rawValue }
        )
    }

    // MARK: - Rest-end preview

    /// The rest end's own feedback, played on demand: 振動を試す is the
    /// vibration alone, 音と振動を試す is exactly what a natural end plays
    /// with the switches as they are. Feeling one and not the other tells a
    /// device setting apart from the timer path.
    private var restEndPreview: some View {
        HStack(spacing: 12) {
            Button("振動を試す") {
                SoundHapticManager.playRestEndFeedback(soundEnabled: false, hapticsEnabled: settings.hapticsEnabled)
            }
            .disabled(!settings.hapticsEnabled)
            Button("音と振動を試す") {
                SoundHapticManager.playRestEndFeedback(
                    soundEnabled: settings.soundEnabled, hapticsEnabled: settings.hapticsEnabled)
            }
            .disabled(!settings.soundEnabled && !settings.hapticsEnabled)
        }
        .buttonStyle(.bordered)
        .font(.subheadline)
        .accessibilityIdentifier("settings.restEndPreview")
    }

    // MARK: - Notifications

    private var notificationBinding: Binding<Bool> {
        Binding(
            get: { settings.notificationsEnabled },
            set: { newValue in
                if newValue {
                    NotificationManager.shared.requestAuthorization { granted in
                        settings.notificationsEnabled = granted
                        if !granted {
                            showNotificationAlert = true
                        }
                        refreshNotificationStatus()
                    }
                } else {
                    settings.notificationsEnabled = false
                    NotificationManager.shared.removeAllPending()
                }
            }
        )
    }

    private var notificationStatusText: String {
        RestNotificationDelivery.statusText(status: notificationAuthStatus, delivery: notificationDelivery)
    }

    private func refreshNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { osSettings in
            let delivery = RestNotificationDelivery(osSettings)
            DispatchQueue.main.async { notificationDelivery = delivery }
        }
        NotificationManager.shared.getAuthorizationStatus { status in
            notificationAuthStatus = status
            let authorized = (status == .authorized || status == .provisional)
            if !authorized && settings.notificationsEnabled {
                settings.notificationsEnabled = false
            }
        }
    }

    // MARK: - Help / app information

    private var helpCard: some View {
        SettingsChrome.glassCard {
            VStack(alignment: .leading, spacing: 14) {
                SettingsChrome.sectionHeader(icon: "questionmark.circle.fill", title: "ヘルプ")
                Button {
                    showOnboardingReplay = true
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("アプリの使い方をもう一度見る")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("PulseCue でできることと、データの保存についての案内を表示します。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var appInfoCard: some View {
        SettingsChrome.glassCard {
            VStack(alignment: .leading, spacing: 14) {
                SettingsChrome.sectionHeader(icon: "info.circle.fill", title: "アプリ情報")
                HStack {
                    Text("名称").foregroundStyle(.secondary)
                    Spacer()
                    Text("PulseCue").font(.subheadline.weight(.semibold))
                }
                HStack {
                    Text("バージョン").foregroundStyle(.secondary)
                    Spacer()
                    Text(appVersion).font(.subheadline.weight(.semibold))
                }
            }
            .font(.subheadline)
        }
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }

#if DEBUG
    // MARK: - Developer tools

    /// DEBUG-only developer / QA tools, grouped into one quiet section so they
    /// never read like a normal user feature. Compiled only in DEBUG builds —
    /// the shipping app shows none of this. Navigation destinations are
    /// unchanged.
    private var developerToolsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                PulseSectionHeader("開発者ツール", icon: "ladybug")
                PulseStatusBadge("DEBUG", kind: .warning)
            }
            Text("AIプラン相談の通信経路を確認するための開発・QA専用ツールです。通常のAIプラン相談とは別物で、リリース版には含まれません。")
                .font(.caption)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            qaRow(
                title: "AI endpoint QA",
                subtitle: "ローカルのモックエンドポイントで通信経路を確認（トークンなし）。",
                badges: [("LOCAL", .info), ("MOCK", .info)]
            ) {
                MockAITrainingPlanChatView(endpointConfiguration: .debugLocalMock)
            }

            Divider().overlay(AppTheme.separator)

            qaRow(
                title: "AI endpoint QA（fake token）",
                subtitle: "フェイクの有効トークンでサーバーの mock-auth 成功経路を確認。",
                badges: [("LOCAL", .info), ("FAKE TOKEN", .warning)]
            ) {
                MockAITrainingPlanChatView(endpointConfiguration: .debugLocalMockWithFakeToken())
            }

            Divider().overlay(AppTheme.separator)

            qaRow(
                title: "API ヘルス確認",
                subtitle: "入力したベースURLの /api/health を手動確認（読み取り専用・トークンなし・保存なし）。",
                badges: [("DEBUG", .warning), ("READ-ONLY", .info)]
            ) {
                APIHealthQAView()
            }

            Divider().overlay(AppTheme.separator)

            DebugWorkoutSyncGateRow()
        }
        .pulseCard()
    }

    /// Compact, low-emphasis navigation row for a DEBUG QA destination —
    /// deliberately quieter than the normal feature cards.
    private func qaRow<Destination: View>(
        title: String,
        subtitle: String,
        badges: [(String, PulseStatusBadge.Kind)],
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    HStack(spacing: 6) {
                        ForEach(Array(badges.enumerated()), id: \.offset) { _, badge in
                            PulseStatusBadge(badge.0, kind: badge.1)
                        }
                    }
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(AppTheme.textSecondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
#endif
}

#if DEBUG
/// DEBUG-only switch for the existing workout/routine sync gate, so a device
/// QA run keeps sync on after the app is reopened from the home screen.
/// Changes only this device's gate: the server's allowlist and pause still
/// decide whether anything is accepted. Turning it off deletes nothing —
/// journal, acks, cursors and pending records stay for the next time.
struct DebugWorkoutSyncGateRow: View {
    @Environment(\.workoutSync) private var workoutSync
    @State private var debugOverride = WorkoutSyncFeature.debugOverride()
    private let launchValue = WorkoutSyncFeature.launchValue()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { debugOverride },
                set: { newValue in
                    UserDefaults.standard.set(newValue, forKey: WorkoutSyncFeature.debugOverrideKey)
                    debugOverride = newValue
                    workoutSync?.requestSync()
                }
            )) {
                HStack(spacing: 6) {
                    Text("クラウド同期")
                        .font(.subheadline.weight(.medium))
                    PulseStatusBadge("DEBUG", kind: .warning)
                }
            }
            .disabled(launchValue != nil)
            Text(statusText)
                .font(.caption2)
                .foregroundStyle(AppTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusText: String {
        let effective = WorkoutSyncFeature.resolve(launchValue: launchValue, debugOverride: debugOverride)
        let state = effective ? "現在: オン" : "現在: オフ"
        if launchValue != nil {
            return "\(state)（起動引数で指定中。このスイッチより優先されます）"
        }
        return "\(state)（再起動後も保持。オフにしても未同期の記録は消えません）"
    }
}
#endif
