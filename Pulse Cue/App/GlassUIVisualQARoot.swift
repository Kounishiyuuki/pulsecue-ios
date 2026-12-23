#if DEBUG
import SwiftData
import SwiftUI

/// DEBUG-only launch destinations used for deterministic visual QA.
enum GlassUIVisualQARoute: String, CaseIterable {
    case home
    case progress
    case nutrition
    case myGymActive = "mygym-active"
    case myGymEmpty = "mygym-empty"
    case myGymMultiple = "mygym-multiple"
    case machineSelection = "machine-selection"
    case machineSelectionNoneSelected = "machine-selection-none-selected"
    case customMachineAdd = "custom-machine-add"
    case customMachineEdit = "custom-machine-edit"
    case planner
    case quickPlanCondition = "quick-plan-condition"
    case quickPlanPreview = "quick-plan-preview"
    case replacementSheet = "replacement-sheet"
    case replacementSheetEmpty = "replacement-sheet-empty"
    case previewSingle = "preview-single"
    case previewWeeklyBeforeGeneration = "preview-weekly-before-generation"
    case previewWeekly = "preview-weekly"
    case plannerUnavailableTarget = "planner-unavailable-target"
    case exerciseLibrarySearchResults = "exercise-library-search-results"
    case exerciseLibraryNoResults = "exercise-library-no-results"
    case historyPopulated = "history-populated"
    case historyDetail = "history-detail"
    case runnerActive = "runner-active"
    case runnerActivePreviousPerformance = "runner-active-previous-performance"
    case runnerActiveLaterSet = "runner-active-later-set"
    case runnerRest = "runner-rest"
    case workoutCompletion = "workout-completion"
    /// The same screen after every exercise was skipped — the honest zero
    /// state, which must still read as a finished workout.
    case workoutCompletionSkipped = "workout-completion-skipped"
    case routineSelection = "routine-selection"
    case routineDetail = "routine-detail"
    case daylogSleepInput = "daylog-sleep-input"
    case daylogWeightInput = "daylog-weight-input"
    case exerciseLibrary = "exercise-library"
    case formGuide = "form-guide"
    case formGuideInstructionsExpanded = "form-guide-instructions-expanded"
    case onboarding
    /// The first-launch cover while the guest-adoption question is open.
    case firstLaunchWaiting = "first-launch-waiting"
    case login
    /// Settings > Account's sync section with sync on, the server paused,
    /// a conflict and an undetermined routine. No network: a stub server.
    case syncSettings = "sync-settings"
    case syncConflictDetail = "sync-conflict-detail"
    /// #319: two screens with their own background, checked in Light.
    case aiCoach = "ai-coach"
    case machineCandidatePreview = "machine-candidate-preview"
    /// Progress v2 with twelve weeks of weighted history and recent records.
    case progressStrength = "progress-strength"
    case progressStrengthDetail = "progress-strength-detail"
    /// The latest strength workout's Completion screen, with its records.
    case workoutCompletionRecords = "workout-completion-records"
    /// マイページ → データの管理.
    case dataManagement = "data-management"
    /// The restore preview for a backup of the fixture with two new workouts.
    case restorePreview = "restore-preview"
    /// A saved weekly plan with this week half done and an earlier streak.
    case savedPlanProgress = "saved-plan-progress"
}

/// An isolated root that seeds only its in-memory container. It never reaches
/// `ContentView`, production sample seeding, or a network path, and the route
/// itself has no UserDefaults dependency.
struct GlassUIVisualQARoot: View {
    let route: GlassUIVisualQARoute

    @Environment(\.modelContext) private var modelContext
    @Query private var gyms: [Gym]
    @Query private var sessions: [Session]
    @State private var seedingFailed = false
    /// The QA fixtures are unowned data and this root never signs in, so every
    /// screen below renders in guest scope — exactly what they showed before
    /// scoping existed.
    @StateObject private var dataScope = WorkoutDataScopeResolver(fixed: .guest)

    var body: some View {
        Group {
            if let gym = gyms.first(where: { $0.id == GlassUIVisualQAFixture.gymID }) {
                destination(gym: gym)
            } else if seedingFailed {
                ContentUnavailableView(
                    "Visual QA fixture unavailable",
                    systemImage: "exclamationmark.triangle"
                )
            } else {
                ProgressView("Visual QA fixtureを準備中…")
            }
        }
        .environmentObject(dataScope)
        .task {
            guard gyms.isEmpty else { return }
            do {
                try GlassUIVisualQAFixture.seed(into: modelContext)
                try GlassUIVisualQAFixture.seedNutrition(into: modelContext)
                if [.progressStrength, .progressStrengthDetail, .workoutCompletionRecords].contains(route) {
                    try GlassUIVisualQAFixture.seedStrengthHistory(into: modelContext)
                }
            } catch {
                seedingFailed = true
            }
        }
    }

