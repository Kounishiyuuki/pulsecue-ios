//
//  TodayView.swift
//  Pulse Cue
//
//  The root of the ホーム tab: what today looks like, in the order it matters.
//
//    Personal status   weight, and how far it is from the goal
//    Today Training    what is running or ready to start, and its one action
//    Today Nutrition   what is left of the day's calories
//    記録を入力         the four quick inputs, the weekly link, progress
//
//  Composition and wiring only. The two cards at the top are the same
//  components Training and Nutrition use — not for reuse's sake, but because
//  each owns a rule (which action is primary; what the day's intake is) that
//  a second implementation here would eventually contradict.
//
//  What is left in this file is what a root owns: the queries, the sheets,
//  and the two summaries the cards are built from.
//

import SwiftUI
import SwiftData

struct TodayView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject var runnerViewModel: RunnerViewModel
    @EnvironmentObject var settings: SettingsStore
    @EnvironmentObject private var dataScope: WorkoutDataScopeResolver
    @State private var offersNotificationPrimer = false

    /// Re-present the Runner cover for an already-active workout. Owned by
    /// ContentView (`RunnerPresenter.resume`) so no new Session is created.
    let onResumeRunner: () -> Void

    /// Switch to the Nutrition tab.
    ///
    /// Home used to `NavigationLink` to `NutritionView`, which was fine when
    /// Nutrition had no tab of its own. Now it does, and pushing it inside
    /// Home's stack would leave two live copies of the same screen with
    /// separate scroll positions and separate input state. Selecting the tab
    /// keeps one.
    let onOpenNutrition: () -> Void

    /// Free Workout's card state, shared with the rest pill so the pill
    /// opens the workout through the same launcher as the card.
    @StateObject private var freeWorkout = FreeWorkoutLauncher()

    // Health rows for every owner; read only through the scoped accessors
    // below, with the same scope the workout summary uses.
    @Query private var everyRecentLog: [DayLog]
    @Query private var everyProfile: [UserProfile]

    private var healthScope: HealthDataScope { dataScope.scope }
    private var recentLogs: [DayLog] { healthScope.visible(everyRecentLog) }
    private var profile: UserProfile? { UserProfileStore.select(from: everyProfile, scope: healthScope) }
    private var todaysMeals: [MealEntry] { healthScope.visible(everyTodaysMeal) }

    // Workout history for the Home progress summary / "repeat" action. Derived
    // read-only via `WorkoutProgress`; never mutated here.
    @Query(sort: [SortDescriptor(\Session.startedAt, order: .reverse)])
    private var allSessions: [Session]
    @Query private var allStepResults: [StepResult]
    @Query private var allRoutines: [Routine]
    private var routines: [Routine] { dataScope.scope.visible(allRoutines) }
    @Query private var allSteps: [Step]

    /// Home shows the signed-in account's training, and only theirs.
    private var sessions: [Session] { dataScope.scope.visible(allSessions) }
    private var stepResults: [StepResult] { dataScope.scope.visible(allStepResults) }
    /// Every day log, used only as a change trigger for the weight cache.
    ///
    /// `recentLogs` is bounded to the fourteen days this screen renders, so a
    /// weigh-in backfilled outside that window would not disturb it and the
    /// cached weight would go stale while the user sat on Home.
    ///
    /// This does load every row rather than just their ids — SwiftData has no
    /// projection for that — but a `DayLog` is one small row per day, so the
    /// cost is bounded by the calendar rather than by usage. The meal query
    /// above is the one where that distinction mattered.
    @Query(sort: [SortDescriptor(\DayLog.date, order: .reverse)])
    private var everyDayLog: [DayLog]

    /// Today's meals only. Read-only; Home never writes a meal.
    ///
    /// Date-bounded in the query rather than fetched whole and filtered:
    /// Home rendered every meal the user has ever logged in order to add up
    /// one day, and that cost grows with the history forever.
    @Query private var everyTodaysMeal: [MealEntry]

    @StateObject private var targetStore = HealthTargetStore()
    /// Stateless UserDefaults accessor (same as WorkoutView), for the shared
    /// Runner-start path used by "前回のメニューをもう一度".
    @State private var restStore = RoutineRestPreferenceStore()
    /// Cached so the summary is recomputed only on appear / History change,
    /// not on every body render (see `recomputeProgressSummary`).
    @State private var progressSummary: HomeProgressSummary = .empty

    @State private var activeField: DayLogField?
    /// Continuous entry (started from 続きを入力) versus a single edit from a
    /// card. Only continuous entry advances after 保存.
    @State private var isSequentialEntry = false
    /// Fields already shown in this run of continuous entry.
    @State private var visitedInSequence: Set<DayLogField> = []
    /// Set by 保存 and presented in the sheet's `onDismiss`, so the next
    /// sheet never presents while the previous one is still dismissing.
    @State private var pendingNextField: DayLogField?
    @State private var showRoutinePicker = false
    /// Routine chosen in the picker, started in the sheet's `onDismiss` so the
    /// picker is fully gone before the Runner cover presents.
    @State private var pendingRoutine: Routine?

    init(
        onResumeRunner: @escaping () -> Void,
        onOpenNutrition: @escaping () -> Void = {}
    ) {
        self.onResumeRunner = onResumeRunner
        self.onOpenNutrition = onOpenNutrition
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let start = cal.date(byAdding: .day, value: -13, to: today) ?? today
        self._everyRecentLog = Query(
            filter: #Predicate<DayLog> { $0.date >= start },
            sort: [SortDescriptor(\DayLog.date, order: .reverse)]
        )
        let tomorrow = cal.date(byAdding: .day, value: 1, to: today) ?? today
        self._everyTodaysMeal = Query(
            filter: #Predicate<MealEntry> { $0.dayDate >= today && $0.dayDate < tomorrow }
        )
    }

    private var summary: HealthSummary {
        HealthSummary(logs: recentLogs)
    }

    private var todayLog: DayLog? { summary.todayLog }

    /// Today's resolved targets via HealthTargetResolver. Each metric
    /// independently walks the priority chain (date override → weekday
    /// override → default). Nil entries mean the user hasn't set a
    /// target for that metric — the UI preserves the prior display in
    /// that case.
    private var resolvedTargets: HealthTargets {
        HealthTargetResolver.resolveAll(date: Date(), settings: targetStore.settings(in: healthScope))
    }

    /// The latest weigh-in — both the figure the personal status row shows and
    /// the one the calorie target is computed from. One value, so the row and
    /// the target can never describe different weigh-ins.
    ///
    /// Resolved through the shared resolver rather than read out of
    /// `recentLogs`: that query is bounded to the fourteen days this dashboard
    /// displays, and using a presentation window inside a calculation made
    /// Home and Nutrition disagree whenever the last weigh-in was older than a
    /// fortnight.
    ///
    /// Cached rather than fetched per render, and refreshed when the logs
    /// change.
    @State private var cachedLatestWeight: HealthScopedValue<Double?>?

    private var latestWeightKg: Double? {
        cachedLatestWeight?.value(in: healthScope) ?? nil
    }

    /// Refresh signal for the cached weight.
    ///
    /// `onChange(of: allDayLogs)` compared `@Model` rows by identity, so
    /// editing a weight in place left the array equal and this screen kept
    /// showing a weight no longer on disk.
    private var latestWeightSignature: String {
        LatestBodyWeightResolver.changeSignature(for: everyDayLog, scope: healthScope)
    }

    private func refreshLatestWeight() {
        cachedLatestWeight = HealthScopedValue(
            scope: healthScope,
            value: LatestBodyWeightResolver.latestWeightKg(scope: healthScope, modelContext: modelContext)
        )
    }

    /// The Runner's rest while its cover is away, for the pill. Read from
    /// the Runner's own published state; nothing here changes it.
    private var runnerRest: RestTimerHomePill.RunnerRest? {
        guard runnerViewModel.phase == .rest, let deadline = runnerViewModel.restDeadline else { return nil }
        return .init(sessionId: runnerViewModel.sessionId,
                     deadline: deadline,
                     totalSeconds: runnerViewModel.currentStep?.restSeconds ?? 0,
                     title: runnerViewModel.currentStep?.title ?? "")
    }

    var body: some View {
        ZStack {
            backgroundLayer.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 20) {
                    RestTimerHomePill(
                        store: .shared,
                        runnerRest: runnerRest,
                        onOpenRunner: { shown in
                            // Only the Runner rest the pill showed: the same
                            // workout, still resting.
                            guard runnerViewModel.phase == .rest, runnerViewModel.sessionId == shown.sessionId else { return }
                            onResumeRunner()
                        },
                        onOpenFreeWorkout: { freeWorkout.resumeRest($0) }
                    )

                    CompactPersonalStatus(
                        recordedCount: filledMetricCount,
                        totalCount: 4,
                        weightText: latestWeightKg.map { "\(NumberFormat.weight($0)) kg" },
                        goalDifferenceText: goalDifferenceText,
                        onTapWeight: { openField(.weight) },
                        onContinueRecording: continueRecordingAction
                    )

                    TodayTrainingCard(
                        summary: trainingSummary,
                        onPrimaryAction: workoutAction,
                        onStartFreeWorkout: offersFreeWorkoutTile ? { freeWorkout.start() } : nil,
                        isFreeWorkoutBusy: freeWorkout.isBusy
                    )

                    // Resume / discard one left in progress; its own start
                    // button only while the card above does not offer it.
                    FreeWorkoutEntryCard(launcher: freeWorkout, showsStartButton: !offersFreeWorkoutTile)

                    TodayNutritionCard(
                        summary: nutritionSummary,
                        onRecordMeal: onOpenNutrition
                    )

                    secondarySection

                    if offersNotificationPrimer {
                        RestNotificationPrimerCard(
                            onEnable: {
                                RestNotificationPrimer.enable(settings: settings, defaults: .standard) {
                                    offersNotificationPrimer = false
                                }
                            },
                            onLater: {
                                RestNotificationPrimer.later(defaults: .standard)
                                offersNotificationPrimer = false
                            }
                        )
                    }

                    Color.clear.frame(height: 8)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
        }
        .navigationTitle("今日")
        .onAppear(perform: refreshNotificationPrimer)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshNotificationPrimer()
        }
        .navigationBarTitleDisplayMode(.large)
        .sheet(item: $activeField, onDismiss: presentPendingNextField) { field in
            if let dayLog = todayLog {
                DayLogQuickInputSheet(field: field, dayLog: dayLog, onSave: quickInputSaved)
            }
        }
        .freeWorkoutScreen(freeWorkout)
        .sheet(isPresented: $showRoutinePicker, onDismiss: startPendingRoutine) {
            RoutinePickerSheet(onSelect: { pendingRoutine = $0 })
        }
        .task {
            refreshLatestWeight()
            ensureTodayLogExists()
            recomputeProgressSummary()
        }
        // A newly confirmed account (or a sign-out back to guest) gets its own
        // log for today; nothing is created while the scope is still
        // undetermined. Not a profile: an account profile made by opening
        // Home would already exist when the adoption prompt is answered, and
        // the guest profile would be left behind. Only an edit creates one.
        .onChange(of: healthScope) { _, _ in ensureTodayLogExists() }
        .task(id: healthScope) { targetStore.use(healthScope) }
        .onChange(of: latestWeightSignature) { _, _ in refreshLatestWeight() }
        .onChange(of: progressSignature) { _, _ in recomputeProgressSummary() }
    }

    // MARK: - Home summaries

    /// Today's training, through the constructor Training uses too.
    private var trainingSummary: HomeTrainingSummary {
        HomeTrainingSummary.make(
            runner: runnerViewModel,
            routines: routines,
            lastWorkoutName: progressSummary.lastWorkout?.routineName
        )
    }

    /// Today's nutrition.
    ///
    /// Built by `DailyNutritionSummary`, which the Nutrition tab uses too, so
    /// the two screens cannot report different numbers for the same day.
    private var nutritionSummary: DailyNutritionSummary {
        DailyNutritionSummary.forDay(
            Date(),
            dayLog: todayLog,
            mealsForDay: todaysMeals,
            profile: profile,
            currentWeightKg: latestWeightKg,
            targetSettings: targetStore.settings(in: healthScope)
        )
    }

    // MARK: - Secondary content

    /// Everything that is useful but not a decision for today.
    ///
    /// Nothing was deleted on the way down here: the four quick inputs, the
    /// weekly summary link and the training progress block all still work
    /// exactly as before. They simply stopped competing with Training and
    /// Nutrition for the first screenful.
    private func refreshNotificationPrimer() {
        NotificationManager.shared.getAuthorizationStatus { status in
            offersNotificationPrimer = RestNotificationPrimer.shouldOffer(status: status, defaults: .standard)
        }
    }

    private var secondarySection: some View {
        VStack(spacing: 16) {
            PulseSectionHeader("記録を入力", icon: "square.and.pencil")
            HomeMetricsGrid(
                todayLog: todayLog,
                targets: resolvedTargets,
                nutritionSummary: nutritionSummary,
                goalWeightKg: profile?.goalWeightKg,
                onOpenNutrition: onOpenNutrition,
                onOpenField: openField
            )
            weeklySummaryLink
            HomeWorkoutProgressCard(
                summary: progressSummary,
                onRepeatLastWorkout: repeatLastWorkout
            )
        }
    }

    private var weeklySummaryLink: some View {
        NavigationLink {
            HealthSummaryView()
        } label: {
            HStack(spacing: 6) {
                Text("週間サマリーを見る")
                    .font(.subheadline.weight(.medium))
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(AppTheme.accent)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("週間サマリーを見る")
    }

    /// Refresh signal for the cached summary.
    ///
    /// Counting rows missed two things the summary shows: the completion of a
    /// workout, which mutates an existing `Session` rather than adding one,
    /// and the name of the routine it was — see `changeSignature`.
    private var progressSignature: ScopedProgressSignature {
        ScopedProgressSignature(
            scope: dataScope.scope,
            allSessions: allSessions,
            allResults: allStepResults,
            routines: routines
        )
    }

    private func recomputeProgressSummary() {
        progressSummary = HomeProgressSummary.make(
            sessions: sessions, results: stepResults, routines: routines
        )
    }

    /// Starts a brand-new workout from the most recent completed session's
    /// routine, through the same `WorkoutStarter` path the routine list uses.
    /// History is never reused or mutated; a fresh Session is created.
    private func repeatLastWorkout() {
        guard let last = progressSummary.lastWorkout,
              let routine = routines.first(where: { $0.id == last.routineId }) else { return }
        let steps = allSteps.filter { $0.routineId == routine.id }
        WorkoutStarter.start(
            routine: routine,
            steps: steps,
            modelContext: modelContext,
            restStore: restStore,
            appDefaultRestSeconds: settings.defaultRestSeconds,
            runner: runnerViewModel
        )
    }

    // MARK: - Background

    private var backgroundLayer: some View {
        PulseAtmosphericBackground()
    }

    private var filledFields: Set<DayLogField> {
        guard let log = todayLog else { return [] }
        return DailyRecordSequence.filledFields(
            intakeCalories: log.intakeCalories,
            exerciseCalories: log.exerciseCalories,
            sleepMinutes: log.sleepMinutes,
            weightKg: log.weightKg
        )
    }

    private var filledMetricCount: Int { filledFields.count }

    private func nextSequentialField(visited: Set<DayLogField>) -> DayLogField? {
        DailyRecordSequence.nextField(
            filled: filledFields,
            nutritionAcceptsManualEntry: nutritionSummary.acceptsManualIntakeEntry,
            visited: visited
        )
    }

    /// The 続きを入力 action, or `nil` to hide it.
    ///
    /// When the only gap is a meal-owned nutrition day, the button goes to
    /// the Nutrition tab — the same place the 摂取 card sends it — rather than
    /// offering a quick input `NutritionLedger` would overwrite.
    private var continueRecordingAction: (() -> Void)? {
        guard filledMetricCount < 4 else { return nil }
        if nextSequentialField(visited: []) != nil {
            return startSequentialEntry
        }
        if !filledFields.contains(.nutrition) && !nutritionSummary.acceptsManualIntakeEntry {
            return onOpenNutrition
        }
        return nil
    }

    private func startSequentialEntry() {
        ensureTodayLogExists()
        guard let first = nextSequentialField(visited: []) else { return }
        isSequentialEntry = true
        visitedInSequence = [first]
        activeField = first
    }

    private func quickInputSaved(_ field: DayLogField) {
        guard isSequentialEntry else { return }
        pendingNextField = nextSequentialField(visited: visitedInSequence.union([field]))
    }

    /// Runs after every quick-input dismissal. Cancel, delete, or a save with
    /// nothing left all end continuous entry here.
    private func presentPendingNextField() {
        guard isSequentialEntry, let next = pendingNextField else {
            isSequentialEntry = false
            visitedInSequence = []
            pendingNextField = nil
            return
        }
        pendingNextField = nil
        visitedInSequence.insert(next)
        activeField = next
    }

    /// Both starts sit side by side only while nothing is in progress: a
    /// running Runner shows 続ける, a Free Workout left open shows its resume
    /// card, as before.
    private var offersFreeWorkoutTile: Bool {
        !trainingSummary.isRunning && freeWorkout.candidates.isEmpty
    }

    private func workoutAction() {
        if runnerViewModel.isRunning {
            // Active workout: re-present the existing Runner cover. Never
            // opens the picker and never starts a second Session.
            onResumeRunner()
        } else {
            showRoutinePicker = true
        }
    }

    /// Starts the routine chosen in the picker, invoked from the sheet's
    /// `onDismiss` (i.e. once the picker is fully dismissed). Starting here —
    /// not from inside the picker row — keeps the Session start and the
    /// Runner cover presentation off the picker's modal transition.
    private func startPendingRoutine() {
        guard let routine = pendingRoutine else { return }
        pendingRoutine = nil
        runnerViewModel.start(routine: routine)
    }

    /// How far today's weigh-in is from the profile's goal, for the status
    /// row. The same figure the 体重 card shows, through the same helper —
    /// two spellings of "distance to goal" on one screen is how they come to
    /// disagree about the sign.
    private var goalDifferenceText: String? {
        guard let current = todayLog?.weightKg,
              let goal = profile?.goalWeightKg,
              let diff = WeightTargetDifference.goalDifference(current: current, goal: goal)
        else { return nil }
        return diff.label
    }

    // MARK: - Helpers

    private func ensureTodayLogExists() {
        if todayLog == nil {
            Self.prepareHealthRows(scope: healthScope, modelContext: modelContext)
        }
    }

    /// What Home creates for a scope just by being shown: today's log, and
    /// deliberately not a profile — see the `onChange(of: healthScope)` note.
    static func prepareHealthRows(scope: HealthDataScope, modelContext: ModelContext) {
        _ = DayLogStore.fetchOrCreateToday(scope: scope, modelContext: modelContext)
    }


    /// A single edit from a card or the weight row: never continues.
    private func openField(_ field: DayLogField) {
        ensureTodayLogExists()
        isSequentialEntry = false
        activeField = field
    }
}

// MARK: - Rest pill

/// Home's rest timer: shown at the top while a rest runs, in the Runner or in
/// a Free Workout; tapping it goes back to that workout. Observes the rest
/// store itself and redraws only itself, once a second, from the deadline.
/// The workout it opens is looked up afresh in the current scope, so a pill
/// never opens a workout that is no longer the user's.
struct RestTimerHomePill: View {
    struct RunnerRest: Equatable {
        let sessionId: UUID?
        let deadline: Date
        let totalSeconds: Int
        let title: String
    }

    @ObservedObject var store: RestTimerStore
    let runnerRest: RunnerRest?
    /// Each gets the rest the pill was drawn for, to check it is still the
    /// running one before opening anything.
    let onOpenRunner: (RunnerRest) -> Void
    let onOpenFreeWorkout: (RestTimerStore.Rest) -> Void

    var body: some View {
        if let runnerRest {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(0, Int(runnerRest.deadline.timeIntervalSince(context.date).rounded(.up)))
                if left > 0 {
                    pill(seconds: left,
                         fraction: Double(left) / Double(max(runnerRest.totalSeconds, left, 1)),
                         title: runnerRest.title,
                         action: { onOpenRunner(runnerRest) })
                }
            }
        } else if let rest = store.currentRest() {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = rest.countdown.remainingSeconds(now: context.date)
                if left > 0 {
                    pill(seconds: left,
                         fraction: rest.countdown.fractionRemaining(now: context.date),
                         title: rest.exerciseTitle,
                         action: { onOpenFreeWorkout(rest) })
                }
            }
        }
    }

    private func pill(seconds: Int, fraction: Double, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                RestTimerDial(fraction: fraction, timeText: "", diameter: 30, compact: true)
                VStack(alignment: .leading, spacing: 0) {
                    Text("休憩中")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if !title.isEmpty {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Text(DateUtils.formatDuration(seconds: seconds))
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(AppTheme.restIce)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.leading, 8)
            .padding(.trailing, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Capsule().fill(Color.black.opacity(0.85)))
            .overlay(Capsule().strokeBorder(AppTheme.restIce.opacity(0.4), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title.isEmpty ? "休憩中" : "休憩中、\(title)")
        .accessibilityValue("残り\(SetDuration.text(seconds))")
        .accessibilityHint("ワークアウトに戻る")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("home.restPill")
    }
}

/// 休憩終了をお知らせ: why the notification helps, and a choice that never
/// blocks the app.
private struct RestNotificationPrimerCard: View {
    let onEnable: () -> Void
    let onLater: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("休憩終了をお知らせ", systemImage: "bell.badge")
                .font(.headline)
            Text("画面を閉じていても、休憩が終了したタイミングを通知でお知らせします。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("あとで", action: onLater)
                    .buttonStyle(PulseSecondaryButtonStyle())
                Button("通知を有効にする", action: onEnable)
                    .buttonStyle(PulsePrimaryButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pulseGlass(level: .subtle, padding: 18)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.restNotificationPrimer")
    }
}
