#if DEBUG
import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

// Serialized so the many in-memory `ModelContainer` fixtures aren't all built
// concurrently (parallel SwiftData container creation is flaky under the test
// runner). Test-only; does not affect app behavior.
@Suite(.serialized)
@MainActor
struct GlassUIVisualQARouteTests {
    private let argument = "-pulsecue-debug-glass-ui-route"

    @Test func routeIsAbsentWithoutExactArgumentAndValue() {
        #expect(PulseCueUITestSupport.requestedGlassUIRoute([]) == nil)
        #expect(PulseCueUITestSupport.requestedGlassUIRoute([argument]) == nil)
        #expect(PulseCueUITestSupport.requestedGlassUIRoute(["preview-single"]) == nil)
    }

    @Test func everyRepresentativeRouteParsesDeterministically() {
        #expect(Set(GlassUIVisualQARoute.allCases.map(\.rawValue)) == [
            "home",
            "progress",
            "nutrition",
            "mygym-active",
            "mygym-empty",
            "mygym-multiple",
            "machine-selection",
            "machine-selection-none-selected",
            "custom-machine-add",
            "custom-machine-edit",
            "planner",
            "quick-plan-condition",
            "quick-plan-preview",
            "replacement-sheet",
            "replacement-sheet-empty",
            "preview-single",
            "preview-weekly-before-generation",
            "preview-weekly",
            "planner-unavailable-target",
            "exercise-library-search-results",
            "exercise-library-no-results",
            "history-populated",
            "history-detail",
            "runner-active",
            "runner-active-previous-performance",
            "runner-active-later-set",
            "runner-rest",
            "workout-completion",
            "workout-completion-skipped",
            "routine-selection",
            "routine-detail",
            "daylog-sleep-input",
            "daylog-weight-input",
            "exercise-library",
            "form-guide",
            "form-guide-instructions-expanded",
            "onboarding",
            "first-launch-waiting",
            "login",
            "sync-settings",
            "sync-conflict-detail",
            "ai-coach",
            "machine-candidate-preview",
            "progress-strength",
            "progress-strength-detail",
            "workout-completion-records",
            "data-management",
            "restore-preview",
            "saved-plan-progress",
        ])
        for route in GlassUIVisualQARoute.allCases {
            let args = ["Pulse Cue", argument, route.rawValue]
            #expect(PulseCueUITestSupport.requestedGlassUIRoute(args) == route)
            #expect(PulseCueUITestSupport.requestedGlassUIRoute(args) == route)
        }
    }

    @Test func unknownAndEmptyValuesDoNotForkStartup() {
        #expect(PulseCueUITestSupport.requestedGlassUIRoute([argument, ""]) == nil)
        #expect(PulseCueUITestSupport.requestedGlassUIRoute([argument, "unknown"]) == nil)
    }

    @Test func isolatedRouteWinsWithoutCustomMachineOnboardingWrite() {
        let combined = [
            "-pulsecue-ui-test-custom-machine-flow",
            argument,
            GlassUIVisualQARoute.myGymActive.rawValue,
        ]
        #expect(PulseCueUITestSupport.requestedGlassUIRoute(combined) == .myGymActive)
        #expect(!PulseCueUITestSupport.shouldCompleteCustomMachineOnboarding(combined))
        #expect(PulseCueUITestSupport.shouldCompleteCustomMachineOnboarding([
            "-pulsecue-ui-test-custom-machine-flow",
        ]))
    }

    @Test func fixtureUsesRealCatalogEntriesIncludingChestEquipment() {
        let entries = GlassUIVisualQAFixture.machineIDs.compactMap(MachineCatalog.entry(for:))
        #expect(entries.count == GlassUIVisualQAFixture.machineIDs.count)
        #expect(entries.contains { $0.bodyParts.contains(.chest) })
    }

    @Test func historyFixtureHasStableConnectedRecords() throws {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext

        try GlassUIVisualQAFixture.seed(into: context)

        let routines = try context.fetch(FetchDescriptor<Routine>())
        let steps = try context.fetch(FetchDescriptor<Step>())
        let sessions = try context.fetch(FetchDescriptor<Session>())
        let results = try context.fetch(FetchDescriptor<StepResult>())

        #expect(routines.count == 1)
        #expect(steps.count == 3)
        #expect(sessions.count == 3)
        #expect(results.count == 24)
        #expect(sessions.contains { $0.id == GlassUIVisualQAFixture.featuredSessionID })

        let routineIDs = Set(routines.map(\.id))
        let sessionIDs = Set(sessions.map(\.id))
        let stepIDs = Set(steps.map(\.id))
        #expect(steps.allSatisfy { routineIDs.contains($0.routineId) })
        #expect(sessions.allSatisfy { routineIDs.contains($0.routineId) })
        #expect(results.allSatisfy {
            sessionIDs.contains($0.sessionId) && stepIDs.contains($0.stepId)
        })
    }

    /// Returns a retained in-memory container (the caller MUST keep it alive —
    /// `mainContext` dangles if the container deallocates).
    private func inventoryContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        return try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    @Test func screenshotGymFixturesHaveNoExampleComAndNilURL() throws {
        // The shared fixture gym must not expose example.com in any screenshot.
        let container = try inventoryContainer()
        let context = container.mainContext
        try GlassUIVisualQAFixture.seed(into: context)
        for gym in try context.fetch(FetchDescriptor<Gym>()) {
            #expect(gym.officialUrl == nil)
        }
    }

    @Test func emptyGymInventoryModeSeedsNoGym() throws {
        let container = try inventoryContainer()
        let context = container.mainContext
        GlassUIVisualQAFixture.seedGymInventory(mode: .empty, into: context)
        #expect(try context.fetch(FetchDescriptor<Gym>()).isEmpty)
    }

    @Test func multipleGymInventoryModeIsDeterministic() throws {
        let container = try inventoryContainer()
        let context = container.mainContext
        GlassUIVisualQAFixture.seedGymInventory(mode: .multiple, into: context)
        let gyms = try context.fetch(FetchDescriptor<Gym>())
        #expect(gyms.count == 2)
        #expect(gyms.allSatisfy { $0.officialUrl == nil })
        #expect(gyms.contains { $0.name == "Pulse Fitness 渋谷" && $0.isActive })
        #expect(gyms.contains { $0.name == "Central Training Lab" && !$0.isActive })
        #expect(gyms.allSatisfy { !$0.name.contains("UIテスト") && !$0.name.contains("テスト用") })
    }

    @Test func noneSelectedInventoryModeHasGymWithoutMachines() throws {
        let container = try inventoryContainer()
        let context = container.mainContext
        GlassUIVisualQAFixture.seedGymInventory(mode: .noneSelected, into: context)
        #expect(try context.fetch(FetchDescriptor<Gym>()).count == 1)
        #expect(try context.fetch(FetchDescriptor<GymMachine>()).isEmpty)
    }

    @Test func customEditInventoryModeSeedsPopulatedCustomMachine() throws {
        let container = try inventoryContainer()
        let context = container.mainContext
        GlassUIVisualQAFixture.seedGymInventory(mode: .customEdit, into: context)
        let machine = try #require(try context.fetch(FetchDescriptor<CustomMachine>()).first)
        #expect(machine.displayName == "ケーブルロー")
        #expect(machine.bodyParts == [BodyPart.back.rawValue])
        #expect(machine.equipmentType == EquipmentType.cable.rawValue)
        #expect(machine.notes == "フォーム確認用")
    }

    @Test func exerciseLibrarySearchFixtureQueriesAreMeaningful() {
        // The library lists only guided exercises. The inventory search route
        // "プレス" must match ≥1, and the no-results route "スイム" must match 0,
        // using the real current catalog (no fixture rows fabricated).
        let guided = ExerciseLibrary.all.filter { FormGuideLibrary.hasGuide(for: $0.id) }
        #expect(guided.contains { $0.displayName.contains("プレス") })
        #expect(!guided.contains { $0.displayName.contains("スイム") })
    }

    @Test func formGuideSupportMappingIsUnchanged() {
        // Every guided exercise has a 3D motion profile in current main, so
        // there is no "guide without 3D" (unsupported) state to capture. This
        // pins that mapping so a regression would be caught.
        let guidedIDs = Set(ExerciseLibrary.all.map(\.id).filter { FormGuideLibrary.hasGuide(for: $0) })
        for id in guidedIDs {
            #expect(ExerciseMotionLibrary.hasProfile(for: id))
        }
        #expect(guidedIDs.count == 10)
    }

    @Test func weeklyPreviewFixtureIsGeneratedAndNonEmpty() {
        let candidate = GlassUIVisualQAFixture.weeklyCandidate
        #expect(candidate.daysPerWeek == 3)
        #expect(candidate.sessions.count == 3)
        #expect(!candidate.isEmpty)
    }

    /// The Home screenshot route renders `TodayView` over this fixture. It must
    /// present a polished, active gym with machines — never the UI-test
    /// "UIテストジム" empty-machine state that the review rejected.
    @Test func homeScreenshotFixtureUsesPolishedActiveGymWithMachines() throws {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        try GlassUIVisualQAFixture.seed(into: context)

        let gyms = try context.fetch(FetchDescriptor<Gym>())
        #expect(gyms.count == 1)
        let gym = try #require(gyms.first)
        #expect(gym.name == "Pulse Fitness 渋谷")
        #expect(gym.name != "UIテストジム")
        #expect(gym.isActive)

        let gymID = gym.id
        let machines = try context.fetch(FetchDescriptor<GymMachine>(
            predicate: #Predicate { $0.gymId == gymID }
        ))
        #expect(machines.count == GlassUIVisualQAFixture.machineIDs.count)
        #expect(machines.count > 0)
    }

    /// Drives a RunnerViewModel exactly like the DEBUG screenshot host so the
    /// runner-active / runner-rest routes are deterministic from the fixture.
    /// Uses only the existing public Runner API (no state-machine change).
    @Test func screenshotRunnerRoutesAreDeterministicFromFixture() throws {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        try GlassUIVisualQAFixture.seed(into: context)

        let routineID = GlassUIVisualQAFixture.routineID
        let routine = try #require(
            context.fetch(FetchDescriptor<Routine>(
                predicate: #Predicate { $0.id == routineID }
            )).first
        )

        RunnerPersistence.clear()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.screenshot.runner.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let vm = RunnerViewModel(settings: settings)
        vm.configure(modelContext: context)

        // ACTIVE (exercise phase) — first step, first set, static.
        vm.start(routine: routine)
        #expect(vm.phase == .exercise)
        #expect(vm.isRunning)
        #expect(vm.currentStep?.title == "チェストプレス")
        #expect(vm.currentSetIndex == 0)

        // REST — one Complete enters the rest hero.
        let exerciseContext = try #require(vm.completeContext)
        vm.handle(action: .complete, context: exerciseContext)
        #expect(vm.phase == .rest)
        #expect(vm.isRunning)
    }

    /// LATER SET: phase-bound Completes (record set 1 → rest → finish rest) land on a
    /// static exercise phase advanced past the first set — visually distinct
    /// from `runner-active`. Uses only the public Runner API.
    @Test func screenshotRunnerLaterSetIsDeterministicAndAdvanced() throws {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        try GlassUIVisualQAFixture.seed(into: context)
        let routineID = GlassUIVisualQAFixture.routineID
        let routine = try #require(
            context.fetch(FetchDescriptor<Routine>(predicate: #Predicate { $0.id == routineID })).first
        )

        RunnerPersistence.clear()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.screenshot.later.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let vm = RunnerViewModel(settings: settings)
        vm.configure(modelContext: context)

        vm.start(routine: routine)
        let exerciseContext = try #require(vm.completeContext)
        vm.handle(action: .complete, context: exerciseContext) // set 1 done → rest
        let restContext = try #require(vm.completeContext)
        vm.handle(action: .complete, context: restContext) // finish rest → next set exercise

        #expect(vm.phase == .exercise)
        #expect(vm.isRunning)
        // Advanced past the very first set (later set of same step, or next step).
        #expect(vm.currentSetIndex >= 1 || vm.currentStepIndex >= 1)
    }

    /// The App Store Progress shot must show a non-empty week. Days 0/2/4
    /// share a calendar week whenever "now" is Wednesday or later.
    @Test func sessionsFillTheCurrentWeekFromWednesday() throws {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        try GlassUIVisualQAFixture.seed(into: context)

        let sessions = try context.fetch(FetchDescriptor<Session>())
        let calendar = Calendar.current
        #expect(sessions.allSatisfy { $0.startedAt <= Date() })
        #expect(sessions.map { calendar.startOfDay(for: $0.startedAt) }.max() ?? .distantPast
            >= calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: Date()))!)

        var friday = Calendar(identifier: .gregorian)
        friday.firstWeekday = 1
        let now = try #require(friday.date(from: DateComponents(year: 2026, month: 10, day: 30, hour: 21)))
        let shifted = [0, 2, 4].map { GlassUIVisualQAFixture.sessionStart(daysAgo: $0, now: now) }
        let week = try #require(friday.dateInterval(of: .weekOfYear, for: now))
        #expect(shifted.allSatisfy { week.contains($0) && $0 <= now })
    }

    /// Nutrition shot: three confirmed meals today (1,650 kcal / 110 g) under a
    /// profile-calculated target that leaves a sensible remainder.
    @Test func nutritionFixtureShowsARecordedDayUnderTarget() throws {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let context = container.mainContext
        try GlassUIVisualQAFixture.seedNutrition(into: context)

        let meals = try context.fetch(FetchDescriptor<MealEntry>())
        let profile = try #require(context.fetch(FetchDescriptor<UserProfile>()).first)
        let log = try #require(context.fetch(FetchDescriptor<DayLog>()).first)
        #expect(meals.count == 3)
        #expect(meals.allSatisfy { $0.status == .confirmed && Calendar.current.isDateInToday($0.dayDate) })
        #expect(meals.allSatisfy { $0.ownerAccountID == nil })

        let summary = DailyNutritionSummary.make(
            dayLog: log,
            mealsForDay: meals,
            manualTargetKcal: nil,
            profileTargetKcal: profile.targetIntake(currentWeightKg: log.weightKg)
        )
        #expect(summary.consumedKcal == 1_650)
        #expect(summary.proteinGrams == 110)
        let target = try #require(summary.targetKcal)
        #expect((1_900...2_600).contains(target))
    }

    /// The weekly shot is generated from the fixture gym's machines only.
    @Test func weeklyPreviewUsesOnlyTheFixtureGymMachines() {
        let gymMachines = Set(GlassUIVisualQAFixture.machineIDs)
        let exercises = GlassUIVisualQAFixture.weeklyCandidate.sessions.flatMap(\.exercises)
        #expect(!exercises.isEmpty)
        #expect(exercises.allSatisfy { gymMachines.contains($0.machineId) })
    }
}
#endif

