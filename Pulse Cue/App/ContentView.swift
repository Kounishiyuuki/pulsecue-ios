//
//  ContentView.swift
//  Pulse Cue
//
//  Created by yuuki kounishi on 2026/02/06.
//

import SwiftUI
import SwiftData

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject var runnerViewModel: RunnerViewModel
    @EnvironmentObject var settings: SettingsStore
    @EnvironmentObject var authSession: AuthSessionStore
    @EnvironmentObject var serverAccount: ServerAccountStore
    @EnvironmentObject private var dataScope: WorkoutDataScopeResolver
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: AppTab = PrimaryNavigation.defaultTab
    @StateObject private var runnerPresenter = RunnerPresenter()

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                TodayView(
                    onResumeRunner: { runnerPresenter.resume(isRunning: runnerViewModel.isRunning) },
                    // Home moves to the existing Nutrition tab rather than
                    // pushing a second copy of the same screen into its stack.
                    onOpenNutrition: { selectedTab = .nutrition }
                )
            }
            .tabItem {
                Label(
                    PrimaryNavigation.label(for: .home),
                    systemImage: PrimaryNavigation.icon(for: .home)
                )
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { sessionBar }
            .tag(AppTab.home)

            // Routine selection is the root of Training; History lives inside
            // it, one tap from here, because you look at past workouts in the
            // course of deciding what to do next.
            NavigationStack {
                TrainingView(
                    onResumeRunner: {
                        runnerPresenter.resume(isRunning: runnerViewModel.isRunning)
                    }
                )
            }
            .tabItem {
                Label(
                    PrimaryNavigation.label(for: .training),
                    systemImage: PrimaryNavigation.icon(for: .training)
                )
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { sessionBar }
            .tag(AppTab.training)

            NavigationStack {
                NutritionView()
            }
            .tabItem {
                Label(
                    PrimaryNavigation.label(for: .nutrition),
                    systemImage: PrimaryNavigation.icon(for: .nutrition)
                )
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { sessionBar }
            .tag(AppTab.nutrition)

            NavigationStack {
                MeView()
            }
            .tabItem {
                Label(
                    PrimaryNavigation.label(for: .me),
                    systemImage: PrimaryNavigation.icon(for: .me)
                )
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { sessionBar }
            .tag(AppTab.me)
        }
        .tint(AppTheme.accent)
        .toolbarBackground(AppTheme.cardBackground.opacity(0.96), for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .pulsePreferredColorScheme()
        .task {
            // Shared with a Live Activity button that may have started this
            // process first (#281): wired once, whichever comes first.
            AppRuntime.shared.wire()
            PulseCueUITestFixtureSeeder.seedIfNeeded(modelContext: modelContext)
            // A failed read keeps every entry: pruning on it would drop live ones.
            if WorkoutActivityLog.hasEntries(), let sessions = try? modelContext.fetch(FetchDescriptor<Session>()) {
                WorkoutActivityLog.prune(keepingInProgress: Set(sessions.filter { $0.status == .inProgress }.map(\.id)))
            }
            switch PulseCueUITestSupport.sampleSeedingDecision() {
            case .some(true): SampleDataSeeder.seedIfNeeded(modelContext: modelContext, ignoringSeededFlag: true)
            case .some(false): break
            case .none: SampleDataSeeder.seedIfNeeded(modelContext: modelContext)
            }
            // `configure` may recover a session persisted from a previous
            // launch. `onChange` only fires on *transitions*, so mirror the
            // recovered state once here to re-present the Runner if needed.
            runnerPresenter.syncPresentation(shouldPresent: runnerViewModel.shouldPresentRunner)
            // Ask the provider whether a stored Apple / Google link is still
            // good, and restore the linked display if so. Nothing is requested
            // from the user here: this only re-reads a link they already made,
            // and a link the provider no longer honours quietly falls back to
            // guest.
            await authSession.restoreLinkedAccount()
            // Confirm any stored PulseCue session with the server. A rejected
            // session is discarded; a network failure keeps it and leaves the
            // account state unknown rather than signing the user out for
            // being offline. Neither outcome affects local features.
            await AppRuntime.shared.restoreAccount().value
        }
        // Keep the cover's presentation in lock-step with the authoritative
        // workout state: a workout becoming active presents it; a finished one
        // keeps it until its Completion summary is dismissed. The workout is
        // never started/ended from here.
        // Here, not in the Runner, so a minimized workout's rest still ends,
        // rings and is saved across background and return.
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                runnerViewModel.appDidBecomeActive()
            } else if newPhase == .background {
                runnerViewModel.appDidEnterBackground()
            }
        }
        .onChange(of: runnerViewModel.shouldPresentRunner) { _, shouldPresent in
            runnerPresenter.syncPresentation(shouldPresent: shouldPresent)
        }
        // A minimized workout that finishes on its own (the last rest ran
        // out) keeps `shouldPresentRunner` true, so the change above never
        // fires: bring the Runner back for its completion summary.
        .onChange(of: runnerViewModel.completion != nil) { _, hasCompletion in
            if hasCompletion { runnerPresenter.syncPresentation(shouldPresent: true) }
        }
        // The signed-in account changing is the one event that can make an
        // active workout not ours — and, coming the other way, can hand one
        // back. The Runner decides what that means; this only tells it.
        .onChange(of: dataScope.scope) { _, scope in
            runnerViewModel.applyScope(scope)
            // A minimized workout that is still ours stays minimized; one
            // that is no longer ours closes.
            if runnerPresenter.isRunnerCovered || !runnerViewModel.shouldPresentRunner {
                runnerPresenter.syncPresentation(shouldPresent: runnerViewModel.shouldPresentRunner)
            }
        }
        // After the first-launch onboarding, and never over a workout.
        .profileOnboarding(isBlocked: !settings.hasCompletedOnboarding || runnerPresenter.isRunnerCovered || runnerViewModel.isRunning)
        .fullScreenCover(isPresented: onboardingPresented) {
            FirstLaunchView {
                settings.completeOnboarding()
            }
        }
        // Runner is a focused, full-screen workout mode rather than a
        // persistent tab: it appears while a session is running and
        // dismisses when the session ends. Presentation is an explicit UI
        // state (`RunnerPresenter`) synchronised to `isRunning`;
        // `interactiveDismissDisabled` prevents an active workout from ever
        // being left with no visible, recoverable Runner.
        .alert("フリーワークアウトが進行中です", isPresented: $runnerViewModel.startRefusedForFreeWorkout) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("進行中のフリーワークアウトを終了するか破棄してから、ルーティンを開始してください。")
        }
        .alert("ワークアウトが進行中です", isPresented: $runnerViewModel.startRefusedForRunningWorkout) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("進行中のワークアウトを終了してから、新しいワークアウトを開始してください。")
        }
        .fullScreenCover(isPresented: $runnerPresenter.isRunnerCovered) {
            NavigationStack {
                RunnerView(onMinimize: { runnerPresenter.minimize() })
            }
            .environmentObject(runnerViewModel)
            .environmentObject(settings)
            .interactiveDismissDisabled(runnerViewModel.isRunning)
        }
    }

    /// The minimized workout, above the tab bar. Shown only while a workout
    /// runs with its Runner hidden; tapping it is the same resume as Home's.
    @ViewBuilder
    private var sessionBar: some View {
        if runnerViewModel.isRunning && !runnerPresenter.isRunnerCovered {
            RunnerSessionBar(
                title: runnerViewModel.currentStep?.title ?? "ワークアウト",
                startedAt: runnerViewModel.sessionStartedAt,
                restDeadline: runnerViewModel.phase == .rest ? runnerViewModel.restDeadline : nil
            ) {
                runnerPresenter.resume(isRunning: runnerViewModel.isRunning)
            }
        }
    }

    /// Presents the first-launch onboarding until the user starts as a guest,
    /// or a server-confirmed account has completed its profile onboarding.
    /// The setter is a no-op: dismissal is driven solely by
    /// `settings.completeOnboarding()` flipping `hasCompletedOnboarding`, so
    /// the cover cannot be swiped away without entering the app.
    private var onboardingPresented: Binding<Bool> {
        Binding(
            get: { !settings.hasCompletedOnboarding },
            set: { _ in }
        )
    }
}