    @ViewBuilder
    private func destination(gym: Gym) -> some View {
        NavigationStack {
            switch route {
            case .home:
                ScreenshotHomeHost(modelContext: modelContext)
            case .dataManagement:
                DataManagementView()
            case .restorePreview:
                RestorePreviewQAHost()
            case .savedPlanProgress:
                SavedPlanProgressQAHost()
            case .progress, .progressStrength:
                NavigationStack { WorkoutProgressView() }
            case .progressStrengthDetail:
                StrengthDetailQAHost()
            case .workoutCompletionRecords:
                CompletionRecordsQAHost()
            case .nutrition:
                ScreenshotNutritionHost()
            case .myGymActive:
                MyGymHomeView()
            case .myGymEmpty:
                ScreenshotGymHost(mode: .empty)
            case .myGymMultiple:
                ScreenshotGymHost(mode: .multiple)
            case .machineSelectionNoneSelected:
                ScreenshotGymHost(mode: .noneSelected)
            case .customMachineAdd:
                ScreenshotGymHost(mode: .customAdd)
            case .customMachineEdit:
                ScreenshotGymHost(mode: .customEdit)
            case .machineSelection:
                ManualMachineSelectionView(gym: gym)
            case .planner:
                TargetBodyPartSelectionView(gym: gym)
            case .quickPlanCondition:
                QuickPlanConditionView(gym: gym)
            case .quickPlanPreview:
                GeneratedPlanPreviewView(
                    gym: gym,
                    request: QuickPlanRequest(
                        bodyParts: [.chest, .back],
                        duration: .standardPlus,
                        intensity: .standard
                    )
                )
            case .replacementSheet:
                ExerciseReplacementSheet(
                    originalName: "ベンチプレス",
                    originalMachineId: "bench_press",
                    candidates: WorkoutPlanGenerator.alternatives(
                        toMachineId: "bench_press",
                        bodyParts: [.chest],
                        usableEquipment: ["chest_press", "pec_deck", "incline_chest_press", "cable_machine"]
                            .compactMap { MachineCatalog.entry(for: $0) }
                            .map { AvailableEquipment(entry: $0) }
                    ),
                    onSelect: { _ in }
                )
            case .replacementSheetEmpty:
                ExerciseReplacementSheet(
                    originalName: "ベンチプレス",
                    originalMachineId: "bench_press",
                    candidates: [],
                    onSelect: { _ in }
                )
            case .previewSingle:
                GeneratedPlanPreviewView(gym: gym, bodyPart: .chest)
            case .previewWeeklyBeforeGeneration:
                WeeklyTrainingPlanCandidateReviewView()
            case .previewWeekly:
                WeeklyTrainingPlanCandidateReviewView(
                    debugCandidate: GlassUIVisualQAFixture.weeklyCandidate,
                    debugRequest: GlassUIVisualQAFixture.weeklyRequest
                )
            case .plannerUnavailableTarget:
                WeeklyTrainingPlanCandidateReviewView(
                    debugEquipmentNotice: WeeklyPlanEquipmentProvider.needsActiveGymMessage
                )
            case .exerciseLibrarySearchResults:
                ExerciseLibraryView(debugInitialSearch: "プレス")
            case .exerciseLibraryNoResults:
                ExerciseLibraryView(debugInitialSearch: "スイム")
            case .historyPopulated:
                HistoryView()
            case .historyDetail:
                if let session = sessions.first(where: {
                    $0.id == GlassUIVisualQAFixture.featuredSessionID
                }) {
                    SessionDetailView(session: session)
                } else {
                    ContentUnavailableView(
                        "Visual QA session unavailable",
                        systemImage: "exclamationmark.triangle"
                    )
                }
            case .runnerActive:
                ScreenshotRunnerHost(modelContext: modelContext, target: .exercise)
            case .runnerActivePreviousPerformance:
                ScreenshotRunnerHost(modelContext: modelContext, target: .exercise, seedHistory: true)
            case .runnerActiveLaterSet:
                ScreenshotRunnerHost(modelContext: modelContext, target: .laterSet)
            case .runnerRest:
                ScreenshotRunnerHost(modelContext: modelContext, target: .rest)
            case .workoutCompletion:
                ScreenshotWorkoutCompletionHost(
                    summary: WorkoutCompletionSummary(
                        sessionId: GlassUIVisualQAFixture.featuredSessionID,
                        duration: 1_845,
                        completedExerciseCount: 3,
                        completedSetCount: 8
                    )
                )
            case .workoutCompletionSkipped:
                ScreenshotWorkoutCompletionHost(
                    summary: WorkoutCompletionSummary(
                        sessionId: GlassUIVisualQAFixture.featuredSessionID,
                        duration: 42,
                        completedExerciseCount: 0,
                        completedSetCount: 0
                    )
                )
            case .routineSelection:
                ScreenshotRoutineSelectionHost(modelContext: modelContext)
            case .routineDetail:
                ScreenshotRoutineDetailHost()
            case .daylogSleepInput:
                ScreenshotDayLogInputHost(field: .sleep)
            case .daylogWeightInput:
                ScreenshotDayLogInputHost(field: .weight)
            case .exerciseLibrary:
                ExerciseLibraryView()
            case .formGuide:
                ExerciseGuideView(
                    exerciseId: "machine_chest_press",
                    debugStaticProgress: 0.35
                )
            case .formGuideInstructionsExpanded:
                ExerciseGuideView(
                    exerciseId: "machine_chest_press",
                    debugStaticProgress: 0.35,
                    debugInstructionsExpanded: true
                )
            case .onboarding:
                // First-launch shape: Apple / Google / Guest. No server account,
                // so a provider tap is refused rather than reaching the network.
                OnboardingView(
                    accountSignIn: .init(authSession: AuthSessionStore(), serverAccount: nil, onSignedIn: {}),
                    onPrimary: {}
                )
            case .firstLaunchWaiting:
                FirstLaunchWaitingView()
            case .login:
                LoginView(authSession: AuthSessionStore())
            case .syncSettings:
                ScreenshotSyncHost(showsDetail: false)
            case .syncConflictDetail:
                ScreenshotSyncHost(showsDetail: true)
            case .aiCoach:
                // The app provides settings above every screen; this root
                // does not. A throwaway suite, never the real defaults.
                AICoachView()
                    .environmentObject(SettingsStore(defaults: UserDefaults(suiteName: "pulsecue.visualqa.ai-coach")!))
            case .machineCandidatePreview:
                MachineRoutineStepCandidatePreviewView(
                    candidate: RoutineStepCandidate(
                        entry: MachineCatalogEntry(
                            id: "bench_press",
                            displayName: "ベンチプレス",
                            bodyParts: [.chest, .arms],
                            secondaryMuscles: [.shoulders],
                            setupNotes: "ベンチに仰向けになり、肩甲骨を寄せて胸を張ります。",
                            defaultSets: 3,
                            defaultReps: 8...12,
                            defaultRestSeconds: 90
                        )
                    )
                )
            }
        }
    }
}