/// `-pulsecue-ui-test-fresh-state` (#247 / #276): what a UI test's first
/// launch removes, and that nothing happens without the argument.
@MainActor
struct UITestFreshStateTests {
    private let fresh = PulseCueUITestSupport.freshStateArgument
    private let quickPlan = PulseCueUITestSupport.quickPlanFlowArgument

    /// A directory of this test's own, never the real Application Support:
    /// the reset removes whole folders there, and `RunnerState` is where the
    /// Runner tests running alongside keep their saved state.
    private let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("UITestFreshStateTests-\(UUID().uuidString)", isDirectory: true)

    private func appSupport() throws -> URL {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// Writes one file of each kind of left-over state and the defaults keys.
    private func leaveState(in defaults: UserDefaults) throws -> [URL] {
        let base = try appSupport()
        var urls: [URL] = []
        for dir in ["RunnerState", "FreeWorkoutRest", "FreeWorkoutDraft"] {
            let folder = base.appendingPathComponent(dir, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("uitest-probe.json")
            try Data("{}".utf8).write(to: file)
            urls.append(file)
        }
        let store = base.appendingPathComponent(PulseCueUITestSupport.quickPlanStoreName)
        try Data().write(to: store)
        urls.append(store)
        defaults.set("x", forKey: RunnerPersistence.guestKey)
        defaults.set("x", forKey: RunnerPersistence.guestKey + ".00000000-0000-0000-0000-000000000001")
        defaults.set("x", forKey: UserDefaultsRestActivityBindings.key)
        defaults.set(true, forKey: "unrelated.setting")
        return urls
    }

    private func suite() throws -> (UserDefaults, String) {
        let name = "uitest-fresh-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: name)), name)
    }

    @Test func aFreshLaunchRemovesWhatAnEarlierTestLeft() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let urls = try leaveState(in: defaults)
        PulseCueUITestSupport.resetTransientStateIfRequested([fresh, quickPlan], defaults: defaults, baseDirectory: try appSupport())
        for url in urls { #expect(!FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) survived") }
        #expect(defaults.object(forKey: RunnerPersistence.guestKey) == nil)
        #expect(defaults.object(forKey: RunnerPersistence.guestKey + ".00000000-0000-0000-0000-000000000001") == nil)
        #expect(defaults.object(forKey: UserDefaultsRestActivityBindings.key) == nil)
        #expect(defaults.bool(forKey: "unrelated.setting"), "an unrelated setting was cleared")
    }

    /// The flake in `WorkoutDataScopeLaunchRestoreTests`: this suite used to
    /// reset the real Application Support, deleting the `RunnerState` folder
    /// that Runner tests running alongside had just written their resume
    /// point to. Given its own directory, it leaves theirs alone.
    @Test func aResetInItsOwnDirectoryLeavesTheRealRunnerStateAlone() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let scope = WorkoutDataScope.account(UUID())
        defer { RunnerPersistence.clear(scope: scope) }
        let state = RunnerPersistentState(sessionId: UUID(), routineId: UUID(), phase: .exercise,
                                          stepIndex: 0, setIndex: 0, restDeadline: nil, lastUpdatedAt: Date())
        #expect(RunnerPersistence.save(state, scope: scope))
        _ = try leaveState(in: defaults)
        PulseCueUITestSupport.resetTransientStateIfRequested([fresh, quickPlan], defaults: defaults, baseDirectory: try appSupport())
        #expect(RunnerPersistence.load(scope: scope)?.sessionId == state.sessionId)
    }

    /// A relaunch inside a test (no argument) must find everything as left.
    @Test func withoutTheArgumentNothingIsTouched() throws {
        let (defaults, name) = try suite()
        defer { defaults.removePersistentDomain(forName: name) }
        let urls = try leaveState(in: defaults)
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        PulseCueUITestSupport.resetTransientStateIfRequested([quickPlan], defaults: defaults, baseDirectory: try appSupport())
        for url in urls { #expect(FileManager.default.fileExists(atPath: url.path)) }
        #expect(defaults.object(forKey: RunnerPersistence.guestKey) != nil)
        #expect(defaults.object(forKey: UserDefaultsRestActivityBindings.key) != nil)
    }

    /// The UI-test target writes the fresh-state argument as a literal; if it
    /// drifted from the app's constant, the reset would silently stop (#326).
    @Test func theUITestsPassTheSameFreshStateArgumentTheAppReads() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Pulse CueUITests/UITestSupport.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        #expect(text.contains("let fresh = \"\(PulseCueUITestSupport.freshStateArgument)\""))
    }

    @Test func samplesGoOnlyIntoAFreshQuickPlanStore() {
        #expect(PulseCueUITestSupport.sampleSeedingDecision([quickPlan]) == nil)
        #expect(PulseCueUITestSupport.sampleSeedingDecision([fresh, quickPlan]) == true)
        #expect(PulseCueUITestSupport.sampleSeedingDecision([fresh, "-pulsecue-ui-test-training-routines", "0"]) == false)
        #expect(PulseCueUITestSupport.sampleSeedingDecision([fresh, PulseCueUITestSupport.completionFlowArgument]) == false)
        #expect(PulseCueUITestSupport.sampleSeedingDecision([fresh, quickPlan, PulseCueUITestSupport.completionFlowArgument]) == false)
    }

    @Test func theQuickPlanFixtureKeepsItsOwnStoreAndTheOthersStayInMemory() {
        #expect(PulseCueUITestSupport.quickPlanStoreURL([quickPlan])?.lastPathComponent == PulseCueUITestSupport.quickPlanStoreName)
        #expect(PulseCueUITestSupport.quickPlanStoreURL([]) == nil)
        #expect(!PulseCueUITestSupport.usesInMemoryStore([quickPlan]))
        #expect(PulseCueUITestSupport.usesInMemoryStore([PulseCueUITestSupport.completionFlowArgument]))
        #expect(!PulseCueUITestSupport.usesInMemoryStore([]))
    }
}