/// The minimized workout's bar: what it is doing now, one tap back.
struct RunnerSessionBar: View {
    let title: String
    let startedAt: Date?
    /// Set only during a rest.
    let restDeadline: Date?
    let onOpen: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button(action: onOpen) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                content(now: context.date)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(AppTheme.cardBorder, lineWidth: 1)
            )
            .shadow(color: AppTheme.softShadow, radius: 8, y: 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .accessibilityIdentifier("runner.sessionBar")
    }

    private func content(now: Date) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            HStack(spacing: 10) {
                Image(systemName: restDeadline == nil ? "figure.strengthtraining.traditional" : "timer")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(restDeadline == nil ? AppTheme.accent : AppTheme.restAccent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    if let startedAt {
                        Text("経過 \(Self.clock(now.timeIntervalSince(startedAt)))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 8) }
            if let restDeadline {
                Text("休憩 \(Self.clock(max(0, restDeadline.timeIntervalSince(now))))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(AppTheme.restAccent)
            }
            if !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: "chevron.up")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AppTheme.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText(now: now))
        .accessibilityHint("ワークアウトに戻る")
        .accessibilityAddTraits(.isButton)
    }

    private func accessibilityText(now: Date) -> String {
        var parts = ["ワークアウト中", title]
        if let restDeadline {
            parts.append("休憩の残り \(Self.spoken(max(0, restDeadline.timeIntervalSince(now))))")
        }
        return parts.joined(separator: "、")
    }

    static func clock(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private static func spoken(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded(.down)))
        return total >= 60 ? "\(total / 60)分\(total % 60)秒" : "\(total)秒"
    }
}