/// DEBUG-only host for the Workout Completion screen. Renders the production
/// view over a fixed transient summary on the Runner's own dark backdrop, so
/// narrow-width and large Dynamic Type can be checked deterministically. It
/// stores nothing and drives no session.
private struct ScreenshotWorkoutCompletionHost: View {
    let summary: WorkoutCompletionSummary

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [AppTheme.deepSpace.opacity(0.82), AppTheme.screenBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            WorkoutCompletionView(summary: summary, onDone: {})
        }
        .pulsePreferredColorScheme()
    }
}

/// DEBUG-only hosts for deterministic routine selection/detail layout checks.
/// They use the shared in-memory fixture and an isolated settings suite.
private struct ScreenshotRoutineSelectionHost: View {
    @StateObject private var settings: SettingsStore
    @StateObject private var runnerViewModel: RunnerViewModel

    init(modelContext: ModelContext) {
        let ephemeral = makeScreenshotSettings()
        _settings = StateObject(wrappedValue: ephemeral)
        let runner = RunnerViewModel(settings: ephemeral)
        runner.configure(modelContext: modelContext)
        _runnerViewModel = StateObject(wrappedValue: runner)
    }

    var body: some View {
        WorkoutView()
            .environmentObject(settings)
            .environmentObject(runnerViewModel)
    }
}

private struct ScreenshotRoutineDetailHost: View {
    @Query private var routines: [Routine]
    @StateObject private var settings = makeScreenshotSettings()

    var body: some View {
        if let routine = routines.first(where: { $0.id == GlassUIVisualQAFixture.routineID }) {
            RoutineEditorView(routine: routine, onStart: { _ in })
                .environmentObject(settings)
        } else {
            ProgressView("ルーティンを準備中…")
        }
    }
}

/// DEBUG-only host that renders the keyboard-free sleep/weight quick-input
/// sheet over an isolated in-memory `DayLog` seeded with a representative value
/// (7h17m / 72.5 kg), so the wheels and the "記録を削除" affordance are visible.
private struct ScreenshotDayLogInputHost: View {
    let field: DayLogField
    @State private var container: ModelContainer

    init(field: DayLogField) {
        self.field = field
        let built = try! ModelContainer(
            for: DayLog.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let log = DayLog(
            date: Date(timeIntervalSince1970: 1_735_689_600),
            sleepMinutes: 437,
            weightKg: 72.5
        )
        built.mainContext.insert(log)
        _container = State(initialValue: built)
    }

    var body: some View {
        content.modelContainer(container)
    }

    @ViewBuilder
    private var content: some View {
        if let log = try? container.mainContext.fetch(FetchDescriptor<DayLog>()).first {
            DayLogQuickInputSheet(field: field, dayLog: log)
        } else {
            ProgressView("準備中…")
        }
    }
}

/// DEBUG-only host that drives a `RunnerViewModel` into a deterministic
/// ACTIVE (exercise) or REST state for App Store screenshots, using the seeded
/// fixture routine. It uses ONLY the existing public Runner API — it does not
/// change the Runner state machine. Storage is the isolated in-memory QA
/// context; settings use an ephemeral, throwaway UserDefaults suite so the
/// user's real preferences are never read or written. `start()` is
/// authoritative, so the shown state does not depend on any restored session.
/// Fixed, throwaway UserDefaults suite for screenshot hosts. A *fixed* name
/// (not per-UUID) is reused across launches, so it can never accumulate an
/// unbounded number of orphan preference files. It is never `.standard`, so
/// the user's real preferences are untouched. The capture script also clears
/// this domain after a run (see Docs/app-store-screenshot-plan.md).
private let screenshotDefaultsSuite = "com.pulsecue.screenshot-visualqa"

private func makeScreenshotSettings() -> SettingsStore {
    let store = SettingsStore(defaults: UserDefaults(suiteName: screenshotDefaultsSuite)!)
    store.notificationsEnabled = false
    return store
}

private struct ScreenshotRunnerHost: View {
    enum Target { case exercise, rest, laterSet }

    let modelContext: ModelContext
    let target: Target
    var seedHistory = false
    @StateObject private var settings: SettingsStore
    @StateObject private var runnerViewModel: RunnerViewModel
    @State private var started = false

    init(modelContext: ModelContext, target: Target, seedHistory: Bool = false) {
        self.modelContext = modelContext
        self.target = target
        self.seedHistory = seedHistory
        let ephemeral = makeScreenshotSettings()
        _settings = StateObject(wrappedValue: ephemeral)
        _runnerViewModel = StateObject(wrappedValue: RunnerViewModel(settings: ephemeral))
    }

    var body: some View {
        RunnerView()
            .environmentObject(runnerViewModel)
            .environmentObject(settings)
            .task {
                guard !started else { return }
                started = true
                runnerViewModel.configure(modelContext: modelContext)
                let routineID = GlassUIVisualQAFixture.routineID
                let descriptor = FetchDescriptor<Routine>(
                    predicate: #Predicate { $0.id == routineID }
                )
                guard let routine = try? modelContext.fetch(descriptor).first else { return }
                if seedHistory { seedPreviousPerformance(routineId: routine.id) }
                // Phase-bound public API only — no state-machine change.
                // ACTIVE first set = exercise phase (static, no ticking timer).
                // REST = one Complete → rest hero. LATER SET = Complete (record
                // set 1 → rest) then Complete (finish rest → set 2 exercise),
                // yielding a static exercise phase advanced past the first set.
                runnerViewModel.start(routine: routine)
                switch target {
                case .exercise:
                    break
                case .rest:
                    if let context = runnerViewModel.completeContext {
                        runnerViewModel.handle(action: .complete, context: context)
                    }
                case .laterSet:
                    if let exerciseContext = runnerViewModel.completeContext {
                        runnerViewModel.handle(action: .complete, context: exerciseContext)
                    }
                    if let restContext = runnerViewModel.completeContext {
                        runnerViewModel.handle(action: .complete, context: restContext)
                    }
                }
                runnerViewModel.refreshExerciseInsight()
            }
    }

    /// Seeds one prior completed session whose StepResults match the routine's
    /// steps (all sets at target) so the Runner shows a Previous Performance
    /// and a +1-rep suggestion. DEBUG-only screenshot data.
    private func seedPreviousPerformance(routineId: UUID) {
        let stepDescriptor = FetchDescriptor<Step>(
            predicate: #Predicate { $0.routineId == routineId }
        )
        guard let steps = try? modelContext.fetch(stepDescriptor), !steps.isEmpty else { return }
        let past = Session(
            routineId: routineId,
            dayDate: Date().addingTimeInterval(-3 * 86_400),
            startedAt: Date().addingTimeInterval(-3 * 86_400),
            status: .completed
        )
        modelContext.insert(past)
        for step in steps {
            for setIndex in 0..<max(1, step.sets) {
                modelContext.insert(StepResult(
                    sessionId: past.id, stepId: step.id, setIndex: setIndex,
                    done: true, actualReps: step.repsTarget
                ))
            }
        }
        try? modelContext.save()
    }
}

/// DEBUG-only host for the App Store **Home** screenshot. Renders the real
/// production `TodayView` over the seeded fixture (active gym
/// "Pulse Fitness 渋谷" with machines), so the image shows a polished,
/// truthful current-main Home — never the UI-test "UIテストジム" empty state.
/// No production Home logic is changed; only presentation env is provided.
private struct ScreenshotHomeHost: View {
    let modelContext: ModelContext
    @StateObject private var settings: SettingsStore
    @StateObject private var runnerViewModel: RunnerViewModel

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
        let ephemeral = makeScreenshotSettings()
        _settings = StateObject(wrappedValue: ephemeral)
        _runnerViewModel = StateObject(wrappedValue: RunnerViewModel(settings: ephemeral))
    }

    var body: some View {
        TodayView(onResumeRunner: {})
            .environmentObject(runnerViewModel)
            .environmentObject(settings)
    }
}

/// DEBUG-only host for the Nutrition tab over the seeded meals. Settings come
/// from the throwaway screenshot suite, never `.standard`.
private struct ScreenshotNutritionHost: View {
    @StateObject private var settings = makeScreenshotSettings()

    var body: some View {
        NavigationStack { NutritionView() }
            .environmentObject(settings)
    }
}

/// DEBUG-only host for the My Gym / machine / Custom Machine inventory states.
/// Builds its OWN isolated in-memory container per mode and renders the real
/// production views — no production store write, no `UserDefaults.standard`.
private struct ScreenshotGymHost: View {
    let mode: GlassUIVisualQAFixture.GymInventoryMode
    @State private var container: ModelContainer

    init(mode: GlassUIVisualQAFixture.GymInventoryMode) {
        self.mode = mode
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let built = try! ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        GlassUIVisualQAFixture.seedGymInventory(mode: mode, into: built.mainContext)
        _container = State(initialValue: built)
    }

    var body: some View {
        content.modelContainer(container)
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .empty, .multiple:
            MyGymHomeView()
        case .noneSelected:
            if let gym = firstGym {
                ManualMachineSelectionView(gym: gym)
            } else {
                unavailable
            }
        case .customAdd:
            if let gym = firstGym {
                CustomMachineFormView(gym: gym)
            } else {
                unavailable
            }
        case .customEdit:
            if let gym = firstGym, let machine = firstCustomMachine {
                CustomMachineFormView(gym: gym, editing: machine)
            } else {
                unavailable
            }
        }
    }

    private var unavailable: some View {
        ContentUnavailableView("Inventory fixture unavailable", systemImage: "exclamationmark.triangle")
    }

    private var firstGym: Gym? {
        try? container.mainContext.fetch(FetchDescriptor<Gym>()).first
    }
    private var firstCustomMachine: CustomMachine? {
        try? container.mainContext.fetch(FetchDescriptor<CustomMachine>()).first
    }
}

enum GlassUIVisualQAFixture {
    static let gymID = UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB54E10")!
    static let featuredSessionID = UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB55001")!
    private static let timestamp = Date(timeIntervalSince1970: 1_735_689_600)
    /// Exposed (not private) so the DEBUG screenshot Runner host can start the
    /// seeded routine deterministically.
    static let routineID = UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB54001")!
    private static let stepIDs = [
        UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB54101")!,
        UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB54102")!,
        UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB54103")!,
    ]
    private static let sessionIDs = [
        featuredSessionID,
        UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB55002")!,
        UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB55003")!,
    ]

    /// Seeds real catalog entries in catalog order with stable model IDs.
    /// The selected set spans every planner category and includes several
    /// chest entries, guaranteeing a non-empty single-workout preview.
    static let machineIDs = [
        "chest_press",
        "incline_chest_press",
        "pec_deck",
        "lat_pulldown",
        "seated_row",
        "shoulder_press",
        "arm_curl_machine",
        "leg_press",
        "leg_curl",
        "leg_extension",
        "calf_raise",
        "abdominal_machine",
        "treadmill",
    ]