@MainActor
private enum PulseCueUITestFixtureSeeder {
    static func seedIfNeeded(modelContext: ModelContext) {
        // DEBUG-only: the custom-machine UI fixture seeds a throwaway gym into
        // the in-memory store. Compiled out of Release so no launch argument
        // can ever seed fixture data into a production build.
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        let wantsCustomMachine = args.contains(PulseCueUITestSupport.customMachineFlowArgument)
        let wantsQuickPlan = args.contains(PulseCueUITestSupport.quickPlanFlowArgument)
        let wantsCompletion = args.contains(PulseCueUITestSupport.completionFlowArgument)

        // The completion fixture needs no gym — just the shortest possible
        // real routine, so the Runner reaches its end after a single Complete
        // (or a single 種目をスキップ) with no rest timer in between.
        if wantsCompletion {
            seedCompletionRoutine(modelContext: modelContext)
        }

        if let count = PulseCueUITestSupport.requestedTrainingRoutineCount(args) {
            seedTrainingRoutines(count: count, modelContext: modelContext)
        }

        guard wantsCustomMachine || wantsQuickPlan else { return }

        let repository = GymRepository(modelContext: modelContext)
        let gym: Gym
        if let existing = repository.allGyms().first {
            gym = existing
        } else {
            gym = repository.createGym(name: "UIテストジム", makeActive: true)
        }

        // The Quick Plan fixture also selects a few machines so the Today card
        // reaches its "active gym with machines" state and the generator has
        // real candidates to work with.
        if wantsQuickPlan {
            // A generous chest/back set so a generated plan leaves spare
            // machines for Exercise Replacement to offer as alternatives.
            // Set unconditionally (the simulator persists app data across UI
            // test launches, so an isEmpty guard would keep a stale set).
            repository.setMachines(
                ["bench_press", "chest_press", "pec_deck", "incline_chest_press",
                 "cable_machine", "smith_machine", "dumbbells", "lat_pulldown", "seated_row"],
                for: gym
            )
        }
        #endif
    }

    #if DEBUG
    /// Exactly `count` user-saved routines, for tests about what the length of
    /// the library does to the screen around it.
    ///
    /// `.userSaved` so they are startable and appear in the library —
    /// `RoutineLibrary` filters generated ones out, and a fixture of routines
    /// that never render would test nothing.
    private static func seedTrainingRoutines(count: Int, modelContext: ModelContext) {
        let existing = (try? modelContext.fetchCount(FetchDescriptor<Routine>())) ?? 0
        guard existing == 0 else { return }
        for index in 0..<count {
            // Zero-padded so a search can name exactly one of them: with
            // plain numbering, "1" also matches 10 through 19, and a test
            // that wants the first routine cannot ask for it.
            let name = String(format: "ルーティン %02d", index + 1)
            let routine = Routine(name: name, origin: .userSaved)
            modelContext.insert(routine)
            modelContext.insert(
                Step(
                    routineId: routine.id,
                    order: 0,
                    title: "チェストプレス",
                    sets: 3,
                    repsTarget: 10,
                    restSeconds: 60
                )
            )
        }
        try? modelContext.save()
    }

    /// One routine, one exercise, one set, no rest. Inserted only into the
    /// completion fixture's in-memory store (see `completionFlowArgument`).
    private static func seedCompletionRoutine(modelContext: ModelContext) {
        let existing = (try? modelContext.fetchCount(FetchDescriptor<Routine>())) ?? 0
        guard existing == 0 else { return }
        let routine = Routine(name: "完了フローテスト")
        modelContext.insert(routine)
        modelContext.insert(
            Step(
                routineId: routine.id,
                order: 0,
                title: "チェストプレス",
                sets: 1,
                repsTarget: 10,
                restSeconds: 0
            )
        )
        try? modelContext.save()
    }
    #endif
}

#Preview {
    ContentView()
        .modelContainer(for: [Routine.self, Step.self, Session.self, StepResult.self, DayLog.self], inMemory: true)
        .environmentObject(SettingsStore())
        .environmentObject(RunnerViewModel(settings: SettingsStore()))
        .environmentObject(AuthSessionStore())
        .environmentObject(
            ServerAccountStore(
                api: PulseCueAccountAPIClient(configuration: PulseCueAPIConfiguration(rawValue: nil)),
                tokenStore: InMemoryServerSessionTokenStore()
            )
        )
}