    /// The request that produces `weeklyCandidate`. Kept as the single source
    /// of truth so the DEBUG review screen can seed its input controls to match
    /// the shown candidate (no input/candidate mismatch).
    static let weeklyRequest = TrainingPlanGenerationRequest(
        goal: .hypertrophy,
        daysPerWeek: 3,
        targetBodyParts: [.chest, .back, .legs],
        experienceLevel: .intermediate,
        preferredSplit: .upperLower
    )

    /// Generated from the fixture gym's own machines (not the whole catalog),
    /// matching what a user at this gym would be offered.
    static let weeklyCandidate = RuleBasedWeeklyPlanGenerator.generate(
        request: weeklyRequest,
        equipment: machineIDs
            .compactMap(MachineCatalog.entry(for:))
            .map { AvailableEquipment(entry: $0) }
    )

    @MainActor
    static func seed(into context: ModelContext) throws {
        let gym = Gym(
            id: gymID,
            name: "Pulse Fitness 渋谷",
            officialUrl: nil,
            isActive: true,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        context.insert(gym)

        for (index, machineID) in machineIDs.enumerated() {
            guard let entry = MachineCatalog.entry(for: machineID) else {
                assertionFailure("Unknown visual QA machine: \(machineID)")
                continue
            }
            context.insert(
                GymMachine(
                    id: stableMachineID(index: index),
                    gymId: gymID,
                    machineId: entry.id,
                    displayName: entry.displayName,
                    isAvailable: true,
                    addedAt: timestamp
                )
            )
        }

        let routine = Routine(
            id: routineID,
            name: "上半身プッシュ",
            createdAt: timestamp.addingTimeInterval(-14 * 86_400),
            updatedAt: timestamp,
            isPinned: true
        )
        context.insert(routine)

        // ペックデック is second so the Runner's "次" chip fits unabbreviated
        // on 1206-wide captures; ショルダープレス truncated there.
        let steps = [
            Step(
                id: stepIDs[0],
                routineId: routineID,
                order: 0,
                title: "チェストプレス",
                sets: 3,
                repsTarget: 10,
                restSeconds: 90,
                exerciseId: "machine_chest_press"
            ),
            Step(
                id: stepIDs[1],
                routineId: routineID,
                order: 2,
                title: "ショルダープレス",
                sets: 3,
                repsTarget: 10,
                restSeconds: 90,
                exerciseId: "machine_shoulder_press"
            ),
            Step(
                id: stepIDs[2],
                routineId: routineID,
                order: 1,
                title: "ペックデック",
                sets: 2,
                repsTarget: 12,
                restSeconds: 60,
                exerciseId: "machine_pec_deck"
            ),
        ]
        steps.forEach(context.insert)

        // Relative to launch so Progress's calendar-week summary and History
        // never show a stale date. Days 0/2/4 all fall in the current week
        // from Wednesday on (weeks start Sunday in ja_JP); earlier in the week
        // fewer of them count as "今週".
        let sessions = [(0, 3_180), (2, 2_940), (4, 2_760)].enumerated().map { index, spec in
            let (daysAgo, seconds) = spec
            let start = sessionStart(daysAgo: daysAgo)
            return Session(
                id: sessionIDs[index],
                routineId: routineID,
                dayDate: DateUtils.startOfDay(start),
                startedAt: start,
                endedAt: start.addingTimeInterval(TimeInterval(seconds)),
                status: .completed,
                totalSeconds: seconds
            )
        }
        sessions.forEach(context.insert)

        for (sessionIndex, session) in sessions.enumerated() {
            for (stepIndex, step) in steps.enumerated() {
                for setIndex in 0..<step.sets {
                    context.insert(
                        StepResult(
                            id: stableResultID(
                                sessionIndex: sessionIndex,
                                stepIndex: stepIndex,
                                setIndex: setIndex
                            ),
                            sessionId: session.id,
                            stepId: step.id,
                            setIndex: setIndex,
                            done: true,
                            actualReps: step.repsTarget - min(sessionIndex, 1)
                        )
                    )
                }
            }
        }
        try context.save()
    }

    /// Today's session is a 07:00 workout (or two hours ago, if capturing
    /// earlier, so it is never in the future); earlier ones are 19:00 workouts.
    static func sessionStart(daysAgo: Int, now: Date = Date()) -> Date {
        let calendar = Calendar.current
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: now))!
        guard daysAgo == 0 else { return day.addingTimeInterval(19 * 3_600) }
        return min(day.addingTimeInterval(7 * 3_600), now.addingTimeInterval(-2 * 3_600))
    }

    // MARK: - Nutrition

    static let profileID = UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB57001")!
    static let mealIDs = [
        UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB57101")!,
        UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB57102")!,
        UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB57103")!,
    ]

    /// Today's meals (1,650 kcal / 110 g protein), a guest profile and today's
    /// weight, so the intake target comes from the real profile calculation.
    /// Kept out of `seed` because these models differ from the V6 schema the
    /// older route tests build their containers from.
    @MainActor
    static func seedNutrition(into context: ModelContext, now: Date = Date()) throws {
        let today = DateUtils.startOfDay(now)
        context.insert(
            UserProfile(
                id: profileID,
                heightCm: 172,
                ageYears: 32,
                biologicalSex: .male,
                activityFactor: .moderate,
                goalWeightKg: 70.0,
                weeklyChangeKg: -0.25,
                updatedAt: timestamp
            )
        )
        context.insert(DayLog(date: today, sleepMinutes: 420, weightKg: 72.4))

        let meals: [(MealSlot, String, Int, Int, Int, Int, Int)] = [
            (.breakfast, "オートミールとゆで卵", 520, 30, 62, 18, 7 * 60 + 30),
            (.lunch, "鶏むね肉の定食", 780, 50, 95, 20, 12 * 60 + 30),
            (.snack, "プロテインとバナナ", 350, 30, 50, 4, 15 * 60 + 30),
        ]
        for (index, meal) in meals.enumerated() {
            let (slot, name, kcal, protein, carbs, fat, minute) = meal
            context.insert(
                MealEntry(
                    id: mealIDs[index],
                    dayDate: today,
                    slot: slot,
                    name: name,
                    kcal: kcal,
                    proteinGrams: protein,
                    carbGrams: carbs,
                    fatGrams: fat,
                    status: .confirmed,
                    source: .manual,
                    createdAt: today.addingTimeInterval(TimeInterval(minute * 60))
                )
            )
        }
        try context.save()
    }

    private static func stableMachineID(index: Int) -> UUID {
        UUID(uuidString: String(format: "B134D9F0-25D8-4AA7-A5B9-%012X", index + 1))!
    }

    // MARK: - My Gym inventory (Slice 3)

    static let secondGymID = UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB54E20")!
    static let customMachineID = UUID(uuidString: "B134D9F0-25D8-4AA7-A5B9-1FE6DAB54E30")!

    enum GymInventoryMode { case empty, multiple, noneSelected, customAdd, customEdit }

    /// Seeds deterministic Gym / GymMachine / CustomMachine data for the My Gym
    /// inventory routes. All gyms use `officialUrl == nil` (no example.com).
    /// In-memory only; the caller provides an isolated container's context.
    @MainActor
    static func seedGymInventory(mode: GymInventoryMode, into context: ModelContext) {
        func makeGym(_ id: UUID, _ name: String, active: Bool) -> Gym {
            Gym(id: id, name: name, officialUrl: nil, isActive: active,
                createdAt: timestamp, updatedAt: timestamp)
        }
        func addMachines(_ gymId: UUID, count: Int, indexOffset: Int) {
            for (i, machineID) in machineIDs.prefix(count).enumerated() {
                guard let entry = MachineCatalog.entry(for: machineID) else { continue }
                context.insert(GymMachine(
                    id: stableMachineID(index: indexOffset + i),
                    gymId: gymId, machineId: entry.id, displayName: entry.displayName,
                    isAvailable: true, addedAt: timestamp
                ))
            }
        }
        switch mode {
        case .empty:
            break
        case .multiple:
            context.insert(makeGym(gymID, "Pulse Fitness 渋谷", active: true))
            addMachines(gymID, count: 11, indexOffset: 0)
            context.insert(makeGym(secondGymID, "Central Training Lab", active: false))
            addMachines(secondGymID, count: 6, indexOffset: 100)
        case .noneSelected:
            context.insert(makeGym(gymID, "Pulse Fitness 渋谷", active: true))
        case .customAdd:
            context.insert(makeGym(gymID, "Pulse Fitness 渋谷", active: true))
        case .customEdit:
            context.insert(makeGym(gymID, "Pulse Fitness 渋谷", active: true))
            context.insert(CustomMachine(
                id: customMachineID, gymId: gymID, displayName: "ケーブルロー",
                bodyParts: [BodyPart.back.rawValue],
                equipmentType: EquipmentType.cable.rawValue,
                notes: "フォーム確認用", isAvailable: true,
                createdAt: timestamp, updatedAt: timestamp
            ))
        }
        try? context.save()
    }

    private static func stableResultID(
        sessionIndex: Int,
        stepIndex: Int,
        setIndex: Int
    ) -> UUID {
        let suffix = 0x5600 + sessionIndex * 0x100 + stepIndex * 0x10 + setIndex
        return UUID(
            uuidString: String(format: "B134D9F0-25D8-4AA7-A5B9-%012X", suffix)
        )!
    }
}
/// DEBUG-only host for the sync screens. Its own in-memory store, a fixed
/// QA account that is never a real one, and a server stub that answers
/// "paused", so nothing leaves the simulator. Writes that QA account's sync
/// switch to UserDefaults so the switch renders on.
struct ScreenshotSyncHost: View {
    let showsDetail: Bool
    @State private var coordinator: WorkoutSyncCoordinator?
    @State private var item: SyncConflictItem?

    static let account = UUID(uuidString: "5C5C5C5C-0000-4000-8000-00000000A11C")!

    private struct PausedServer: WorkoutSyncAPI {
        func upload(_ request: WorkoutSyncUploadRequest, sessionToken: String) async throws -> WorkoutSyncUploadResponse {
            throw WorkoutSyncAPIError.paused(retryAfterSeconds: 300)
        }
        func pull(since: Int, sessionToken: String) async throws -> WorkoutSyncPullResponse {
            throw WorkoutSyncAPIError.paused(retryAfterSeconds: 300)
        }
        func uploadRoutines(_ request: RoutineSyncUploadRequest, sessionToken: String) async throws -> RoutineSyncUploadResponse {
            throw WorkoutSyncAPIError.paused(retryAfterSeconds: 300)
        }
        func pullRoutines(since: Int, sessionToken: String) async throws -> RoutineSyncPullResponse {
            throw WorkoutSyncAPIError.paused(retryAfterSeconds: 300)
        }
    }

    var body: some View {
        Group {
            if let coordinator {
                if showsDetail, let item {
                    SyncConflictDetailView(coordinator: coordinator, item: item)
                } else {
                    ScrollView {
                        SettingsChrome.glassCard {
                            VStack(alignment: .leading, spacing: 14) {
                                SettingsChrome.sectionHeader(icon: "person.crop.circle", title: "アカウント")
                                WorkoutSyncAccountRow(coordinator: coordinator)
                            }
                        }
                        .padding(16)
                    }
                    .navigationTitle("アカウント")
                }
            } else {
                ProgressView()
            }
        }
        .task {
            guard coordinator == nil, let built = try? await Self.build() else { return }
            item = built.conflictItems().first
            coordinator = built
        }
    }

    @MainActor
    private static func build() async throws -> WorkoutSyncCoordinator {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let context = container.mainContext
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let session = Session(routineId: UUID(), dayDate: start, startedAt: start, endedAt: start.addingTimeInterval(2700),
                              status: .completed, totalSeconds: 2700, ownerAccountID: account)
        context.insert(session)
        let set = StepResult(sessionId: session.id, stepId: UUID(), setIndex: 0, done: true, actualReps: 8,
                             ownerAccountID: account, weightKg: 60, plannedSetsAtExecution: 3,
                             exerciseIdAtExecution: "bench_press", exerciseTitleAtExecution: "ベンチプレス")
        context.insert(set)
        let shared = Routine(name: "全身（共有）")
        shared.ownership = .undetermined
        context.insert(shared)
        context.insert(Step(routineId: shared.id, order: 0, title: "スクワット", sets: 3, repsTarget: 8, restSeconds: 90))
        try RoutineStamping.withoutStamping { try context.save() }

        // Acknowledged once, then edited here while the cloud changed it too.
        let engine = WorkoutSyncEngine(accountID: account)
        var journal = WorkoutSyncJournal(accountID: account)
        let plan = try engine.pushPlan(journal: journal, in: context)
        let request = WorkoutSyncUploadRequest(sessions: plan.sessions, stepResults: plan.stepResults)
        let accepted = WorkoutSyncUploadResponse(
            changeSeq: 2, setMetadataVersion: 1, revisionVersion: 1,
            accepted: .init(sessions: plan.sessions.map { .init(id: $0.record.id, changeSeq: 2) },
                            stepResults: plan.stepResults.map { .init(id: $0.record.id, changeSeq: 2) }),
            conflicts: .init(sessions: [], stepResults: []))
        _ = try engine.applyUpload(accepted, sent: request, journal: &journal, in: context)
        set.actualReps = 6
        try context.save()
        var server = try journal.stepResults[set.id.uuidString]?.acked ?? { throw CocoaError(.featureUnsupported) }()
        server.reps = 10
        server.weightKg = 62.5
        let page = WorkoutSyncPullResponse(changeSeq: 3, hasMore: false, setMetadataVersion: 1, revisionVersion: 1,
                                           sessions: [], stepResults: [.init(record: server, changeSeq: 3)])
        _ = try engine.applyPull(page, journal: &journal, in: context)
        journal.lastSyncedAt = start.addingTimeInterval(3600)
        let journals = WorkoutSyncJournalStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotSync-\(UUID().uuidString)", isDirectory: true))
        try journals.save(journal)

        WorkoutSyncFeature.setUserPreference(true, for: account)
        let coordinator = WorkoutSyncCoordinator(
            container: container, api: PausedServer(), token: { "qa" },
            authority: WorkoutScopeAuthority(scope: .account(account)),
            journals: journals, isEnabled: { true }, debounce: .seconds(3600))
        _ = await coordinator.syncNow()
        return coordinator
    }
}

// MARK: - Progress v2 fixture

extension GlassUIVisualQAFixture {
    static let strengthRoutineID = UUID(uuidString: "C5A1E000-0000-4000-8000-000000000001")!
    static let strengthBenchStepID = UUID(uuidString: "C5A1E000-0000-4000-8000-000000000002")!
    static let strengthSquatStepID = UUID(uuidString: "C5A1E000-0000-4000-8000-000000000003")!
    static let strengthPullUpStepID = UUID(uuidString: "C5A1E000-0000-4000-8000-000000000004")!

    /// Twelve weeks, two workouts a week, of a steadily progressing bench
    /// press and squat plus a body-weight pull-up, ending today with records.
    /// Deterministic apart from being anchored to launch day.
    @MainActor
    static func seedStrengthHistory(into context: ModelContext, now: Date = Date()) throws {
        context.insert(Routine(id: strengthRoutineID, name: "BIG3", createdAt: now, updatedAt: now))
        let steps = [
            Step(id: strengthBenchStepID, routineId: strengthRoutineID, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 5, restSeconds: 150, exerciseId: "bench_press"),
            Step(id: strengthSquatStepID, routineId: strengthRoutineID, order: 1, title: "バーベルスクワット", sets: 3, repsTarget: 5, restSeconds: 180, exerciseId: "barbell_back_squat"),
            Step(id: strengthPullUpStepID, routineId: strengthRoutineID, order: 2, title: "プルアップ", sets: 3, repsTarget: 8, restSeconds: 120, exerciseId: "pull_up"),
        ]
        steps.forEach(context.insert)
        for workout in 0..<24 {
            let daysAgo = (23 - workout) * 7 / 2 + 1 - (workout == 23 ? 1 : 0)
            let start = sessionStart(daysAgo: max(0, daysAgo), now: now)
            let session = Session(routineId: strengthRoutineID, dayDate: DateUtils.startOfDay(start), startedAt: start,
                                  endedAt: start.addingTimeInterval(3_300), status: .completed, totalSeconds: 3_300)
            context.insert(session)
            let bench = 60 + Double(workout / 2) * 2.5
            let squat = 80 + Double(workout / 2) * 5
            let pullUps = 5 + workout / 5
            let plan: [(Step, Double?, [Int])] = [
                (steps[0], bench, workout % 2 == 0 ? [5, 5, 5] : [6, 5, 4]),
                (steps[1], squat, [5, 5, 5]),
                (steps[2], nil, [pullUps, pullUps, max(1, pullUps - 1)]),
            ]
            for (step, kg, reps) in plan {
                if let kg {
                    context.insert(StepResult(sessionId: session.id, stepId: step.id, setIndex: 0, done: true, actualReps: 10,
                                              weightKg: kg / 2, exerciseIdAtExecution: step.exerciseId,
                                              exerciseTitleAtExecution: step.title, setTypeRaw: WorkoutSetType.warmup.storedRawValue))
                }
                for (index, count) in reps.enumerated() {
                    context.insert(StepResult(sessionId: session.id, stepId: step.id, setIndex: index + 1, done: true,
                                              actualReps: count, weightKg: kg, plannedSetsAtExecution: kg == nil ? 3 : 4,
                                              exerciseIdAtExecution: step.exerciseId, exerciseTitleAtExecution: step.title))
                }
            }
        }
        try context.save()
    }
}

/// Opens the bench press history directly, as tapping its row would.
private struct StrengthDetailQAHost: View {
    @EnvironmentObject private var dataScope: WorkoutDataScopeResolver
    @Query private var sessions: [Session]
    @Query private var results: [StepResult]
    @Query private var steps: [Step]

    var body: some View {
        let histories = StrengthProgressQuery.histories(steps: steps, sessions: sessions, results: results)
        if let bench = histories.first(where: { $0.exerciseId == "bench_press" }) {
            ExerciseStrengthDetailView(history: bench)
        } else {
            ProgressView()
        }
    }
}
/// The Completion screen for the newest strength-fixture workout.
private struct CompletionRecordsQAHost: View {
    @Query(sort: [SortDescriptor(\Session.startedAt, order: .reverse)]) private var sessions: [Session]
    @Query private var results: [StepResult]
    @Query private var steps: [Step]

    var body: some View {
        if let latest = sessions.first(where: { $0.routineId == GlassUIVisualQAFixture.strengthRoutineID }) {
            WorkoutCompletionView(
                summary: WorkoutCompletionSummary.make(sessionId: latest.id, duration: TimeInterval(latest.totalSeconds),
                                                       results: results, steps: steps),
                onDone: {}
            )
        } else {
            ProgressView()
        }
    }
}

/// A restore preview built from the fixture's own backup, with two workouts
/// given new ids so the preview has something to add.
private struct RestorePreviewQAHost: View {
    @Environment(\.modelContext) private var modelContext
    @State private var plan: LocalBackupRestorePlan?

    var body: some View {
        NavigationStack {
            if let plan {
                RestorePreviewView(plan: plan, onCancel: {}, onRestore: {})
            } else {
                ProgressView()
            }
        }
        .task {
            guard var payload = try? LocalBackupExporter.payload(context: modelContext, scope: .guest) else { return }
            for index in payload.sessions.indices.prefix(2) {
                let old = payload.sessions[index].id, new = UUID()
                payload.sessions[index].id = new
                for r in payload.setResults.indices where payload.setResults[r].sessionId == old {
                    payload.setResults[r].sessionId = new
                    payload.setResults[r].id = UUID()
                }
            }
            guard let data = try? LocalBackupCodec.encode(payload, owner: .guest, createdAt: .now, appVersion: "1.2 (QA)"),
                  let envelope = try? LocalBackupCodec.decode(data) else { return }
            plan = try? LocalBackupRestore.plan(envelope, context: modelContext, scope: .guest)
        }
    }
}
#endif

/// A three-day plan: two Days done this week, the three weeks before achieved,
/// plus one workout outside the plan.
private struct SavedPlanProgressQAHost: View {
    @Environment(\.modelContext) private var modelContext
    @State private var plan: SavedTrainingPlan?
    @State private var runner = RunnerViewModel(settings: makeScreenshotSettings())
    @StateObject private var settings = makeScreenshotSettings()

    var body: some View {
        Group {
            if let plan {
                SavedTrainingPlanDetailView(plan: plan)
                    .environmentObject(runner)
                    .environmentObject(settings)
            } else {
                ProgressView()
            }
        }
        .task {
            guard plan == nil else { return }
            let now = Date()
            let made = SavedTrainingPlan(name: "筋肥大・上下分割・週3日", goalRaw: "hypertrophy", splitRaw: "upperLower",
                                         daysPerWeek: 3, createdAt: now.addingTimeInterval(-40 * 86_400))
            modelContext.insert(made)
            let days = ["Day 1 上半身", "Day 2 下半身", "Day 3 全身"].enumerated().map { index, name in
                let routine = Routine(name: name)
                routine.savedTrainingPlanId = made.id
                routine.planDayIndex = index
                modelContext.insert(routine)
                modelContext.insert(Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 8, restSeconds: 90))
                return routine
            }
            let calendar = Calendar.current
            let weekStart = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? now
            func add(_ routine: Routine, _ date: Date) {
                modelContext.insert(Session(routineId: routine.id, dayDate: date, startedAt: date, status: .completed))
            }
            add(days[0], weekStart.addingTimeInterval(10 * 3600))
            add(days[1], min(now, weekStart.addingTimeInterval(34 * 3600)))
            for week in 1...3 {
                let start = weekStart.addingTimeInterval(Double(-7 * week) * 86_400)
                for (offset, day) in days.enumerated() { add(day, start.addingTimeInterval(Double(offset * 2) * 86_400 + 36_000)) }
            }
            add(Routine(name: "フリー"), weekStart.addingTimeInterval(20 * 3600))
            plan = made
        }
    }
}
