//
//  RoutineOriginTests.swift
//  Pulse CueTests
//
//  Routine origin semantics: Quick Plan "この内容で開始" creates a
//  `.workoutGenerated` routine (kept out of the library), "保存" creates a
//  `.userSaved` one, and combining the two never duplicates — an explicit save
//  promotes a previously-generated routine. Existing / manually created
//  routines default to `.userSaved`, so the library is unchanged.
//

import Combine
import Foundation
import SwiftData
import Testing
import UIKit
import UserNotifications
@testable import Pulse_Cue

@MainActor
struct RoutineOriginTests {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, Gym.self, GymMachine.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        return ModelContext(container)
    }

    private func makeViewModel(_ context: ModelContext) -> GeneratedPlanViewModel {
        let repo = GymRepository(modelContext: context)
        let gym = repo.createGym(name: "Test", makeActive: true)
        repo.setMachines(["bench_press", "chest_press", "pec_deck", "dumbbells"], for: gym)
        let vm = GeneratedPlanViewModel(
            gym: gym,
            request: QuickPlanRequest(bodyParts: [.chest], duration: .standardPlus, intensity: .standard)
        )
        vm.configure(modelContext: context)
        return vm
    }

    private func runner() -> RunnerViewModel {
        RunnerViewModel(settings: SettingsStore(defaults: UserDefaults(suiteName: "test.origin.\(UUID().uuidString)")!))
    }

    private func routines(_ context: ModelContext) -> [Routine] {
        (try? context.fetch(FetchDescriptor<Routine>())) ?? []
    }

    @Test
    func newRoutineDefaultsToUserSaved() {
        #expect(Routine(name: "手動").origin == .userSaved)
    }

    @Test
    func quickPlanSaveCreatesOneUserSavedRoutine() throws {
        let context = try makeContext()
        let vm = makeViewModel(context)
        vm.saveAsRoutine()
        let all = routines(context)
        #expect(all.count == 1)
        #expect(all.first?.origin == .userSaved)
    }

    @Test
    func quickPlanStartCreatesGeneratedRoutine() throws {
        let context = try makeContext()
        let vm = makeViewModel(context)
        let r = runner(); r.configure(modelContext: context)
        vm.startWorkout(restStore: RoutineRestPreferenceStore(), appDefaultRestSeconds: 60, runner: r)
        let all = routines(context)
        #expect(all.count == 1)
        #expect(all.first?.origin == .workoutGenerated)
    }

    @Test
    func startThenSavePromotesWithoutDuplicating() throws {
        let context = try makeContext()
        let vm = makeViewModel(context)
        let r = runner(); r.configure(modelContext: context)
        vm.startWorkout(restStore: RoutineRestPreferenceStore(), appDefaultRestSeconds: 60, runner: r)
        vm.saveAsRoutine()
        let all = routines(context)
        #expect(all.count == 1)                       // no duplicate
        #expect(all.first?.origin == .userSaved)      // promoted
    }

    @Test
    func saveThenStartStaysASingleUserSavedRoutine() throws {
        let context = try makeContext()
        let vm = makeViewModel(context)
        let r = runner(); r.configure(modelContext: context)
        vm.saveAsRoutine()
        vm.startWorkout(restStore: RoutineRestPreferenceStore(), appDefaultRestSeconds: 60, runner: r)
        let all = routines(context)
        #expect(all.count == 1)
        #expect(all.first?.origin == .userSaved)
    }

    @Test
    func repeatedQuickPlanStartsDoNotPolluteTheLibrary() throws {
        let context = try makeContext()
        // Two separate Quick Plan previews, each started (not saved). One
        // workout at a time, so the first is ended before the second starts.
        let r = runner(); r.configure(modelContext: context)
        for _ in 0..<2 {
            let vm = makeViewModel(context)
            vm.startWorkout(restStore: RoutineRestPreferenceStore(), appDefaultRestSeconds: 60, runner: r)
            #expect(r.isRunning)
            r.endSessionEarly()
        }
        let all = routines(context)
        let library = all.filter { $0.origin == .userSaved }
        #expect(all.count == 2)         // both persist for Runner / History
        #expect(library.isEmpty)        // none appear in the routine library
    }

    @Test
    func aRefusedQuickPlanStartSavesNoRoutine() throws {
        let context = try makeContext()
        let r = runner(); r.configure(modelContext: context)
        makeViewModel(context).startWorkout(restStore: RoutineRestPreferenceStore(), appDefaultRestSeconds: 60, runner: r)
        let before = routines(context).count

        makeViewModel(context).startWorkout(restStore: RoutineRestPreferenceStore(), appDefaultRestSeconds: 60, runner: r)

        #expect(r.startRefusedForRunningWorkout)
        #expect(routines(context).count == before)
        r.endSessionEarly()
    }
}

// MARK: - Free Workout domain

@MainActor
struct FreeWorkoutSessionTests {

    private let account = UUID()

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return ModelContext(try ModelContainer(for: schema, configurations: [config]))
    }

    private func all<T: PersistentModel>(_ type: T.Type, _ context: ModelContext) -> [T] {
        (try? context.fetch(FetchDescriptor<T>())) ?? []
    }

    private func start(_ context: ModelContext, scope: WorkoutDataScope = .guest, at date: Date = Date()) throws -> FreeWorkoutSession {
        try #require(FreeWorkoutSession.start(in: context, scope: scope, now: date).session)
    }

    /// A routine workout recorded through the Runner's own write path.
    private func routineWorkout(_ context: ModelContext, exerciseId: String, sets: [(reps: Int, kg: Double)],
                                plannedSets: Int, at date: Date, owner: UUID? = nil) {
        let routine = Routine(name: "胸の日")
        let step = Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: plannedSets, repsTarget: 10,
                        restSeconds: 90, exerciseId: exerciseId)
        let session = Session(routineId: routine.id, dayDate: date, startedAt: date, endedAt: date, status: .completed,
                              ownerAccountID: owner)
        context.insert(routine); context.insert(step); context.insert(session)
        for (index, set) in sets.enumerated() {
            StepResultWriter.record(in: context, sessionId: session.id, ownerAccountID: owner, step: step,
                                    setIndex: index, done: true, actualReps: set.reps, weightKg: set.kg)
        }
    }

    // MARK: creation / ownership

    @Test func startsAnEmptyActiveWorkoutOnAHiddenFreeWorkoutRoutine() throws {
        let context = try makeContext()
        let free = try start(context)
        #expect(free.routine.origin == .freeWorkout)
        #expect(free.routine.name == "フリーワークアウト")
        #expect(free.session.routineId == free.routine.id)
        #expect(free.session.status == .inProgress)
        #expect(free.session.endedAt == nil)
        #expect(free.steps.isEmpty)
        #expect(free.isActive)
        #expect(all(Session.self, context).count == 1)
    }

    @Test func ownerFollowsTheRunnerRuleAndAnUnknownScopeStartsNothing() throws {
        let context = try makeContext()
        #expect(try start(context, scope: .guest).session.ownerAccountID == nil)
        #expect(try start(context, scope: .account(account)).session.ownerAccountID == account)
        #expect(FreeWorkoutSession.start(in: context, scope: .undetermined).session == nil)
        #expect(all(Session.self, context).count == 2)
        #expect(all(Routine.self, context).count == 2)
    }

    @Test func resultsTakeTheSessionOwner() throws {
        let context = try makeContext()
        let free = try start(context, scope: .account(account))
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        #expect(free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)?.ownerAccountID == account)
    }

    @Test func resumeOnlyAttachesToThisScopesFreeWorkouts() throws {
        let context = try makeContext()
        let free = try start(context, scope: .account(account))
        #expect(FreeWorkoutSession.resume(free.session, in: context, scope: .account(account)) != nil)
        #expect(FreeWorkoutSession.resume(free.session, in: context, scope: .guest) == nil)
        let routine = Routine(name: "通常")
        let session = Session(routineId: routine.id, dayDate: Date())
        context.insert(routine); context.insert(session)
        #expect(FreeWorkoutSession.resume(session, in: context, scope: .guest) == nil)
    }

    // MARK: exercises

    @Test func addingExercisesAppendsStepsAndAllowsDuplicates() throws {
        let context = try makeContext()
        let free = try start(context)
        let bench = try #require(ExerciseLibrary.all.first)
        let a = try #require(free.addExercise(bench))
        let b = try #require(free.addExercise(bench))
        #expect(a.id != b.id)
        #expect(free.steps.map(\.order) == [0, 1])
        #expect(a.exerciseId == bench.id.rawValue && a.title == bench.displayName)
        #expect(a.routineId == free.routine.id && a.sets == 1)
    }

    @Test func anUnrecordedExerciseCanBeRemovedButARecordedOneCannot() throws {
        let context = try makeContext()
        let free = try start(context)
        let a = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let b = try #require(free.addExercise(exerciseId: "incline_chest_press", title: "インクライン"))
        let c = try #require(free.addExercise(exerciseId: "pec_deck_fly", title: "フライ"))
        free.skipSet(at: 0, of: c)

        #expect(free.removeExercise(b))
        #expect(free.steps.map(\.id) == [a.id, c.id])
        #expect(free.steps.map(\.order) == [0, 1])

        #expect(!free.canRemoveExercise(c))
        #expect(!free.removeExercise(c))   // guarded in the domain, not only the UI
        #expect(free.steps.count == 2)
    }

    @Test func reorderingOnlyChangesStepOrder() throws {
        let context = try makeContext()
        let free = try start(context)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let incline = try #require(free.addExercise(exerciseId: "incline_chest_press", title: "インクライン"))
        let fly = try #require(free.addExercise(exerciseId: "pec_deck_fly", title: "フライ"))
        let result = try #require(free.completeSet(at: 0, of: incline, reps: 10, weightKg: 30))

        #expect(free.moveExercise(from: 2, to: 1))
        #expect(free.steps.map(\.id) == [bench.id, fly.id, incline.id])
        #expect(result.stepId == incline.id)
        #expect(result.exerciseIdAtExecution == "incline_chest_press")
        #expect(result.exerciseTitleAtExecution == "インクライン")
    }

    // MARK: sets

    @Test func plannedSetsFollowTheLiveSetListUpAndDown() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        free.completeSet(at: 1, of: step, reps: 9, weightKg: 80)
        #expect(free.results(for: step).map(\.plannedSetsAtExecution) == [3, 3])

        #expect(free.addSet(to: step))
        #expect(step.sets == 4)
        #expect(free.results(for: step).map(\.plannedSetsAtExecution) == [4, 4])

        #expect(free.removeSet(at: 3, from: step))   // an unrecorded row
        #expect(free.removeSet(at: 2, from: step))
        #expect(step.sets == 2)
        #expect(free.results(for: step).map(\.plannedSetsAtExecution) == [2, 2])
    }

    @Test func removingARecordedSetShiftsLaterSetsDownAndTouchesNothingElse() throws {
        let context = try makeContext()
        let free = try start(context)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        let other = try #require(free.addExercise(exerciseId: "pec_deck_fly", title: "フライ", initialSets: 2))
        free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80)
        free.completeSet(at: 1, of: bench, reps: 9, weightKg: 80)
        free.completeSet(at: 2, of: bench, reps: 8, weightKg: 75)
        free.completeSet(at: 1, of: other, reps: 12, weightKg: 20)

        #expect(free.removeSet(at: 1, from: bench))
        let remaining = free.results(for: bench)
        #expect(remaining.map(\.setIndex) == [0, 1])          // dense: History labels by setIndex + 1
        #expect(remaining.map(\.actualReps) == [10, 8])
        #expect(remaining.map(\.plannedSetsAtExecution) == [2, 2])
        #expect(free.results(for: other).map(\.setIndex) == [1])
        #expect(free.results(for: other).map(\.plannedSetsAtExecution) == [2])
    }

    @Test func theLastRowIsClearedNotRemovedAndOutOfRangeIsRefused() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        #expect(free.removeSet(at: 0, from: step))
        #expect(step.sets == 1)
        #expect(free.results(for: step).isEmpty)
        #expect(free.completeSet(at: 1, of: step, reps: 10, weightKg: 80) == nil)
        #expect(!free.removeSet(at: 5, from: step))
    }

    // MARK: snapshots

    @Test func overwritingASetKeepsOneConsistentSnapshot() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        // A later live edit must not reach results already written.
        step.title = "別名"
        step.exerciseId = "other"
        free.completeSet(at: 1, of: step, reps: 9, weightKg: 80)
        free.completeSet(at: 0, of: step, reps: 8, weightKg: 82.5)   // Back / overwrite

        let results = free.results(for: step)
        #expect(results.count == 2)
        #expect(Set(results.map(\.exerciseIdAtExecution)) == ["bench_press"])
        #expect(Set(results.map(\.exerciseTitleAtExecution)) == ["ベンチプレス"])
        #expect(results.map(\.actualReps) == [8, 9])
        #expect(results.map(\.weightKg) == [82.5, 80])
        #expect(HistoricalExerciseIdentity.resolve(results: results, step: step).source == .snapshot)
    }

    // MARK: finish / discard

    @Test func finishSavesPerformedWorkTrimsUnloggedRowsAndDropsEmptyExercises() throws {
        let context = try makeContext()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let free = try self.start(context, at: start)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 4))
        let empty = try #require(free.addExercise(exerciseId: "pec_deck_fly", title: "フライ", initialSets: 3))
        let incline = try #require(free.addExercise(exerciseId: "incline_chest_press", title: "インクライン", initialSets: 3))
        free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80)
        free.completeSet(at: 2, of: bench, reps: 9, weightKg: 80)    // row 1 and 3 never logged
        free.skipSet(at: 0, of: incline)
        free.completeSet(at: 1, of: incline, reps: 10, weightKg: 30)

        #expect(free.finish(now: start.addingTimeInterval(3600)) == .saved)
        #expect(free.session.status == .completed)
        #expect(free.session.totalSeconds == 3600)
        #expect(free.session.endedAt == start.addingTimeInterval(3600))
        #expect(free.steps.map(\.id) == [bench.id, incline.id])
        #expect(free.steps.map(\.order) == [0, 1])
        #expect(!all(Step.self, context).contains { $0.id == empty.id })
        #expect(bench.sets == 2)
        #expect(free.results(for: bench).map(\.setIndex) == [0, 1])
        #expect(free.results(for: bench).map(\.plannedSetsAtExecution) == [2, 2])
        // A skip is logged, so it stays planned-but-not-done — the record is
        // honestly incomplete rather than a false full one.
        #expect(free.results(for: incline).map(\.plannedSetsAtExecution) == [2, 2])
        #expect(all(Routine.self, context).contains { $0.id == free.routine.id })
        #expect(!free.isActive)
        #expect(free.addExercise(exerciseId: "x", title: "x") == nil)
        #expect(free.finish() == .notActive)
    }

    @Test func anEmptyOrSkipOnlyWorkoutIsDiscardedEntirely() throws {
        for skipOnly in [false, true] {
            let context = try makeContext()
            let free = try start(context)
            let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
            if skipOnly { free.skipSet(at: 0, of: step) }
            #expect(free.finish() == .discarded)
            #expect(all(Session.self, context).isEmpty)
            #expect(all(Routine.self, context).isEmpty)
            #expect(all(Step.self, context).isEmpty)
            #expect(all(StepResult.self, context).isEmpty)
        }
    }

    @Test func discardRemovesOnlyThisWorkout() throws {
        let context = try makeContext()
        routineWorkout(context, exerciseId: "bench_press", sets: [(10, 80)], plannedSets: 1, at: Date())
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        #expect(free.discard())
        #expect(all(Session.self, context).count == 1)
        #expect(all(Routine.self, context).map(\.origin) == [.userSaved])
        #expect(all(StepResult.self, context).count == 1)
        #expect(!free.discard())
    }

    // MARK: previous performance / progression

    @Test func aFreeWorkoutIsTheRoutinesPreviousPerformanceAndViceVersa() throws {
        let context = try makeContext()
        let day1 = Date(timeIntervalSince1970: 1_000_000)
        let free = try start(context, at: day1)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80)
        free.finish(now: day1.addingTimeInterval(1800))

        let previous = try #require(PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 1,
            steps: all(Step.self, context), sessions: all(Session.self, context), results: all(StepResult.self, context)))
        #expect(previous.sets.map(\.reps) == [10])
        #expect(previous.sets.map(\.weightKg) == [80])

        // Routine → a later Free Workout.
        routineWorkout(context, exerciseId: "bench_press", sets: [(8, 85), (8, 85)], plannedSets: 2,
                       at: day1.addingTimeInterval(86_400))
        let next = try start(context, at: day1.addingTimeInterval(2 * 86_400))
        let step = try #require(next.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        step.sets = 2
        let fromRoutine = try #require(next.previousPerformance(for: step))
        #expect(fromRoutine.sets.map(\.weightKg) == [85, 85])
        #expect(next.initialEntry(forSetAt: 0, of: step) == (8, 85))
    }

    // MARK: history scope = the session's own owner

    private func mixedOwnerHistory(_ context: ModelContext, accountB: UUID) {
        let day = Date(timeIntervalSince1970: 500_000)
        routineWorkout(context, exerciseId: "bench_press", sets: [(10, 60)], plannedSets: 1, at: day)
        routineWorkout(context, exerciseId: "bench_press", sets: [(10, 100)], plannedSets: 1,
                       at: day.addingTimeInterval(60), owner: account)
        routineWorkout(context, exerciseId: "bench_press", sets: [(10, 120)], plannedSets: 1,
                       at: day.addingTimeInterval(120), owner: accountB)
    }

    @Test func aGuestFreeWorkoutReadsOnlyGuestHistory() throws {
        let context = try makeContext()
        mixedOwnerHistory(context, accountB: UUID())
        let free = try start(context, scope: .guest)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        #expect(free.previousPerformance(for: step)?.sets.map(\.weightKg) == [60])
        #expect(free.initialEntry(forSetAt: 0, of: step) == (10, 60))
    }

    @Test func anAccountFreeWorkoutReadsOnlyItsOwnersHistory() throws {
        let context = try makeContext()
        mixedOwnerHistory(context, accountB: UUID())
        let free = try start(context, scope: .account(account))
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        #expect(free.previousPerformance(for: step)?.sets.map(\.weightKg) == [100])
        #expect(free.initialEntry(forSetAt: 0, of: step) == (10, 100))
    }

    /// The scope comes from the session, so a later change of the current
    /// account (here: re-attaching the handle while the app is a guest is
    /// refused, and the original handle keeps reading account A).
    @Test func theHistoryScopeIsFixedByTheSessionOwnerNotTheCurrentAccount() throws {
        let context = try makeContext()
        mixedOwnerHistory(context, accountB: UUID())
        let free = try start(context, scope: .account(account))
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        #expect(FreeWorkoutSession.resume(free.session, in: context, scope: .guest) == nil)
        let reattached = try #require(FreeWorkoutSession.resume(free.session, in: context, scope: .account(account)))
        #expect(reattached.previousPerformance(for: step)?.sets.map(\.weightKg) == [100])
        #expect(free.previousPerformance(for: step)?.sets.map(\.weightKg) == [100])
    }

    @Test func noOwnHistoryNeverFallsBackToAnotherOwner() throws {
        let context = try makeContext()
        routineWorkout(context, exerciseId: "bench_press", sets: [(10, 60)], plannedSets: 1, at: Date())   // guest
        let free = try start(context, scope: .account(account))
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        #expect(free.previousPerformance(for: step) == nil)
        #expect(free.initialEntry(forSetAt: 0, of: step) == (FreeWorkoutSession.defaultRepsTarget, nil))
    }

    // MARK: blank rows vs skips (P2-1)

    @Test func blankRowsAreDraftsNotPlannedSets() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 4))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        free.completeSet(at: 1, of: step, reps: 10, weightKg: 80)
        #expect(free.finish() == .saved)
        #expect(free.results(for: step).count == 2)
        #expect(free.results(for: step).map(\.plannedSetsAtExecution) == [2, 2])
        #expect(step.sets == 2)
    }

    @Test func aSkipIsAPlannedSetThatWasNotPerformed() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        free.completeSet(at: 1, of: step, reps: 10, weightKg: 80)
        free.skipSet(at: 2, of: step)
        #expect(free.finish() == .saved)
        #expect(free.results(for: step).count == 3)
        #expect(free.results(for: step).map(\.plannedSetsAtExecution) == [3, 3, 3])
        let previous = try #require(PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
            steps: all(Step.self, context), sessions: all(Session.self, context), results: all(StepResult.self, context)))
        #expect(!previous.isComplete(expectedSets: 3))
    }

    @Test func initialEntryPrefersTheSetAboveThenThePreviousWorkout() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        #expect(free.initialEntry(forSetAt: 0, of: step) == (10, nil))
        free.completeSet(at: 0, of: step, reps: 9, weightKg: 77.5)
        #expect(free.initialEntry(forSetAt: 1, of: step) == (9, 77.5))
    }

    /// The case `nil` would get wrong: a set added mid-workout makes four,
    /// and a 3-set routine must still see a 4-set record, not a legacy one
    /// judged by today's count.
    @Test func aGrownFreeWorkoutIsReadAsItsFinalStructure() throws {
        let context = try makeContext()
        let free = try start(context)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        for index in 0..<3 { free.completeSet(at: index, of: bench, reps: 10, weightKg: 80) }
        free.addSet(to: bench)
        free.completeSet(at: 3, of: bench, reps: 10, weightKg: 80)
        _ = free.finish()

        let previous = try #require(PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
            steps: all(Step.self, context), sessions: all(Session.self, context), results: all(StepResult.self, context)))
        #expect(previous.plannedSetCount == 4)
        #expect(!previous.hasInconsistentPlannedSets)
        let suggestion = try #require(ProgressionRule.suggest(
            previous: previous, baselineReps: 10, expectedSets: 3,
            allowsRepProgression: true, allowsWeightProgression: true))
        #expect(suggestion.previousSetCount == 4)
        #expect(suggestion.expectedSetCount == 3)
    }

    @Test func aShrunkOrPartlyLoggedFreeWorkoutNeverUnlocksAProgression() throws {
        let context = try makeContext()
        let free = try start(context)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80)
        free.completeSet(at: 1, of: bench, reps: 10, weightKg: 80)
        free.skipSet(at: 2, of: bench)
        _ = free.finish()

        let previous = try #require(PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 2,
            steps: all(Step.self, context), sessions: all(Session.self, context), results: all(StepResult.self, context)))
        #expect(previous.plannedSetCount == 3)
        #expect(!previous.isComplete(expectedSets: 2))   // nil would have read 2 done == 2 expected as full
        let suggestion = try #require(ProgressionRule.suggest(
            previous: previous, baselineReps: 10, expectedSets: 2,
            allowsRepProgression: true, allowsWeightProgression: true))
        #expect(suggestion.kind != .increaseWeight && suggestion.kind != .increaseReps)
    }

    // MARK: history / progress / library

    @Test func aFinishedFreeWorkoutReachesHistoryAndProgress() throws {
        let context = try makeContext()
        let free = try start(context)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80)
        free.completeSet(at: 1, of: bench, reps: 9, weightKg: 80)
        _ = free.finish()

        let groups = SessionHistoryPresentation.groupedResults(results: free.results(for: bench), steps: free.steps)
        #expect(groups.map(\.title) == ["ベンチプレス"])
        #expect(groups.first?.results.map { $0.setIndex + 1 } == [1, 2])

        let insights = WorkoutProgressQuery.exerciseInsights(
            steps: all(Step.self, context), sessions: all(Session.self, context), results: all(StepResult.self, context))
        #expect(insights.map(\.exerciseId) == ["bench_press"])
        #expect(insights.first?.latestReps == [10, 9])
    }

    @Test func theLibraryHidesFreeWorkoutRoutinesOnly() {
        let saved = Routine(name: "保存", origin: .userSaved)
        let generated = Routine(name: "Quick", origin: .workoutGenerated)
        let free = Routine(name: "フリーワークアウト", origin: .freeWorkout)
        #expect(RoutineLibrary.startable(from: [saved, generated, free]).map(\.id) == [saved.id])
        #expect(!RoutineLibrary.hasStartable([generated, free]))
        #expect(RoutineLibrary.hasStartable([free, saved]))
    }
}

// MARK: - Free Workout recovery

@MainActor
struct FreeWorkoutRecoveryTests {

    private let account = UUID()

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self])
        return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
    }

    private func all<T: PersistentModel>(_ type: T.Type, _ context: ModelContext) -> [T] {
        (try? context.fetch(FetchDescriptor<T>())) ?? []
    }

    private func start(_ context: ModelContext, scope: WorkoutDataScope = .guest, at date: Date = Date()) throws -> FreeWorkoutSession {
        try #require(FreeWorkoutSession.start(in: context, scope: scope, now: date).session)
    }

    /// An in-progress session on a routine of the given origin, as the Runner
    /// or Quick Plan would leave it — or a leftover second Free Workout, which
    /// `start` itself would now refuse to create.
    @discardableResult
    private func leftover(_ context: ModelContext, origin: RoutineOrigin, owner: UUID? = nil, at date: Date) -> Session {
        let routine = Routine(name: "x", origin: origin)
        let session = Session(routineId: routine.id, dayDate: date, startedAt: date, ownerAccountID: owner)
        context.insert(routine); context.insert(session)
        return session
    }

    // MARK: discovery

    @Test func findsOnlyInProgressFreeWorkoutsOfThisScope() throws {
        let context = ModelContext(try makeContainer())
        #expect(FreeWorkoutRecovery.candidates(in: context, scope: .guest).isEmpty)

        leftover(context, origin: .userSaved, at: Date())
        leftover(context, origin: .workoutGenerated, at: Date())
        leftover(context, origin: .freeWorkout, owner: account, at: Date())
        let finished = try start(context)
        let step = try #require(finished.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        finished.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        finished.finish()
        #expect(FreeWorkoutRecovery.candidates(in: context, scope: .guest).isEmpty)
        #expect(!FreeWorkoutRecovery.hasActiveFreeWorkout(in: context, scope: .guest))

        let active = try start(context)
        #expect(FreeWorkoutRecovery.candidates(in: context, scope: .guest).map(\.id) == [active.session.id])
        #expect(FreeWorkoutRecovery.candidates(in: context, scope: .account(account)).count == 1)
        #expect(FreeWorkoutRecovery.candidates(in: context, scope: .undetermined).isEmpty)   // fail closed
    }

    @Test func aSessionWhoseRoutineIsGoneIsNotClaimed() throws {
        let context = ModelContext(try makeContainer())
        context.insert(Session(routineId: UUID(), dayDate: Date()))
        #expect(FreeWorkoutRecovery.candidates(in: context, scope: .guest).isEmpty)
    }

    @Test func severalLeftoversAreAllListedNewestFirstAndNoneDeleted() throws {
        let context = ModelContext(try makeContainer())
        let base = Date(timeIntervalSince1970: 1_000_000)
        let old = leftover(context, origin: .freeWorkout, at: base)
        let newer = leftover(context, origin: .freeWorkout, at: base.addingTimeInterval(86_400))
        let candidates = FreeWorkoutRecovery.candidates(in: context, scope: .guest)
        #expect(candidates.map(\.id) == [newer.id, old.id])
        #expect(FreeWorkoutRecovery.latest(in: context, scope: .guest)?.id == newer.id)
        #expect(candidates.last?.startedAt == base)   // a day-old one is still offered, with its start time
        #expect(all(Session.self, context).count == 2)
    }

    // MARK: start guard

    @Test func aSecondStartInTheSameScopeCreatesNothing() throws {
        let context = ModelContext(try makeContainer())
        let first = try start(context)
        guard case let .activeWorkoutExists(existing) = FreeWorkoutSession.start(in: context, scope: .guest) else {
            Issue.record("expected the existing workout"); return
        }
        #expect(existing.map(\.id) == [first.session.id])
        #expect(all(Session.self, context).count == 1)
        #expect(all(Routine.self, context).count == 1)
        // Another owner is not blocked by it.
        #expect(FreeWorkoutSession.start(in: context, scope: .account(account)).session != nil)
        if case .scopeUndetermined = FreeWorkoutSession.start(in: context, scope: .undetermined) {} else {
            Issue.record("expected scopeUndetermined")
        }
    }

    // MARK: resume

    @Test func resumeRefusesWhatItMustNotReattachTo() throws {
        let context = ModelContext(try makeContainer())
        let free = try start(context, scope: .account(account))
        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .account(account)))
        #expect(FreeWorkoutRecovery.resume(candidate, in: context, scope: .account(account)) != nil)
        #expect(FreeWorkoutRecovery.resume(candidate, in: context, scope: .guest) == nil)

        #expect(FreeWorkoutSession.resume(leftover(context, origin: .userSaved, at: Date()), in: context, scope: .guest) == nil)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        _ = free.finish()
        #expect(FreeWorkoutRecovery.resume(candidate, in: context, scope: .account(account)) == nil)
    }

    @Test func partiallyWrittenDataIsListedNotResumableButDiscardable() throws {
        let context = ModelContext(try makeContainer())
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        context.delete(step)   // a result now points at a step that is gone

        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .guest))
        #expect(!candidate.isResumable)
        #expect(FreeWorkoutRecovery.resume(candidate, in: context, scope: .guest) == nil)
        #expect(FreeWorkoutRecovery.discard(candidate, in: context, scope: .guest))
        #expect(all(Session.self, context).isEmpty)
        #expect(all(Routine.self, context).isEmpty)
        #expect(all(StepResult.self, context).isEmpty)
    }

    // MARK: discard

    @Test func discardRemovesOnlyThatWorkoutAndNeverAFinishedOne() throws {
        let context = ModelContext(try makeContainer())
        let done = try start(context, scope: .account(account))
        let doneStep = try #require(done.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        done.completeSet(at: 0, of: doneStep, reps: 10, weightKg: 80)
        let staleCandidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .account(account)))
        done.finish()
        let runner = leftover(context, origin: .userSaved, at: Date())

        let active = try start(context)
        let step = try #require(active.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        active.completeSet(at: 0, of: step, reps: 8, weightKg: 60)
        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .guest))

        #expect(!FreeWorkoutRecovery.discard(candidate, in: context, scope: .account(account)))   // wrong scope
        #expect(FreeWorkoutRecovery.discard(candidate, in: context, scope: .guest))
        #expect(Set(all(Session.self, context).map(\.id)) == [done.session.id, runner.id])
        #expect(Set(all(Routine.self, context).map(\.origin)) == [.freeWorkout, .userSaved])
        #expect(all(StepResult.self, context).map(\.sessionId) == [done.session.id])
        #expect(all(Step.self, context).map(\.id) == [doneStep.id])

        #expect(!FreeWorkoutRecovery.discard(staleCandidate, in: context, scope: .account(account)))   // finished
        #expect(done.session.status == .completed)
    }

    // MARK: relaunch

    /// Handles dropped, a fresh context on the same store: the workout is
    /// found again, resumed with its data, and stays fully editable.
    @Test func aRelaunchRediscoversResumesAndContinuesTheWorkout() throws {
        let container = try makeContainer()
        let startedAt = Date(timeIntervalSince1970: 1_000_000)
        do {
            let context = ModelContext(container)
            let free = try start(context, at: startedAt)
            let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
            free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
            try context.save()
        }

        let context = ModelContext(container)
        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .guest))
        #expect(candidate.stepCount == 1 && candidate.loggedResultCount == 1 && candidate.isResumable)
        let resumed = try #require(FreeWorkoutRecovery.resume(candidate, in: context, scope: .guest))
        let bench = try #require(resumed.steps.first)
        #expect(resumed.results(for: bench).map(\.weightKg) == [80])
        #expect(resumed.elapsedSeconds(now: startedAt.addingTimeInterval(5400)) == 5400)   // closed time counts

        #expect(resumed.addSet(to: bench))
        resumed.completeSet(at: 1, of: bench, reps: 9, weightKg: 80)
        resumed.completeSet(at: 2, of: bench, reps: 8, weightKg: 80)
        let fly = try #require(resumed.addExercise(exerciseId: "pec_deck_fly", title: "フライ"))
        resumed.completeSet(at: 0, of: fly, reps: 12, weightKg: 20)
        #expect(resumed.finish(now: startedAt.addingTimeInterval(5400)) == .saved)
        #expect(resumed.session.totalSeconds == 5400)
        #expect(resumed.results(for: bench).map(\.plannedSetsAtExecution) == [3, 3, 3])
        #expect(FreeWorkoutRecovery.candidates(in: context, scope: .guest).isEmpty)
    }

    // MARK: stale candidates

    @Test func discardingTheSameCandidateTwiceIsASafeNoOp() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let other = try start(context, scope: .account(account))
        let free = try start(context)
        free.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .guest))

        #expect(FreeWorkoutRecovery.discard(candidate, in: context, scope: .guest))
        try context.save()
        #expect(!FreeWorkoutRecovery.discard(candidate, in: context, scope: .guest))   // second tap
        #expect(FreeWorkoutRecovery.resume(candidate, in: context, scope: .guest) == nil)
        #expect(all(Session.self, context).map(\.id) == [other.session.id])
        #expect(all(Routine.self, context).map(\.id) == [other.routine.id])
    }

    @Test func aStaleCandidateCannotResumeOrDiscardAFinishedWorkout() throws {
        let context = ModelContext(try makeContainer())
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .guest))
        _ = free.finish()
        try context.save()

        #expect(FreeWorkoutRecovery.resume(candidate, in: context, scope: .guest) == nil)
        #expect(!FreeWorkoutRecovery.discard(candidate, in: context, scope: .guest))
        #expect(free.session.status == .completed)
        #expect(all(StepResult.self, context).count == 1)
    }

    @Test func aCandidateTakenUnderOneAccountIsRefusedUnderAnother() throws {
        let context = ModelContext(try makeContainer())
        let free = try start(context, scope: .account(account))
        free.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .account(account)))
        for scope in [WorkoutDataScope.guest, .account(UUID()), .undetermined] {
            #expect(FreeWorkoutRecovery.resume(candidate, in: context, scope: scope) == nil)
            #expect(!FreeWorkoutRecovery.discard(candidate, in: context, scope: scope))
        }
        #expect(free.isActive)
        #expect(free.steps.count == 1)
    }

    @Test func resumeJudgesTheStoreNowNotTheCandidatesSnapshot() throws {
        let context = ModelContext(try makeContainer())
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .guest))
        #expect(candidate.isResumable)
        context.delete(step)   // damaged after the card was built
        #expect(FreeWorkoutRecovery.resume(candidate, in: context, scope: .guest) == nil)
    }

    // MARK: normal drafts survive a relaunch

    private func relaunch(_ container: ModelContainer) throws -> FreeWorkoutSession {
        let context = ModelContext(container)
        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .guest))
        #expect(candidate.isResumable)
        return try #require(FreeWorkoutRecovery.resume(candidate, in: context, scope: .guest))
    }

    @Test func anExerciseWithNothingLoggedResumesAfterARelaunch() throws {
        let container = try makeContainer()
        do {
            let context = ModelContext(container)
            let free = try start(context)
            free.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
            try context.save()
        }
        let resumed = try relaunch(container)
        let bench = try #require(resumed.steps.first)
        #expect(bench.exerciseId == "bench_press")
        #expect(resumed.results(for: bench).isEmpty)
        #expect(resumed.completeSet(at: 0, of: bench, reps: 10, weightKg: 80) != nil)
    }

    @Test func aLoggedExerciseNextToABlankOneResumesAfterARelaunch() throws {
        let container = try makeContainer()
        do {
            let context = ModelContext(container)
            let free = try start(context)
            let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
            free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80)
            free.addExercise(exerciseId: "incline_chest_press", title: "インクライン")
            try context.save()
        }
        let resumed = try relaunch(container)
        let steps = resumed.steps
        #expect(steps.map(\.exerciseId) == ["bench_press", "incline_chest_press"])
        #expect(resumed.results(for: steps[0]).map(\.weightKg) == [80])
        #expect(resumed.results(for: steps[1]).isEmpty)
        #expect(resumed.completeSet(at: 0, of: steps[1], reps: 10, weightKg: 30) != nil)
        #expect(resumed.results(for: steps[1]).map(\.plannedSetsAtExecution) == [1])
    }

    @Test func draftRowsBeyondTheLoggedSetsSurviveARelaunch() throws {
        let container = try makeContainer()
        do {
            let context = ModelContext(container)
            let free = try start(context)
            let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 4))
            free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80)
            free.completeSet(at: 1, of: bench, reps: 9, weightKg: 80)
            try context.save()
        }
        let resumed = try relaunch(container)
        let bench = try #require(resumed.steps.first)
        #expect(bench.sets == 4)                                   // rows 0..<4
        #expect(resumed.results(for: bench).map(\.setIndex) == [0, 1])   // rows 2, 3 are drafts
        #expect(resumed.completeSet(at: 3, of: bench, reps: 8, weightKg: 75) != nil)
    }
}

// MARK: - Free Workout UI state

@MainActor
struct FreeWorkoutViewModelTests {

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
    }

    private func all<T: PersistentModel>(_ type: T.Type, _ context: ModelContext) -> [T] {
        (try? context.fetch(FetchDescriptor<T>())) ?? []
    }

    private func launcher(_ context: ModelContext, scope: WorkoutDataScope = .guest,
                          drafts: FreeWorkoutDraftStore? = nil) -> FreeWorkoutLauncher {
        // A fresh store per test unless one is shared on purpose.
        let launcher = FreeWorkoutLauncher(drafts: drafts ?? FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: scope)
        return launcher
    }

    private func open(_ context: ModelContext) throws -> FreeWorkoutViewModel {
        let launcher = launcher(context)
        launcher.start()
        return try #require(launcher.presented)
    }

    @Test func aFreeWorkoutDoesNotStartOrResumeWhileARoutineWorkoutRuns() throws {
        let context = try ModelContext(makeContainer())
        var routineRunning = true
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore(), routineWorkoutIsRunning: { routineRunning })
        launcher.configure(context: context, scope: .guest)

        launcher.start()
        #expect(launcher.presented == nil)
        #expect(launcher.notice == .routineWorkoutRunning)
        #expect(all(Session.self, context).isEmpty)
        #expect(all(Routine.self, context).isEmpty)

        // Once the routine workout is over, the same launcher starts one; a
        // second routine starting in the meantime keeps it from being resumed.
        routineRunning = false
        launcher.notice = nil
        launcher.start()
        let opened = try #require(launcher.presented)
        launcher.workoutScreenClosed(opened)
        let candidate = try #require(launcher.candidates.first)

        routineRunning = true
        launcher.resume(candidate)
        #expect(launcher.presented == nil)
        #expect(launcher.notice == .routineWorkoutRunning)
        #expect(all(Session.self, context).filter { $0.status == .inProgress }.count == 1)
    }

    private func key(_ model: FreeWorkoutViewModel, card: Int, set: Int) -> FreeWorkoutViewModel.RowKey {
        model.cards[card].rows[set].key
    }

    // MARK: launcher

    @Test func startOpensAWorkoutAndADoubleTapCreatesNothingMore() throws {
        let context = ModelContext(try makeContainer())
        let launcher = launcher(context)
        launcher.start()
        let first = try #require(launcher.presented)
        launcher.start()
        #expect(launcher.presented === first)
        #expect(launcher.candidates.map(\.id) == [first.id])
        #expect(all(Session.self, context).count == 1)
    }

    @Test func anUnknownScopeStartsNothingAndSaysWhy() throws {
        let context = ModelContext(try makeContainer())
        let launcher = launcher(context, scope: .undetermined)
        launcher.start()
        #expect(launcher.presented == nil)
        #expect(launcher.notice == .scopeUndetermined)
        #expect(all(Session.self, context).isEmpty)
    }

    @Test func leavingTheScreenKeepsTheWorkoutForResumeOrDiscard() throws {
        let context = ModelContext(try makeContainer())
        let launcher = launcher(context)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        launcher.workoutScreenClosed(try #require(launcher.presented))
        #expect(launcher.presented == nil)
        let candidate = try #require(launcher.candidates.first)
        #expect(candidate.stepCount == 1)

        launcher.resume(candidate)
        #expect(launcher.presented?.cards.map(\.title) == ["ベンチプレス"])
        launcher.workoutScreenClosed(try #require(launcher.presented))
        launcher.discard(candidate)
        #expect(launcher.candidates.isEmpty)
        #expect(all(Session.self, context).isEmpty)
    }

    // MARK: rows

    @Test func rowsAreTheStepsSetsWithDraftsForUnloggedOnes() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let bench = model.cards[0].id
        for _ in 0..<3 { model.addSet(to: bench) }
        model.setWeight(80, for: key(model, card: 0, set: 0))
        model.complete(key(model, card: 0, set: 0))
        model.complete(key(model, card: 0, set: 1))
        #expect(model.cards[0].rows.map(\.state) == [.done, .done, .draft, .draft])
        #expect(model.cards[0].rows.map(\.number) == [1, 2, 3, 4])
        // Added with ＋ before 80 was typed: it keeps what the row above
        // showed then (#298) — a later edit above never changes it.
        #expect(model.cards[0].rows[2].weightKg == nil)
        #expect(model.selected == key(model, card: 0, set: 2))
    }

    @Test func editingDraftsPersistsNothingUntilCompleteAndSkipIsLogged() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        model.addSet(to: model.cards[0].id)
        let first = key(model, card: 0, set: 0)
        model.setWeight(60, for: first)
        model.adjustWeight(by: 2.5, for: first)
        model.adjustReps(by: -2, for: first)
        model.setWeight(-5, for: first)          // ignored
        #expect(all(StepResult.self, context).isEmpty)
        #expect(model.row(first)?.weightKg == 62.5)
        #expect(model.row(first)?.reps == 8)

        model.complete(first)
        model.skip(key(model, card: 0, set: 1))
        let results = all(StepResult.self, context).sorted { $0.setIndex < $1.setIndex }
        #expect(results.map(\.done) == [true, false])
        #expect(results.first?.weightKg == 62.5)
        #expect(model.cards[0].rows.map(\.state) == [.done, .skipped])
    }

    @Test func editingALoggedSetOverwritesItInPlace() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let first = key(model, card: 0, set: 0)
        model.setWeight(80, for: first)
        model.complete(first)
        let id = try #require(all(StepResult.self, context).first?.id)
        model.adjustWeight(by: -2.5, for: first)
        model.setReps(9, for: first)
        let results = all(StepResult.self, context)
        #expect(results.map(\.id) == [id])
        #expect(results.first?.weightKg == 77.5)
        #expect(results.first?.actualReps == 9)
        #expect(results.first?.exerciseIdAtExecution == "bench_press")
    }

    @Test func setsAndExercisesAreAddedRemovedAndReorderedThroughTheDomain() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        model.addExercise(exerciseId: "incline_chest_press", title: "インクライン")
        model.addExercise(exerciseId: "pec_deck_fly", title: "フライ")
        let bench = model.cards[0].id
        model.addSet(to: bench); model.addSet(to: bench)
        model.complete(key(model, card: 0, set: 0))
        model.complete(key(model, card: 0, set: 2))
        model.removeSet(key(model, card: 0, set: 1))   // a draft between two logged
        #expect(model.cards[0].rows.map(\.state) == [.done, .done])

        #expect(!model.cards[0].canRemove)
        model.removeExercise(bench)
        #expect(model.cards.count == 3)                // refused: it has results
        model.removeExercise(model.cards[1].id)
        #expect(model.cards.map(\.title) == ["ベンチプレス", "フライ"])

        model.moveExercises(fromOffsets: IndexSet(integer: 0), toOffset: 2)   // List onMove: bench to the end
        #expect(model.cards.map(\.title) == ["フライ", "ベンチプレス"])
    }

    @Test func elapsedTimeIsReadFromTheSessionsStart() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        #expect(model.elapsedText(now: model.startedAt.addingTimeInterval(65)) == "01:05")
        #expect(model.elapsedText(now: model.startedAt.addingTimeInterval(3725)) == "1:02:05")
        #expect(model.elapsedText(now: model.startedAt.addingTimeInterval(-30)) == "00:00")
    }

    // MARK: finish

    @Test func aBenchWorkoutIsSavedAndReachesProgress() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let bench = model.cards[0].id
        model.addSet(to: bench); model.addSet(to: bench)
        for (index, set) in [(80.0, 10), (80.0, 9), (75.0, 10)].enumerated() {
            let row = key(model, card: 0, set: index)
            model.setWeight(set.0, for: row)
            model.setReps(set.1, for: row)
            model.complete(row)
        }
        model.finish()
        #expect(model.finishOutcome == .saved)
        #expect(model.completion?.completedSetCount == 3)
        #expect(model.completion?.completedExerciseCount == 1)
        #expect(all(Session.self, context).first?.status == .completed)
        let results = all(StepResult.self, context).sorted { $0.setIndex < $1.setIndex }
        #expect(results.map(\.weightKg) == [80, 80, 75])
        #expect(results.map(\.actualReps) == [10, 9, 10])
        let insights = WorkoutProgressQuery.exerciseInsights(
            steps: all(Step.self, context), sessions: all(Session.self, context), results: results)
        #expect(insights.first?.latestReps == [10, 9, 10])
    }

    @Test func finishingWithNothingPerformedSavesNothing() throws {
        let context = ModelContext(try makeContainer())
        let launcher = launcher(context)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        model.skip(key(model, card: 0, set: 0))
        model.finish()
        #expect(model.finishOutcome == .discarded)
        #expect(model.completion == nil)
        launcher.workoutScreenClosed(try #require(launcher.presented))
        #expect(launcher.notice == .nothingSaved)
        #expect(all(Session.self, context).isEmpty)
    }

    // MARK: recovery

    @Test func aRelaunchedAppResumesTheWorkoutWithItsRows() throws {
        let container = try makeContainer()
        do {
            let model = try open(ModelContext(container))
            model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
            for _ in 0..<3 { model.addSet(to: model.cards[0].id) }
            model.setWeight(80, for: key(model, card: 0, set: 0))
            model.complete(key(model, card: 0, set: 0))
            model.complete(key(model, card: 0, set: 1))
        }
        let context = ModelContext(container)
        let launcher = launcher(context)
        let candidate = try #require(launcher.candidates.first)
        launcher.resume(candidate)
        let model = try #require(launcher.presented)
        #expect(model.cards[0].rows.map(\.state) == [.done, .done, .draft, .draft])
        model.complete(key(model, card: 0, set: 2))
        model.finish()
        #expect(model.completion?.completedSetCount == 3)
        #expect(all(StepResult.self, context).count == 3)
    }

    // MARK: drafts across close / resume (same process)

    /// Opens a workout through a launcher sharing `store`, and a way to close
    /// and resume it as the card does.
    @MainActor
    private struct Flow {
        let launcher: FreeWorkoutLauncher
        var model: FreeWorkoutViewModel { launcher.presented! }
        func closeAndResume() throws {
            launcher.workoutScreenClosed(try #require(launcher.presented))
            let candidate = try #require(launcher.candidates.first)
            launcher.resume(candidate)
        }
    }

    private func flow(_ context: ModelContext, _ store: FreeWorkoutDraftStore) throws -> Flow {
        let launcher = launcher(context, drafts: store)
        launcher.start()
        _ = try #require(launcher.presented)
        return Flow(launcher: launcher)
    }

    @Test func typedDraftsSurviveCloseAndResume() throws {
        let context = ModelContext(try makeContainer())
        let flow = try flow(context, FreeWorkoutDraftStore())
        flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        flow.model.addSet(to: flow.model.cards[0].id)
        let first = key(flow.model, card: 0, set: 0), second = key(flow.model, card: 0, set: 1)
        flow.model.setWeight(70, for: first); flow.model.setReps(10, for: first)
        flow.model.setWeight(65, for: second); flow.model.setReps(12, for: second)

        try flow.closeAndResume()
        #expect(flow.model.row(first)?.weightKg == 70 && flow.model.row(first)?.reps == 10)
        #expect(flow.model.row(second)?.weightKg == 65 && flow.model.row(second)?.reps == 12)
        #expect(all(StepResult.self, context).isEmpty)   // still drafts, never persisted
    }

    @Test func aLoggedSetAndADraftBesideItBothComeBack() throws {
        let context = ModelContext(try makeContainer())
        let flow = try flow(context, FreeWorkoutDraftStore())
        flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        flow.model.addSet(to: flow.model.cards[0].id)
        let first = key(flow.model, card: 0, set: 0), second = key(flow.model, card: 0, set: 1)
        flow.model.setWeight(80, for: first); flow.model.complete(first)
        flow.model.setWeight(70, for: second); flow.model.setReps(10, for: second)

        try flow.closeAndResume()
        #expect(flow.model.row(first)?.state == .done && flow.model.row(first)?.weightKg == 80)
        #expect(flow.model.row(second)?.state == .draft && flow.model.row(second)?.weightKg == 70)
    }

    @Test func aCompletedDraftLeavesNoStaleValueBehind() throws {
        let context = ModelContext(try makeContainer())
        let store = FreeWorkoutDraftStore()
        let flow = try flow(context, store)
        flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let first = key(flow.model, card: 0, set: 0)
        flow.model.setWeight(70, for: first); flow.model.setReps(10, for: first)
        flow.model.complete(first)
        #expect(store.drafts(for: flow.model.id)[first] == nil)
        // Re-record it lighter, then reopen: the persisted value wins.
        flow.model.setWeight(67.5, for: first)
        try flow.closeAndResume()
        #expect(flow.model.row(first)?.state == .done)
        #expect(flow.model.row(first)?.weightKg == 67.5)
        #expect(all(StepResult.self, context).map(\.weightKg) == [67.5])
    }

    @Test func draftsFollowTheirRowThroughAReindexAndTheirExerciseThroughAReorder() throws {
        let context = ModelContext(try makeContainer())
        let flow = try flow(context, FreeWorkoutDraftStore())
        flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        flow.model.addExercise(exerciseId: "pec_deck_fly", title: "フライ")
        let bench = flow.model.cards[0].id, fly = flow.model.cards[1].id
        flow.model.addSet(to: bench); flow.model.addSet(to: bench)
        flow.model.complete(key(flow.model, card: 0, set: 0))
        flow.model.setWeight(70, for: key(flow.model, card: 0, set: 1)); flow.model.setReps(10, for: key(flow.model, card: 0, set: 1))
        flow.model.setWeight(65, for: key(flow.model, card: 0, set: 2)); flow.model.setReps(12, for: key(flow.model, card: 0, set: 2))
        flow.model.setWeight(20, for: key(flow.model, card: 1, set: 0))

        flow.model.removeSet(key(flow.model, card: 0, set: 0))     // the logged set
        flow.model.moveExercises(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        try flow.closeAndResume()

        #expect(flow.model.cards.map(\.id) == [fly, bench])
        let benchRows = try #require(flow.model.cards.first { $0.id == bench }).rows
        #expect(benchRows.map(\.weightKg) == [70, 65])
        #expect(benchRows.map(\.reps) == [10, 12])
        #expect(flow.model.cards.first { $0.id == fly }?.rows.first?.weightKg == 20)
    }

    @Test func removingAnExerciseDropsOnlyItsDrafts() throws {
        let context = ModelContext(try makeContainer())
        let store = FreeWorkoutDraftStore()
        let flow = try flow(context, store)
        flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        flow.model.addExercise(exerciseId: "pec_deck_fly", title: "フライ")
        let bench = flow.model.cards[0].id, fly = flow.model.cards[1].id
        flow.model.setWeight(70, for: key(flow.model, card: 0, set: 0))
        flow.model.setWeight(20, for: key(flow.model, card: 1, set: 0))
        flow.model.removeExercise(bench)
        let remaining = store.drafts(for: flow.model.id)
        #expect(remaining.keys.allSatisfy { $0.stepId == fly })
        #expect(remaining[FreeWorkoutViewModel.RowKey(stepId: fly, setIndex: 0)]?.weightKg == 20)
    }

    @Test func finishingOrDiscardingClearsThatWorkoutsDrafts() throws {
        for ending in ["finish", "discardInScreen", "discardFromCard", "emptyFinish"] {
            let context = ModelContext(try makeContainer())
            let store = FreeWorkoutDraftStore()
            let flow = try flow(context, store)
            let id = flow.model.id
            flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
            flow.model.addSet(to: flow.model.cards[0].id)
            if ending != "emptyFinish" { flow.model.complete(key(flow.model, card: 0, set: 0)) }
            flow.model.setWeight(70, for: key(flow.model, card: 0, set: 1))
            #expect(store.sessionIds.contains(id))

            switch ending {
            case "finish", "emptyFinish": flow.model.finish()
            case "discardInScreen": flow.model.discard()
            default:
                flow.launcher.workoutScreenClosed(try #require(flow.launcher.presented))
                flow.launcher.discard(try #require(flow.launcher.candidates.first))
            }
            #expect(!store.sessionIds.contains(id), "\(ending)")
        }
    }

    @Test func draftsOfSeparateWorkoutsNeverMix() throws {
        let store = FreeWorkoutDraftStore()
        let guestContext = ModelContext(try makeContainer())
        let guest = try flow(guestContext, store)
        guest.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        guest.model.setWeight(60, for: key(guest.model, card: 0, set: 0))

        let other = launcher(guestContext, scope: .account(UUID()), drafts: store)
        other.start()
        let account = try #require(other.presented)
        account.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        account.setWeight(100, for: key(account, card: 0, set: 0))

        #expect(store.drafts(for: guest.model.id).values.map(\.weightKg) == [60])
        #expect(store.drafts(for: account.id).values.map(\.weightKg) == [100])
        #expect(guest.model.row(key(guest.model, card: 0, set: 0))?.weightKg == 60)
    }

    @Test func draftsOfAWorkoutGoneElsewhereAreDroppedOnRefresh() throws {
        let context = ModelContext(try makeContainer())
        let store = FreeWorkoutDraftStore()
        let flow = try flow(context, store)
        let id = flow.model.id
        flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        flow.model.setWeight(70, for: key(flow.model, card: 0, set: 0))
        flow.launcher.workoutScreenClosed(try #require(flow.launcher.presented))
        // Discarded through another card (another launcher on the same store).
        let elsewhere = launcher(context, drafts: FreeWorkoutDraftStore())
        _ = FreeWorkoutRecovery.discard(try #require(elsewhere.candidates.first), in: context, scope: .guest)
        flow.launcher.refresh()
        #expect(!store.sessionIds.contains(id))
    }

    /// A relaunch has no store left: rows and logged sets come back from
    /// SwiftData, typed values go back to their defaults — by design.
    @Test func aRelaunchKeepsRowsButNotTypedValues() throws {
        let container = try makeContainer()
        do {
            let flow = try flow(ModelContext(container), FreeWorkoutDraftStore())
            flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
            flow.model.addSet(to: flow.model.cards[0].id)
            flow.model.setWeight(70, for: key(flow.model, card: 0, set: 1))
        }
        let context = ModelContext(container)
        let relaunched = launcher(context, drafts: FreeWorkoutDraftStore())
        relaunched.resume(try #require(relaunched.candidates.first))
        let model = try #require(relaunched.presented)
        #expect(model.cards[0].rows.count == 2)
        #expect(model.cards[0].rows[1].weightKg == nil)
    }
    // MARK: History resume
    //
    // History only knows a session id from a list it drew earlier; the
    // launcher re-checks it against the store and scope at tap time.

    @Test func historyResumesTheSameInProgressFreeWorkout() throws {
        let context = ModelContext(try makeContainer())
        let started = launcher(context)
        started.start()
        let id = try #require(started.presented).id
        started.workoutScreenClosed(try #require(started.presented))

        let history = launcher(context)
        #expect(history.resume(sessionId: id))
        #expect(history.presented?.id == id)
        #expect(all(Session.self, context).count == 1)   // reopened, not restarted
    }

    @Test func historyDoesNotResumeACompletedFreeWorkout() throws {
        let context = ModelContext(try makeContainer())
        let flow = try flow(context, FreeWorkoutDraftStore())
        let id = flow.model.id
        flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        flow.model.complete(key(flow.model, card: 0, set: 0))
        flow.model.finish()
        flow.launcher.workoutScreenClosed(try #require(flow.launcher.presented))
        #expect(all(Session.self, context).first?.status == .completed)

        let history = launcher(context)
        #expect(!history.resume(sessionId: id))
        #expect(history.presented == nil)
        #expect(all(Session.self, context).first?.status == .completed)
    }

    @Test func historyDoesNotTreatARoutineInProgressAsAFreeWorkout() throws {
        let context = ModelContext(try makeContainer())
        let routine = Routine(name: "胸の日")
        let session = Session(routineId: routine.id, dayDate: Date())
        context.insert(routine); context.insert(session)
        try context.save()

        let history = launcher(context)
        #expect(!history.resume(sessionId: session.id))
        #expect(history.presented == nil)
        #expect(session.status == .inProgress)
    }

    @Test func historyRefusesAWorkoutFinishedOrDiscardedAfterTheListWasDrawn() throws {
        for discards in [false, true] {
            let context = ModelContext(try makeContainer())
            let history = launcher(context)
            let flow = try flow(context, FreeWorkoutDraftStore())
            let id = flow.model.id
            flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
            history.refresh()   // the row is drawn while it is in progress
            #expect(history.candidates.map(\.id) == [id])

            if discards {
                flow.model.discard()
            } else {
                flow.model.complete(key(flow.model, card: 0, set: 0))
                flow.model.finish()
            }
            flow.launcher.workoutScreenClosed(try #require(flow.launcher.presented))

            #expect(!history.resume(sessionId: id))
            #expect(history.presented == nil)
        }
    }

    @Test func historyNeverResumesAnotherOwnersWorkout() throws {
        let context = ModelContext(try makeContainer())
        let accountA = UUID()
        let started = launcher(context, scope: .account(accountA))
        started.start()
        let id = try #require(started.presented).id
        started.workoutScreenClosed(try #require(started.presented))

        for scope in [WorkoutDataScope.account(UUID()), .guest, .undetermined] {
            let history = launcher(context, scope: .account(accountA))
            history.configure(context: context, scope: scope)   // the scope changed under the list
            #expect(!history.resume(sessionId: id))
            #expect(history.presented == nil)
        }
        let session = try #require(all(Session.self, context).first)
        #expect(session.status == .inProgress && session.ownerAccountID == accountA)
    }

    @Test func historyResumeKeepsTheDraftsTypedBeforeClosing() throws {
        let context = ModelContext(try makeContainer())
        let store = FreeWorkoutDraftStore()
        let flow = try flow(context, store)
        let id = flow.model.id
        flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let row = key(flow.model, card: 0, set: 0)
        flow.model.setWeight(72.5, for: row); flow.model.setReps(8, for: row)
        flow.launcher.workoutScreenClosed(try #require(flow.launcher.presented))

        // History has its own launcher, but the same process-wide store.
        let history = launcher(context, drafts: store)
        #expect(history.resume(sessionId: id))
        let model = try #require(history.presented)
        #expect(model.row(row)?.weightKg == 72.5 && model.row(row)?.reps == 8)
    }

    @Test func historyResumesAfterARelaunchFromTheStoreAlone() throws {
        let container = try makeContainer()
        let id: UUID
        do {
            let flow = try flow(ModelContext(container), FreeWorkoutDraftStore())
            id = flow.model.id
            flow.model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
            flow.model.addSet(to: flow.model.cards[0].id)
            let first = key(flow.model, card: 0, set: 0)
            flow.model.setWeight(80, for: first); flow.model.setReps(5, for: first)
            flow.model.complete(first)
            flow.model.setWeight(70, for: key(flow.model, card: 0, set: 1))
        }
        let context = ModelContext(container)
        let history = launcher(context, drafts: FreeWorkoutDraftStore())
        #expect(history.resume(sessionId: id))
        let model = try #require(history.presented)
        #expect(model.cards[0].rows.count == 2)
        #expect(model.cards[0].rows[0].weightKg == 80 && model.cards[0].rows[0].reps == 5)
        // The typed 70 does not outlive the process; the row falls back to
        // its default, which follows the set logged above it.
        #expect(model.cards[0].rows[1].weightKg != 70)
    }

    // MARK: Summary metrics

    /// What History detail computes for a session: the same calculation over
    /// what the store holds.
    private func historySummary(_ context: ModelContext) throws -> WorkoutCompletionSummary {
        let session = try #require(all(Session.self, context).first)
        let steps = all(Step.self, context).filter { $0.routineId == session.routineId }
        let results = all(StepResult.self, context).filter { $0.sessionId == session.id }
        return WorkoutCompletionSummary.make(sessionId: session.id, duration: TimeInterval(session.totalSeconds),
                                             results: results, steps: steps,
                                             bodyWeightKg: WorkoutCalorieEstimator.bodyWeightKg(for: session, modelContext: context))
    }

    private func logBench(_ model: FreeWorkoutViewModel, _ sets: [(Double, Int)]) {
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let card = model.cards.count - 1
        for _ in 1..<sets.count { model.addSet(to: model.cards[card].id) }
        for (index, set) in sets.enumerated() {
            let row = key(model, card: card, set: index)
            model.setWeight(set.0, for: row); model.setReps(set.1, for: row)
            model.complete(row)
        }
    }

    @Test func finishingShowsTheTotalsHistoryShowsToo() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        logBench(model, [(80, 10), (80, 9), (75, 10)])
        model.finish(now: model.startedAt.addingTimeInterval(1_832))

        let summary = try #require(model.completion)
        #expect(summary.duration == 1_832)
        #expect(summary.completedExerciseCount == 1)
        #expect(summary.completedSetCount == 3)
        #expect(summary.totalReps == 29)
        #expect(summary.totalVolumeKg == 2270)
        #expect(try historySummary(context) == summary)
    }

    @Test func finishingEstimatesCaloriesFromTheOwnersWeightAsHistoryDoes() throws {
        let context = ModelContext(try makeContainer())
        context.insert(DayLog(date: DateUtils.startOfDay(Date().addingTimeInterval(-86_400)), weightKg: 80))
        let model = try open(context)
        logBench(model, [(80, 10)])
        model.finish(now: model.startedAt.addingTimeInterval(1_832))

        let summary = try #require(model.completion)
        // Same weight and duration as a Runner workout → the same kcal,
        // whatever the exercises: 3.5 × 3.5 × 80 / 200 × 1832/60 ≈ 149.6
        #expect(summary.estimatedCalories == 150)
        #expect(summary.estimatedCalories == WorkoutCalorieEstimator.estimatedCalories(bodyWeightKg: 80, duration: 1_832))
        #expect(try historySummary(context) == summary)
    }

    @Test func finishingWithoutAWeighInShowsNoCalories() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        model.setDuration(DurationEntry(minutes: "10"), for: key(model, card: 0, set: 0))
        model.complete(key(model, card: 0, set: 0))
        model.finish(now: model.startedAt.addingTimeInterval(600))
        #expect(try #require(model.completion).estimatedCalories == nil)
    }

    @Test func aTimedOnlyWorkoutStillGetsTheWorkoutLevelEstimate() throws {
        let context = ModelContext(try makeContainer())
        context.insert(DayLog(date: DateUtils.startOfDay(Date().addingTimeInterval(-86_400)), weightKg: 80))
        let model = try open(context)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        model.setDuration(DurationEntry(minutes: "10"), for: key(model, card: 0, set: 0))
        model.complete(key(model, card: 0, set: 0))
        model.finish(now: model.startedAt.addingTimeInterval(600))
        let summary = try #require(model.completion)
        #expect(summary.totalVolumeKg == 0)
        // No running MET for a treadmill: the same 3.5 as any workout.
        #expect(summary.estimatedCalories == WorkoutCalorieEstimator.estimatedCalories(bodyWeightKg: 80, duration: 600))
    }

    @Test func aTimedExerciseRecordsNoRepsYetStillCountsAsPerformed() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        let card = try #require(model.cards.first)
        #expect(card.tracksReps == false)
        #expect(card.acceptsWeight == false)
        model.setReps(12, for: key(model, card: 0, set: 0))   // ignored for a timed set
        model.setDuration(DurationEntry(minutes: "10"), for: key(model, card: 0, set: 0))
        model.complete(key(model, card: 0, set: 0))

        let result = try #require(all(StepResult.self, context).first)
        #expect(result.done)
        #expect(result.actualReps == nil)
        model.finish(now: model.startedAt.addingTimeInterval(600))
        #expect(model.finishOutcome == .saved)
        let summary = try #require(model.completion)
        #expect(summary.completedSetCount == 1)
        #expect(summary.totalReps == 0)
        #expect(summary.totalVolumeKg == 0)
    }

    /// Logs one done treadmill set with no duration in a finished Free
    /// Workout — a record from before durations were entered, written through
    /// the domain's duration-free path the screen no longer reaches.
    /// `legacyReps` stands in for an older record that still stored a rep count.
    private func logPastTreadmill(_ context: ModelContext, legacyReps: Int? = nil) throws {
        let past = try open(context)
        past.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        let step = try #require(past.session.steps.first)
        try #require(past.session.completeSet(at: 0, of: step, reps: nil, weightKg: nil))
        if let legacyReps { all(StepResult.self, context).first?.actualReps = legacyReps }
        past.finish(now: past.startedAt.addingTimeInterval(600))
        #expect(past.finishOutcome == .saved)
    }

    // MARK: timed duration (V15)

    private func openIn(_ context: ModelContext, scope: WorkoutDataScope) throws -> FreeWorkoutViewModel {
        let launcher = launcher(context, scope: scope)
        launcher.start()
        return try #require(launcher.presented)
    }

    /// Finishes a Free Workout of one treadmill set of `seconds` in `scope`.
    private func logPastTimedTreadmill(_ context: ModelContext, seconds: Int, scope: WorkoutDataScope = .guest) throws {
        let past = try openIn(context, scope: scope)
        past.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        let step = try #require(past.session.steps.first)
        #expect(past.session.completeTimedSet(at: 0, of: step, durationSeconds: seconds) != nil)
        past.finish(now: past.startedAt.addingTimeInterval(900))
        #expect(past.finishOutcome == .saved)
    }

    // MARK: timed duration input (PR-B)

    private func addTreadmill(_ model: FreeWorkoutViewModel) -> FreeWorkoutViewModel.RowKey {
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        return key(model, card: 0, set: 0)
    }

    @Test func aTypedDurationCompletesTheTimedSet() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        let row = addTreadmill(model)
        #expect(model.row(row)?.duration == DurationEntry())          // no fake default
        model.setDuration(DurationEntry(minutes: "12", seconds: "30"), for: row)
        #expect(model.row(row)?.durationIssue(tracksReps: false) == nil)
        model.complete(row)
        let result = try #require(all(StepResult.self, context).first)
        #expect(result.done)
        #expect(result.actualDurationSeconds == 750)
        #expect(result.actualReps == nil)
        #expect(model.row(row)?.state == .done)
        #expect(model.row(row)?.duration == DurationEntry(minutes: "12", seconds: "30"))
    }

    @Test func aTimedSetCannotBeCompletedWithoutAValidDuration() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        let row = addTreadmill(model)
        let cases: [(DurationEntry, DurationEntry.Issue)] = [
            (DurationEntry(), .empty),
            (DurationEntry(minutes: "0", seconds: "0"), .zero),
            (DurationEntry(minutes: "1", seconds: "60"), .invalidSeconds),
            (DurationEntry(seconds: "90"), .invalidSeconds),
        ]
        for (entry, issue) in cases {
            model.setDuration(entry, for: row)
            #expect(model.row(row)?.duration == entry)               // kept as typed: 90 is not 59 or 1:30
            #expect(model.row(row)?.durationIssue(tracksReps: false) == issue)
            model.complete(row)
            #expect(all(StepResult.self, context).isEmpty)
            #expect(model.row(row)?.state == .draft)
        }
    }

    @Test func aTypedDurationSurvivesCloseAndResume() throws {
        let context = ModelContext(try makeContainer())
        let store = FreeWorkoutDraftStore()
        let flow = try flow(context, store)
        let row = addTreadmill(flow.model)
        flow.model.setDuration(DurationEntry(minutes: "12", seconds: "30"), for: row)
        try flow.closeAndResume()
        #expect(flow.model.row(row)?.duration == DurationEntry(minutes: "12", seconds: "30"))
        // Resumed from History's in-progress entry, too.
        let id = flow.model.id
        flow.launcher.workoutScreenClosed(try #require(flow.launcher.presented))
        #expect(flow.launcher.resume(sessionId: id))
        #expect(flow.model.row(row)?.duration == DurationEntry(minutes: "12", seconds: "30"))
        #expect(all(StepResult.self, context).isEmpty)               // still a draft

        flow.model.complete(row)
        #expect(store.drafts(for: id)[row] == nil)
        #expect(all(StepResult.self, context).first?.actualDurationSeconds == 750)
    }

    @Test func skippingATimedSetStoresNoDurationAndDropsTheDraft() throws {
        let context = ModelContext(try makeContainer())
        let store = FreeWorkoutDraftStore()
        let flow = try flow(context, store)
        let row = addTreadmill(flow.model)
        flow.model.setDuration(DurationEntry(minutes: "5"), for: row)
        flow.model.skip(row)
        let result = try #require(all(StepResult.self, context).first)
        #expect(!result.done)
        #expect(result.actualDurationSeconds == nil)
        #expect(store.drafts(for: flow.model.id)[row] == nil)
        #expect(!SessionHistoryPresentation.isTimedPerformance(result))   // shown as a skip, as before
    }

    @Test func durationDraftsFollowSetDeletionAndExerciseRemoval() throws {
        let context = ModelContext(try makeContainer())
        let store = FreeWorkoutDraftStore()
        let flow = try flow(context, store)
        let first = addTreadmill(flow.model)
        flow.model.addSet(to: first.stepId)
        let second = key(flow.model, card: 0, set: 1)
        flow.model.setDuration(DurationEntry(minutes: "3"), for: first)
        flow.model.setDuration(DurationEntry(minutes: "7", seconds: "30"), for: second)

        flow.model.removeSet(first)
        #expect(flow.model.row(first)?.duration == DurationEntry(minutes: "7", seconds: "30"))
        #expect(flow.model.row(second) == nil)

        flow.model.removeExercise(first.stepId)
        #expect(store.drafts(for: flow.model.id).isEmpty)
    }

    @Test func editingADoneTimedSetReplacesItsDuration() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        let row = addTreadmill(model)
        model.setDuration(DurationEntry(minutes: "12", seconds: "30"), for: row)
        model.complete(row)

        // An invalid edit is shown with its reason and the record is untouched.
        model.setDuration(DurationEntry(minutes: "15", seconds: "75"), for: row)
        #expect(model.row(row)?.durationIssue(tracksReps: false) == .invalidSeconds)
        #expect(all(StepResult.self, context).first?.actualDurationSeconds == 750)

        model.setDuration(DurationEntry(minutes: "15"), for: row)
        let results = all(StepResult.self, context)
        #expect(results.count == 1)
        #expect(results.first?.actualDurationSeconds == 900)
        #expect(model.row(row)?.durationIssue(tracksReps: false) == nil)
    }

    @Test func aDurationTypedInTheScreenReachesHistoryAndPrevious() throws {
        let context = ModelContext(try makeContainer())
        let past = try open(context)
        let row = addTreadmill(past)
        past.setDuration(DurationEntry(minutes: "12", seconds: "30"), for: row)
        past.complete(row)
        past.finish(now: past.startedAt.addingTimeInterval(900))
        #expect(past.finishOutcome == .saved)
        let stored = try #require(all(StepResult.self, context).first)
        #expect(SessionHistoryPresentation.setValueText(stored) == "12分30秒")
        #expect(SessionHistoryPresentation.setAccessibilityLabel(stored) == "セット 1、完了、12分30秒")

        let next = try open(context)
        _ = addTreadmill(next)
        #expect(next.cards.first?.previousText == "12分30秒")
    }

    @Test func aRepExerciseTakesNoDurationFromTheScreen() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let row = key(model, card: 0, set: 0)
        model.setDuration(DurationEntry(minutes: "5"), for: row)     // ignored
        #expect(model.row(row)?.duration == DurationEntry())
        #expect(model.row(row)?.durationIssue(tracksReps: true) == nil)
        model.setWeight(80, for: row); model.setReps(10, for: row)
        model.complete(row)
        let result = try #require(all(StepResult.self, context).first)
        #expect(result.weightKg == 80 && result.actualReps == 10)
        #expect(result.actualDurationSeconds == nil)
        #expect(SessionHistoryPresentation.setValueText(result) == "80 kg × 10 回")
    }

    @Test func finishingAsksAboutAnUnsavedDurationEditAndCanDropIt() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        let row = addTreadmill(model)
        model.setDuration(DurationEntry(minutes: "12", seconds: "30"), for: row)
        model.complete(row)
        #expect(model.unsavedDurationEdits.isEmpty)

        // A valid edit of a done set is written at once — nothing unsaved.
        model.setDuration(DurationEntry(minutes: "15"), for: row)
        #expect(model.unsavedDurationEdits.isEmpty)
        #expect(all(StepResult.self, context).first?.actualDurationSeconds == 900)

        // An invalid one is held, and Finish has to ask.
        model.setDuration(DurationEntry(minutes: "12", seconds: "90"), for: row)
        #expect(model.unsavedDurationEdits == [row])
        // "編集に戻る": opens the row (as the dialog does), nothing finished,
        // the edit and its reason still there.
        if model.selected != row { model.select(row) }
        #expect(model.selected == row)
        #expect(model.finishOutcome == nil)
        #expect(model.row(row)?.duration == DurationEntry(minutes: "12", seconds: "90"))
        #expect(model.row(row)?.durationIssue(tracksReps: false) == .invalidSeconds)

        // "変更を破棄して終了": the record keeps its value, the edit is gone.
        model.finish(now: model.startedAt.addingTimeInterval(1_200))
        #expect(model.finishOutcome == .saved)
        let stored = try #require(all(StepResult.self, context).first)
        #expect(stored.actualDurationSeconds == 900)
        #expect(SessionHistoryPresentation.setValueText(stored) == "15分")
    }

    @Test func repSetEditsNeverCountAsUnsavedDurations() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let row = key(model, card: 0, set: 0)
        model.setWeight(80, for: row); model.setReps(10, for: row)
        model.complete(row)
        model.setReps(8, for: row)
        #expect(model.unsavedDurationEdits.isEmpty)
        #expect(all(StepResult.self, context).first?.actualReps == 8)
    }

    @Test func stepsLeaveUnreadableMinutesAsTyped() {
        let unreadable = DurationEntry(minutes: "abc", seconds: "30")
        #expect(unreadable.adjustingMinutes(by: 1) == unreadable)
        #expect(unreadable.adjustingMinutes(by: -1) == unreadable)
        #expect(unreadable.adjustingMinutes(by: 1).issue == .invalidMinutes)
        let tooLong = DurationEntry(minutes: "2000")
        #expect(tooLong.adjustingMinutes(by: 1) == tooLong)        // not pulled back to 1440
        #expect(tooLong.adjustingMinutes(by: -1) == tooLong)

        #expect(DurationEntry(minutes: "12", seconds: "30").adjustingMinutes(by: 1) == DurationEntry(minutes: "13", seconds: "30"))
        #expect(DurationEntry(minutes: "12", seconds: "30").adjustingMinutes(by: -1) == DurationEntry(minutes: "11", seconds: "30"))
        #expect(DurationEntry(minutes: "0", seconds: "30").adjustingMinutes(by: -1) == DurationEntry(minutes: "0", seconds: "30"))
        let badSeconds = DurationEntry(minutes: "12", seconds: "90")
        #expect(badSeconds.adjustingMinutes(by: 1) == DurationEntry(minutes: "13", seconds: "90"))
        #expect(badSeconds.adjustingMinutes(by: 1).issue == .invalidSeconds)
        #expect(DurationEntry(minutes: "1440").adjustingMinutes(by: 1) == DurationEntry(minutes: "1440"))
    }

    @Test func stepsOnAnUnreadableRowLeaveTheFreeWorkoutDraftAlone() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        let row = addTreadmill(model)
        model.setDuration(DurationEntry(minutes: "abc"), for: row)
        let current = try #require(model.row(row)?.duration)
        model.setDuration(current.adjustingMinutes(by: 1), for: row)   // what +1分 sends
        #expect(model.row(row)?.duration == DurationEntry(minutes: "abc"))
        #expect(model.row(row)?.durationIssue(tracksReps: false) == .invalidMinutes)
    }

    @Test func durationEntryParsesWithoutCorrecting() {
        #expect(DurationEntry(minutes: "12", seconds: "30").totalSeconds == 750)
        #expect(DurationEntry(minutes: "5").totalSeconds == 300)
        #expect(DurationEntry(seconds: "45").totalSeconds == 45)
        #expect(DurationEntry(minutes: " 2 ", seconds: "05").totalSeconds == 125)
        #expect(DurationEntry().issue == .empty)
        #expect(DurationEntry(minutes: "0").issue == .zero)
        #expect(DurationEntry(seconds: "60").issue == .invalidSeconds)
        #expect(DurationEntry(seconds: "-5").issue == .invalidSeconds)
        #expect(DurationEntry(minutes: "1.5").issue == .invalidMinutes)
        #expect(DurationEntry(minutes: "abc").issue == .invalidMinutes)
        #expect(DurationEntry(minutes: "\(DurationEntry.maximumMinutes + 1)").issue == .invalidMinutes)
        #expect(DurationEntry(minutes: "１２").issue == .invalidMinutes)  // full-width digits are not read as 12

        #expect(DurationEntry(totalSeconds: 750) == DurationEntry(minutes: "12", seconds: "30"))
        #expect(DurationEntry(totalSeconds: 900) == DurationEntry(minutes: "15"))
        #expect(DurationEntry(totalSeconds: nil) == DurationEntry())
        #expect(DurationEntry(totalSeconds: 0) == DurationEntry())

        #expect(DurationEntry().adjustingMinutes(by: 1) == DurationEntry(minutes: "1"))
        #expect(DurationEntry(minutes: "0", seconds: "30").adjustingMinutes(by: -1) == DurationEntry(minutes: "0", seconds: "30"))
        #expect(DurationEntry(minutes: "12", seconds: "30").adjustingMinutes(by: 1).totalSeconds == 810)

        #expect(DurationEntry().displayText == "未入力")
        #expect(DurationEntry(minutes: "12", seconds: "30").displayText == "12 分 30 秒")
        #expect(DurationEntry(minutes: "5").displayText == "5 分")
    }

    @Test func aTimedSetStoresItsDurationAndNoReps() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        let step = try #require(model.session.steps.first)
        let result = try #require(model.session.completeTimedSet(at: 0, of: step, durationSeconds: 750))
        #expect(result.done)
        #expect(result.actualDurationSeconds == 750)
        #expect(result.actualReps == nil)
        #expect(result.exerciseIdAtExecution == "treadmill_warmup")
        #expect(result.plannedSetsAtExecution == step.sets)
    }

    @Test func aTimedSetWithoutAPositiveDurationIsRefused() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        let step = try #require(model.session.steps.first)
        #expect(model.session.completeTimedSet(at: 0, of: step, durationSeconds: nil) == nil)
        #expect(model.session.completeTimedSet(at: 0, of: step, durationSeconds: 0) == nil)
        #expect(model.session.completeTimedSet(at: 0, of: step, durationSeconds: -30) == nil)
        #expect(all(StepResult.self, context).isEmpty)
    }

    @Test func aRepExerciseNeverTakesADuration() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let step = try #require(model.session.steps.first)
        #expect(model.session.completeTimedSet(at: 0, of: step, durationSeconds: 600) == nil)
        let bench = try #require(model.session.completeSet(at: 0, of: step, reps: 10, weightKg: 80))
        #expect(bench.actualReps == 10)
        #expect(bench.weightKg == 80)
        #expect(bench.actualDurationSeconds == nil)
        // Even handed one directly, the writer keeps a rep set duration-free.
        let direct = StepResultWriter.record(in: context, sessionId: model.session.session.id, ownerAccountID: nil, step: step,
                                             setIndex: 0, done: true, actualReps: 10, weightKg: 80, actualDurationSeconds: 600)
        #expect(direct.actualDurationSeconds == nil)
        #expect(direct.actualReps == 10)
    }

    @Test func overwritingATimedSetReplacesItsDuration() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        let step = try #require(model.session.steps.first)
        model.session.completeTimedSet(at: 0, of: step, durationSeconds: 750)
        model.session.completeTimedSet(at: 0, of: step, durationSeconds: 600)
        #expect(all(StepResult.self, context).map(\.actualDurationSeconds) == [600])
        // Skipped afterwards: no duration left behind.
        model.session.skipSet(at: 0, of: step)
        #expect(all(StepResult.self, context).map(\.actualDurationSeconds) == [nil])
    }

    @Test func aTimedSetIsPerformedWithADurationOrAsAnOlderRecordWithout() {
        let timedNew = StepResult(sessionId: UUID(), stepId: UUID(), setIndex: 0, done: true,
                                  exerciseIdAtExecution: "treadmill_warmup", actualDurationSeconds: 750)
        let timedOld = StepResult(sessionId: UUID(), stepId: UUID(), setIndex: 0, done: true,
                                  exerciseIdAtExecution: "treadmill_warmup")
        let timedSkipped = StepResult(sessionId: UUID(), stepId: UUID(), setIndex: 0, done: false,
                                      exerciseIdAtExecution: "treadmill_warmup")
        let benchNoReps = StepResult(sessionId: UUID(), stepId: UUID(), setIndex: 0, done: true,
                                     exerciseIdAtExecution: "bench_press")
        #expect(FreeWorkoutSession.isPerformance(timedNew))
        #expect(FreeWorkoutSession.isPerformance(timedOld))
        #expect(!FreeWorkoutSession.isPerformance(timedSkipped))
        #expect(!FreeWorkoutSession.isPerformance(benchNoReps))
    }

    @Test func durationTextReadsAsAnAmountOfTime() {
        #expect(SetDuration.text(30) == "30秒")
        #expect(SetDuration.text(60) == "1分")
        #expect(SetDuration.text(90) == "1分30秒")
        #expect(SetDuration.text(750) == "12分30秒")
        #expect(SetDuration.text(3_600) == "1時間")
        #expect(SetDuration.text(3_665) == "1時間1分5秒")
        #expect(SetDuration.validated(0) == nil)
        #expect(SetDuration.validated(-1) == nil)
        #expect(SetDuration.validated(nil) == nil)
        #expect(SetDuration.validated(1) == 1)
    }

    @Test func historyShowsATimedSetsDuration() throws {
        let context = ModelContext(try makeContainer())
        try logPastTimedTreadmill(context, seconds: 750)
        let stored = try #require(all(StepResult.self, context).first)
        #expect(SessionHistoryPresentation.setValueText(stored) == "12分30秒")
        #expect(SessionHistoryPresentation.setAccessibilityLabel(stored) == "セット 1、完了、12分30秒")
        #expect(all(Session.self, context).first?.status == .completed)
    }

    @Test func previousShowsLastTimesDuration() throws {
        let context = ModelContext(try makeContainer())
        try logPastTimedTreadmill(context, seconds: 750)
        let next = try open(context)
        next.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        #expect(next.cards.first?.previousText == "12分30秒")
    }

    @Test func previousTimedPerformanceStaysWithItsOwner() throws {
        let context = ModelContext(try makeContainer())
        let accountA = UUID(), accountB = UUID()
        try logPastTimedTreadmill(context, seconds: 750, scope: .account(accountA))

        let asB = try openIn(context, scope: .account(accountB))
        asB.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        #expect(asB.cards.first?.previousText == nil)
        asB.discard()

        let asGuest = try openIn(context, scope: .guest)
        asGuest.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        #expect(asGuest.cards.first?.previousText == nil)
        asGuest.discard()

        let asA = try openIn(context, scope: .account(accountA))
        asA.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        #expect(asA.cards.first?.previousText == "12分30秒")
    }

    @Test func guestTimedHistoryIsReadOnlyByGuest() throws {
        let context = ModelContext(try makeContainer())
        try logPastTimedTreadmill(context, seconds: 600)
        let asA = try openIn(context, scope: .account(UUID()))
        asA.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        #expect(asA.cards.first?.previousText == nil)
        asA.discard()
        let asGuest = try open(context)
        asGuest.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        #expect(asGuest.cards.first?.previousText == "10分")
    }

    @Test func aTimedDurationChangesNeitherTheSummaryNorTheCalories() throws {
        let context = ModelContext(try makeContainer())
        context.insert(DayLog(date: DateUtils.startOfDay(Date().addingTimeInterval(-86_400)), weightKg: 80))
        try logPastTimedTreadmill(context, seconds: 750)
        let summary = try historySummary(context)
        #expect(summary.duration == 900)               // the session's, not the set's 750
        #expect(summary.completedExerciseCount == 1)
        #expect(summary.completedSetCount == 1)
        #expect(summary.totalReps == 0)
        #expect(summary.totalVolumeKg == 0)
        #expect(summary.estimatedCalories == WorkoutCalorieEstimator.estimatedCalories(bodyWeightKg: 80, duration: 900))
    }

    @Test func aTimedExercisesPreviousPerformanceSaysOnlyThatItWasDone() throws {
        let context = ModelContext(try makeContainer())
        try logPastTreadmill(context)
        let next = try open(context)
        next.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        #expect(next.cards.first?.previousText == "実施済み")
    }

    @Test func anOlderTimedRecordWithRepsNeverShowsThem() throws {
        let context = ModelContext(try makeContainer())
        try logPastTreadmill(context, legacyReps: 10)
        let stored = try #require(all(StepResult.self, context).first)
        #expect(stored.actualReps == 10)   // the data itself is left alone
        #expect(try historySummary(context).totalReps == 0)
        #expect(SessionHistoryPresentation.setValueText(stored) == "実施済み")
        #expect(!SessionHistoryPresentation.setAccessibilityLabel(stored).contains("10回"))

        let next = try open(context)
        next.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        #expect(next.cards.first?.previousText == "実施済み")
    }

    @Test func aDoneTimedSetReadsAsDoneInHistory() throws {
        let context = ModelContext(try makeContainer())
        try logPastTreadmill(context)
        let stored = try #require(all(StepResult.self, context).first)
        #expect(stored.actualReps == nil)
        #expect(SessionHistoryPresentation.setValueText(stored) == "実施済み")
        #expect(SessionHistoryPresentation.setAccessibilityLabel(stored) == "セット 1、完了")
        #expect(all(Session.self, context).first?.status == .completed)
    }

    @Test func aRepExercisesPreviousAndHistoryTextAreUnchanged() throws {
        let context = ModelContext(try makeContainer())
        let past = try open(context)
        logBench(past, [(80, 10)])
        past.finish(now: past.startedAt.addingTimeInterval(60))
        let stored = try #require(all(StepResult.self, context).first)
        #expect(SessionHistoryPresentation.setValueText(stored) == "\(SetWeight.display(80)) × 10 回")

        let next = try open(context)
        next.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let previous = try #require(next.cards.first?.previousText)
        #expect(previous != "実施済み" && previous.contains("10"))
    }

    @Test func aRepCountedExerciseStillTracksReps() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "pull_up", title: "プルアップ")
        #expect(model.cards.first?.tracksReps == true)
        #expect(model.cards.first?.acceptsWeight == true)   // added weight can be entered
    }

    @Test func aFractionalFreeWorkoutDurationMatchesHistory() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        logBench(model, [(80, 10)])
        model.finish(now: model.startedAt.addingTimeInterval(1_832.7))
        let summary = try #require(model.completion)
        #expect(summary.duration == 1_832)
        #expect(try historySummary(context).duration == summary.duration)
    }

    @Test func draftRowsAndUnloggedExercisesAddNothing() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        logBench(model, [(80, 10)])
        model.addSet(to: model.cards[0].id)
        model.setWeight(100, for: key(model, card: 0, set: 1))   // typed, never logged
        model.addExercise(exerciseId: "smith_bench_press", title: "スミスマシンベンチプレス")
        model.finish()

        let summary = try #require(model.completion)
        #expect(summary.completedExerciseCount == 1)
        #expect(summary.completedSetCount == 1)
        #expect(summary.totalVolumeKg == 800)
    }

    @Test func anOverwrittenSetCountsWithItsNewValuesOnly() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        logBench(model, [(80, 10)])
        let row = key(model, card: 0, set: 0)
        model.setWeight(85, for: row); model.setReps(8, for: row)
        model.finish()

        #expect(model.completion?.totalVolumeKg == 680)
        #expect(model.completion?.totalReps == 8)
        #expect(try historySummary(context).totalVolumeKg == 680)
    }

    @Test func aDeletedSetIsNotCounted() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        logBench(model, [(80, 10), (60, 5)])
        model.removeSet(key(model, card: 0, set: 1))
        model.finish()

        let summary = try #require(model.completion)
        #expect(summary.completedSetCount == 1)
        #expect(summary.totalReps == 10)
        #expect(summary.totalVolumeKg == 800)
    }

    // MARK: Form Guide entry

    /// A card offers「フォームを見る」only for its step's persisted id when
    /// that exercise has a Form Guide — as the Runner decides — and never
    /// from the title: a custom name, an unknown id or an exercise without a
    /// guide shows nothing.
    @Test func aCardOffersTheFormGuideOnlyForAnExerciseThatHasOne() throws {
        let context = ModelContext(try makeContainer())
        let model = try open(context)
        model.addExercise(exerciseId: "machine_chest_press", title: "チェストプレス")
        model.addExercise(exerciseId: nil, title: "チェストプレス")          // same title, no id
        model.addExercise(exerciseId: "not_in_the_library", title: "謎の種目")
        let unguided = try #require(ExerciseLibrary.all.first { FormGuideLibrary.guide(for: $0.id) == nil })
        model.addExercise(exerciseId: unguided.id.rawValue, title: unguided.displayName)

        #expect(model.cards.map(\.guideExerciseId) == [ExerciseID(rawValue: "machine_chest_press"), nil, nil, nil])
        // The 3D demo is a further gate inside the guide, not on the card.
        #expect(ExerciseMotionLibrary.profile(for: ExerciseID(rawValue: "machine_chest_press")) != nil)
    }
}

// MARK: - Reps in reserve (domain only)

@MainActor
struct RepsInReserveTests {

    private func start() throws -> (FreeWorkoutSession, ModelContext) {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [config]))
        return (try #require(FreeWorkoutSession.start(in: context, scope: .guest).session), context)
    }

    private func results(_ context: ModelContext) -> [StepResult] {
        ((try? context.fetch(FetchDescriptor<StepResult>())) ?? []).sorted { $0.setIndex < $1.setIndex }
    }

    @Test func validationAcceptsNilAndZeroToFourOnly() {
        #expect(RepsInReserve.isValid(nil))
        for value in 0...4 { #expect(RepsInReserve.isValid(value)) }
        #expect(!RepsInReserve.isValid(-1))
        #expect(!RepsInReserve.isValid(5))
        #expect(!RepsInReserve.isValid(Int.max))
    }

    @Test func aNewResultHasNoRepsInReserveAndCompletesWithout() throws {
        let (free, context) = try start()
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let result = try #require(free.completeSet(at: 0, of: step, reps: 10, weightKg: 80))
        #expect(result.done && result.actualReps == 10 && result.weightKg == 80)
        #expect(result.repsInReserve == nil)
        #expect(StepResult(sessionId: UUID(), stepId: UUID(), setIndex: 0, done: true).repsInReserve == nil)
        #expect(results(context).count == 1)
    }

    @Test func aDoneSetStoresZeroTwoAndFour() throws {
        let (free, _) = try start()
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        for value in [0, 2, 4] {
            #expect(free.recordRepsInReserve(value, at: 0, of: step)?.repsInReserve == value)
        }
    }

    @Test func outOfRangeValuesAreRejectedNotClamped() throws {
        let (free, context) = try start()
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        free.recordRepsInReserve(2, at: 0, of: step)
        #expect(free.recordRepsInReserve(-1, at: 0, of: step) == nil)
        #expect(free.recordRepsInReserve(5, at: 0, of: step) == nil)     // not stored as 4
        #expect(results(context).map(\.repsInReserve) == [2])
        #expect(results(context).first.map { $0.done && $0.actualReps == 10 && $0.weightKg == 80 } == true)
    }

    @Test func updatesAfterCompletionTouchOnlyRepsInReserve() throws {
        let (free, context) = try start()
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        #expect(free.recordRepsInReserve(2, at: 0, of: step)?.repsInReserve == 2)    // nil → 2
        #expect(free.recordRepsInReserve(1, at: 0, of: step)?.repsInReserve == 1)    // 2 → 1, latest only
        #expect(results(context).map(\.repsInReserve) == [1])
        let cleared = try #require(free.recordRepsInReserve(nil, at: 0, of: step))   // 1 → nil
        #expect(cleared.repsInReserve == nil)
        #expect(cleared.done && cleared.actualReps == 10 && cleared.weightKg == 80)
        #expect(cleared.actualDurationSeconds == nil)
        #expect(results(context).count == 1)
    }

    @Test func reRecordingWeightOrRepsKeepsRepsInReserve() throws {
        let (free, context) = try start()
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        free.recordRepsInReserve(2, at: 0, of: step)
        free.completeSet(at: 0, of: step, reps: 9, weightKg: 82.5)
        let result = try #require(results(context).first)
        #expect(result.actualReps == 9 && result.weightKg == 82.5 && result.repsInReserve == 2)
    }

    @Test func skippingClearsItAndASkippedOrUnloggedSetTakesNone() throws {
        let (free, context) = try start()
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        free.recordRepsInReserve(3, at: 0, of: step)
        free.skipSet(at: 0, of: step)                                   // done → skip
        #expect(results(context).map(\.repsInReserve) == [nil])
        #expect(free.recordRepsInReserve(2, at: 0, of: step) == nil)    // skipped
        #expect(free.recordRepsInReserve(2, at: 1, of: step) == nil)    // not logged yet
        #expect(results(context).count == 1 && results(context)[0].repsInReserve == nil)
    }

    @Test func removingASetRemovesItsRepsInReserve() throws {
        let (free, context) = try start()
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        free.completeSet(at: 1, of: step, reps: 8, weightKg: 80)
        free.recordRepsInReserve(2, at: 0, of: step)
        free.recordRepsInReserve(0, at: 1, of: step)
        #expect(free.removeSet(at: 0, from: step))
        #expect(results(context).map(\.repsInReserve) == [0])
        #expect(results(context).map(\.actualReps) == [8])
    }

    @Test func aTimedSetNeverTakesRepsInReserveAndKeepsItsDuration() throws {
        let (free, context) = try start()
        let step = try #require(free.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ"))
        free.completeTimedSet(at: 0, of: step, durationSeconds: 750)
        #expect(free.recordRepsInReserve(2, at: 0, of: step) == nil)
        // Even handed to the writer directly.
        #expect(StepResultWriter.recordRepsInReserve(2, in: context, sessionId: free.session.id, step: step, setIndex: 0) == nil)
        let result = try #require(results(context).first)
        #expect(result.repsInReserve == nil && result.actualDurationSeconds == 750 && result.actualReps == nil)
        #expect(SessionHistoryPresentation.setValueText(result) == "12分30秒")
        #expect(free.completeTimedSet(at: 0, of: step, durationSeconds: 600)?.actualDurationSeconds == 600)
    }

    @Test func aFinishedWorkoutTakesNoRepsInReserve() throws {
        let (free, context) = try start()
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        _ = free.finish()
        #expect(free.recordRepsInReserve(2, at: 0, of: step) == nil)
        #expect(results(context).first?.repsInReserve == nil)
    }
}

// MARK: - Reps in reserve (Free Workout rows)

@MainActor
struct FreeWorkoutRepsInReserveTests {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        return ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
    }

    private func open(_ context: ModelContext, scope: WorkoutDataScope = .guest) throws -> FreeWorkoutViewModel {
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: scope)
        launcher.start()
        return try #require(launcher.presented)
    }

    private func results(_ context: ModelContext) -> [StepResult] {
        ((try? context.fetch(FetchDescriptor<StepResult>())) ?? []).sorted { $0.setIndex < $1.setIndex }
    }

    @Test func onlyADoneRepSetTakesRIRAndTheRowShowsWhatIsStored() throws {
        let context = try makeContext()
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let row = model.cards[0].rows[0].key
        #expect(!model.acceptsRepsInReserve(row))                  // draft
        model.adjustWeight(by: 80, for: row)
        model.complete(row)
        #expect(model.acceptsRepsInReserve(row))
        #expect(model.row(row)?.repsInReserve == nil)

        model.setRepsInReserve(2, for: row)                        // nil → 2
        #expect(model.row(row)?.repsInReserve == 2)
        #expect(results(context).map(\.repsInReserve) == [2])
        model.setRepsInReserve(1, for: row)                        // 2 → 1
        #expect(results(context).map(\.repsInReserve) == [1])
        model.setRepsInReserve(5, for: row)                        // refused; the row keeps what is stored
        #expect(model.row(row)?.repsInReserve == 1)
        model.setRepsInReserve(nil, for: row)                      // 1 → nil
        #expect(model.row(row)?.repsInReserve == nil)
        let stored = try #require(results(context).first)
        #expect(stored.repsInReserve == nil && stored.done && stored.actualReps == 10 && stored.weightKg == 80)
    }

    private func logPastBench(_ context: ModelContext, scope: WorkoutDataScope, rir: Int?) throws {
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: scope)
        launcher.start()
        let past = try #require(launcher.presented)
        past.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let row = past.cards[0].rows[0].key
        past.adjustWeight(by: 80, for: row)
        past.complete(row)
        past.setRepsInReserve(rir, for: row)
        past.finish(now: past.startedAt.addingTimeInterval(900))
        #expect(past.finishOutcome == .saved)
    }

    private func previousLine(_ context: ModelContext, scope: WorkoutDataScope) throws -> String? {
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: scope)
        launcher.start()
        let next = try #require(launcher.presented)
        next.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        defer { next.discard() }
        return next.cards.first?.previousText
    }

    @Test func previousShowsLastTimesRIROnlyToItsOwner() throws {
        let context = try makeContext()
        let accountA = UUID()
        try logPastBench(context, scope: .account(accountA), rir: 4)
        #expect(try previousLine(context, scope: .account(accountA)) == "80\u{00A0}kg × 10 回 · RIR 4+")
        #expect(try previousLine(context, scope: .account(UUID())) == nil)
        #expect(try previousLine(context, scope: .guest) == nil)
    }

    @Test func previousWithoutRIRReadsAsBefore() throws {
        let context = try makeContext()
        try logPastBench(context, scope: .guest, rir: nil)
        #expect(try previousLine(context, scope: .guest) == "80\u{00A0}kg × 10 回")
    }

    @Test func reRecordingWeightAndRepsKeepsTheRIR() throws {
        let context = try makeContext()
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let row = model.cards[0].rows[0].key
        model.adjustWeight(by: 80, for: row)
        model.complete(row)
        model.setRepsInReserve(2, for: row)
        model.adjustWeight(by: 2.5, for: row)                      // a done row is re-recorded at once
        model.adjustReps(by: -2, for: row)
        let stored = try #require(results(context).first)
        #expect(stored.weightKg == 82.5 && stored.actualReps == 8 && stored.repsInReserve == 2)
        #expect(model.row(row)?.repsInReserve == 2)
    }

    @Test func skippedAndTimedRowsTakeNoRIR() throws {
        let context = try makeContext()
        let model = try open(context)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        let bench = model.cards[0].rows[0].key
        model.complete(bench)
        model.setRepsInReserve(3, for: bench)
        model.skip(bench)                                          // done → skipped
        #expect(!model.acceptsRepsInReserve(bench))
        #expect(model.row(bench)?.repsInReserve == nil)
        model.setRepsInReserve(2, for: bench)

        let timed = model.cards[1].rows[0].key
        model.setDuration(DurationEntry(minutes: "12", seconds: "30"), for: timed)
        model.complete(timed)
        #expect(model.row(timed)?.state == .done)
        #expect(!model.acceptsRepsInReserve(timed))
        model.setRepsInReserve(2, for: timed)
        #expect(results(context).allSatisfy { $0.repsInReserve == nil })
        #expect(results(context).compactMap(\.actualDurationSeconds) == [750])
    }

    @Test func bodyweightAndAssistedRepSetsTakeRIRToo() throws {
        let context = try makeContext()
        let model = try open(context)
        model.addExercise(exerciseId: "pull_up", title: "プルアップ")
        model.addExercise(exerciseId: "assisted_pull_up", title: "アシストプルアップ")
        #expect(model.cards.count == 2 && model.cards.allSatisfy(\.tracksReps))
        for card in model.cards {
            let row = card.rows[0].key
            model.complete(row)
            #expect(model.acceptsRepsInReserve(row) == card.tracksReps)
            model.setRepsInReserve(4, for: row)
            #expect(model.row(row)?.repsInReserve == (card.tracksReps ? 4 : nil))
        }
    }

    @Test func anotherAccountsOrAnEndedWorkoutCannotTakeRIR() throws {
        let context = try makeContext()
        let a = UUID(), b = UUID()
        let workoutA = try #require(FreeWorkoutSession.start(in: context, scope: .account(a)).session)
        let step = try #require(workoutA.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        workoutA.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        workoutA.recordRepsInReserve(2, at: 0, of: step)

        // Another account's workout, or the guest's, does not own A's step.
        let workoutB = try #require(FreeWorkoutSession.start(in: context, scope: .account(b)).session)
        #expect(workoutB.recordRepsInReserve(0, at: 0, of: step) == nil)
        let guest = try #require(FreeWorkoutSession.start(in: context, scope: .guest).session)
        #expect(guest.recordRepsInReserve(0, at: 0, of: step) == nil)
        #expect(results(context).map(\.repsInReserve) == [2])

        // Once A's workout has ended (abandoned here), nothing is written.
        workoutA.session.status = .abandoned
        #expect(workoutA.recordRepsInReserve(1, at: 0, of: step) == nil)
        #expect(results(context).map(\.repsInReserve) == [2])
        #expect(results(context).first?.ownerAccountID == a)
    }
}

// MARK: - Set type (domain only)

@MainActor
struct WorkoutSetTypeTests {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return ModelContext(try ModelContainer(for: schema, configurations: [config]))
    }

    private func start(_ context: ModelContext, scope: WorkoutDataScope = .guest) throws -> FreeWorkoutSession {
        try #require(FreeWorkoutSession.start(in: context, scope: scope).session)
    }

    private func results(_ free: FreeWorkoutSession, _ step: Step) -> [StepResult] { free.results(for: step) }

    // A–D: reading what is stored.
    @Test func storedValuesReadAsTheirKindAndUnknownOnesAsWorking() {
        #expect(WorkoutSetType(storedRawValue: nil) == .working)
        #expect(WorkoutSetType(storedRawValue: "warmup") == .warmup)
        #expect(WorkoutSetType(storedRawValue: "working") == .working)
        #expect(WorkoutSetType(storedRawValue: "drop") == .drop)
        #expect(WorkoutSetType(storedRawValue: "cluster") == .working)    // unknown: working, never warm-up
        #expect(WorkoutSetType(storedRawValue: "") == .working)
        #expect(WorkoutSetType.allCases == [.warmup, .working, .drop])
        #expect(WorkoutSetType.working.storedRawValue == nil)
        #expect(WorkoutSetType.warmup.storedRawValue == "warmup")

        #expect(WorkoutSetType.drop.storedRawValue == "drop")
        let unknown = StepResult(sessionId: UUID(), stepId: UUID(), setIndex: 0, done: true, setTypeRaw: "cluster")
        #expect(unknown.setType == .working)
        #expect(unknown.setTypeRaw == "cluster")                            // reading never rewrites it
        #expect(StepResult(sessionId: UUID(), stepId: UUID(), setIndex: 0, done: true).setTypeRaw == nil)
    }

    // E, F: kind at completion.
    @Test func aNewSetCompletesAsWorkingOrAsTheGivenKind() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        #expect(free.completeSet(at: 0, of: step, reps: 15, weightKg: 20, setType: .warmup)?.setType == .warmup)
        #expect(free.completeSet(at: 1, of: step, reps: 10, weightKg: 80)?.setTypeRaw == nil)          // default
        #expect(free.completeSet(at: 2, of: step, reps: 10, weightKg: 80, setType: .working)?.setTypeRaw == nil)
        #expect(results(free, step).map(\.setType) == [.warmup, .working, .working])
    }

    // G, H: a done set changes kind and nothing else.
    @Test func aDoneSetChangesKindBothWaysAndKeepsEverythingElse() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let set = try #require(free.completeSet(at: 0, of: step, reps: 10, weightKg: 80))
        free.recordRepsInReserve(2, at: 0, of: step)
        let before = (set.id, set.sessionId, set.stepId, set.setIndex, set.done, set.weightKg, set.actualReps,
                      set.actualDurationSeconds, set.repsInReserve, set.ownerAccountID, set.plannedSetsAtExecution,
                      set.exerciseIdAtExecution, set.exerciseTitleAtExecution)

        #expect(free.recordSetType(.warmup, resultId: set.id, at: 0, of: step)?.setTypeRaw == "warmup")
        #expect(free.recordSetType(.working, resultId: set.id, at: 0, of: step)?.setTypeRaw == nil)
        #expect(free.recordSetType(.warmup, resultId: set.id, at: 0, of: step)?.setType == .warmup)
        let after = try #require(results(free, step).first)
        #expect(results(free, step).count == 1)
        #expect(after.id == before.0 && after.sessionId == before.1 && after.stepId == before.2 && after.setIndex == before.3)
        #expect(after.done == before.4 && after.weightKg == before.5 && after.actualReps == before.6)
        #expect(after.actualDurationSeconds == before.7 && after.repsInReserve == before.8 && after.ownerAccountID == before.9)
        #expect(after.plannedSetsAtExecution == before.10 && after.exerciseIdAtExecution == before.11)
        #expect(after.exerciseTitleAtExecution == before.12)
    }

    // I, J, K: re-recording and RIR leave the kind alone, and the kind leaves RIR alone.
    @Test func reRecordingAndRIRKeepTheKindAndTheKindKeepsRIR() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let set = try #require(free.completeSet(at: 0, of: step, reps: 10, weightKg: 80, setType: .warmup))
        free.recordRepsInReserve(2, at: 0, of: step)

        free.completeSet(at: 0, of: step, reps: 8, weightKg: 82.5)                 // no kind given: unchanged
        var result = try #require(results(free, step).first)
        #expect(result.setType == .warmup && result.repsInReserve == 2)
        #expect(result.weightKg == 82.5 && result.actualReps == 8)

        free.recordRepsInReserve(1, at: 0, of: step)                                // RIR keeps the kind
        free.recordRepsInReserve(nil, at: 0, of: step)
        result = try #require(results(free, step).first)
        #expect(result.setType == .warmup && result.repsInReserve == nil)

        free.recordRepsInReserve(3, at: 0, of: step)
        free.recordSetType(.working, resultId: set.id, at: 0, of: step)              // the kind keeps RIR
        result = try #require(results(free, step).first)
        #expect(result.setType == .working && result.repsInReserve == 3)

        free.completeSet(at: 0, of: step, reps: 8, weightKg: 82.5, setType: .warmup) // an explicit kind applies
        #expect(results(free, step).first?.setType == .warmup)
    }

    // L: timed sets have no kind.
    @Test func aTimedSetNeverTakesAKind() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ"))
        let set = try #require(free.completeTimedSet(at: 0, of: step, durationSeconds: 600))
        #expect(free.recordSetType(.warmup, resultId: set.id, at: 0, of: step) == nil)
        #expect(StepResultWriter.recordSetType(.warmup, in: context, resultId: set.id, sessionId: free.session.id, step: step) == nil)
        // Even handed to the writer with a kind.
        StepResultWriter.record(in: context, sessionId: free.session.id, ownerAccountID: nil, step: step, setIndex: 0,
                                done: true, actualReps: nil, weightKg: nil, actualDurationSeconds: 600,
                                plannedSets: .currentStepSets, setType: .warmup)
        let result = try #require(results(free, step).first)
        #expect(result.setTypeRaw == nil && result.actualDurationSeconds == 600)
    }

    // M, N: bodyweight and assisted exercises take a kind like any rep set.
    @Test func bodyweightAndAssistedSetsTakeAWarmup() throws {
        let context = try makeContext()
        let free = try start(context)
        let pull = try #require(free.addExercise(exerciseId: "pull_up", title: "懸垂"))
        let assisted = try #require(free.addExercise(exerciseId: "assisted_pull_up", title: "アシスト懸垂"))
        #expect(free.completeSet(at: 0, of: pull, reps: 5, weightKg: nil, setType: .warmup)?.setType == .warmup)
        let a = try #require(free.completeSet(at: 0, of: assisted, reps: 8, weightKg: 30))
        #expect(free.recordSetType(.warmup, resultId: a.id, at: 0, of: assisted)?.weightKg == 30)
    }

    // O: skipping is about whether it was done, not what kind it was.
    @Test func skippingKeepsTheKindClearsRIRAndANewSkipIsWorking() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        free.completeSet(at: 0, of: step, reps: 15, weightKg: 20, setType: .warmup)
        free.recordRepsInReserve(4, at: 0, of: step)
        free.skipSet(at: 0, of: step)
        free.skipSet(at: 1, of: step)
        free.skipSet(at: 2, of: step, setType: .warmup)
        let all = results(free, step)
        #expect(all.map(\.done) == [false, false, false])
        #expect(all.map(\.setType) == [.warmup, .working, .warmup])
        #expect(all.map(\.repsInReserve) == [nil, nil, nil])
        #expect(free.recordSetType(.working, resultId: all[0].id, at: 0, of: step) == nil)   // only a done set changes
    }

    // P: an action for a removed set is refused; nothing else changes, nothing is recreated.
    @Test func anActionForARemovedSetIsRefused() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        let a = try #require(free.completeSet(at: 0, of: step, reps: 10, weightKg: 80))
        let b = try #require(free.completeSet(at: 1, of: step, reps: 9, weightKg: 80))
        let bId = b.id
        let c = try #require(free.completeSet(at: 2, of: step, reps: 8, weightKg: 80))
        free.recordRepsInReserve(1, at: 2, of: step)
        #expect(free.removeSet(at: 1, from: step))                                  // C moves to index 1
        #expect(free.recordSetType(.warmup, resultId: bId, at: 1, of: step) == nil)
        let all = results(free, step)
        #expect(all.map(\.id) == [a.id, c.id])
        #expect(all.map(\.setType) == [.working, .working])
        #expect(all.map(\.repsInReserve) == [nil, 1])
    }

    // Q: a surviving set that moved refuses an action from before the move;
    // a fresh one at its new position lands on that same set only.
    @Test func aMovedSetRefusesAStaleActionAndTakesAFreshOne() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        free.completeSet(at: 0, of: step, reps: 10, weightKg: 80)
        let b = try #require(free.completeSet(at: 1, of: step, reps: 9, weightKg: 80))
        #expect(free.removeSet(at: 0, from: step))                                  // B: index 1 → 0
        #expect(free.recordSetType(.warmup, resultId: b.id, at: 1, of: step) == nil)
        #expect(results(free, step).map(\.setType) == [.working])
        #expect(free.recordSetType(.warmup, resultId: b.id, at: 0, of: step)?.id == b.id)
        #expect(results(free, step).map(\.setType) == [.warmup])
    }

    // R: another session's result is never reachable, even with the same step and set.
    @Test func anotherSessionsSetIsNeverChanged() throws {
        let context = try makeContext()
        let first = try start(context)
        let step = try #require(first.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let old = try #require(first.completeSet(at: 0, of: step, reps: 10, weightKg: 80))
        _ = first.finish()
        let second = try start(context)
        let secondStep = try #require(second.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let current = try #require(second.completeSet(at: 0, of: secondStep, reps: 10, weightKg: 80))
        #expect(second.recordSetType(.warmup, resultId: old.id, at: 0, of: secondStep) == nil)
        // The same step and set index in two sessions (as a routine run twice):
        // the writer refuses a result id from the other session.
        let other = UUID()
        let twin = StepResultWriter.record(in: context, sessionId: other, ownerAccountID: nil, step: secondStep,
                                           setIndex: 0, done: true, actualReps: 10, weightKg: 80)
        #expect(StepResultWriter.recordSetType(.warmup, in: context, resultId: twin.id, sessionId: second.session.id, step: secondStep) == nil)
        #expect(StepResultWriter.recordSetType(.warmup, in: context, resultId: current.id, sessionId: other, step: secondStep) == nil)
        #expect(old.setTypeRaw == nil && current.setTypeRaw == nil && twin.setTypeRaw == nil)
    }

    // S: only the owner reaches a workout, and a result with another owner is refused.
    @Test func ownershipDecidesWhoCanChangeAKind() throws {
        let context = try makeContext()
        let accountA = UUID(), accountB = UUID()
        let free = try start(context, scope: .account(accountA))
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let set = try #require(free.completeSet(at: 0, of: step, reps: 10, weightKg: 80))
        #expect(set.ownerAccountID == accountA)
        #expect(FreeWorkoutSession.resume(free.session, in: context, scope: .account(accountB)) == nil)
        #expect(FreeWorkoutSession.resume(free.session, in: context, scope: .guest) == nil)
        let resumed = try #require(FreeWorkoutSession.resume(free.session, in: context, scope: .account(accountA)))
        set.ownerAccountID = accountB                                                // a result not this owner's
        #expect(resumed.recordSetType(.warmup, resultId: set.id, at: 0, of: step) == nil)
        set.ownerAccountID = accountA
        #expect(resumed.recordSetType(.warmup, resultId: set.id, at: 0, of: step)?.setType == .warmup)

        let guestContext = try makeContext()
        let guest = try start(guestContext)
        #expect(FreeWorkoutSession.resume(guest.session, in: guestContext, scope: .account(accountA)) == nil)
    }

    // T: a finished or abandoned workout takes no change.
    @Test func aFinishedOrAbandonedWorkoutTakesNoKind() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let set = try #require(free.completeSet(at: 0, of: step, reps: 10, weightKg: 80))
        _ = free.finish()
        #expect(free.recordSetType(.warmup, resultId: set.id, at: 0, of: step) == nil)

        let other = try makeContext()
        let abandoned = try start(other)
        let otherStep = try #require(abandoned.addExercise(exerciseId: "bench_press", title: "ベンチプレス"))
        let otherSet = try #require(abandoned.completeSet(at: 0, of: otherStep, reps: 10, weightKg: 80))
        abandoned.session.status = .abandoned
        #expect(abandoned.recordSetType(.warmup, resultId: otherSet.id, at: 0, of: otherStep) == nil)
        #expect(abandoned.completeSet(at: 0, of: otherStep, reps: 10, weightKg: 80, setType: .warmup) == nil)
        #expect(set.setTypeRaw == nil && otherSet.setTypeRaw == nil)
    }

    // U: a resumed workout still has its warm-ups.
    @Test func aResumedWorkoutKeepsItsWarmups() throws {
        let context = try makeContext()
        let free = try start(context)
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        free.completeSet(at: 0, of: step, reps: 15, weightKg: 20, setType: .warmup)
        free.completeSet(at: 1, of: step, reps: 10, weightKg: 80)
        try context.save()
        let candidate = try #require(FreeWorkoutRecovery.latest(in: context, scope: .guest))
        let resumed = try #require(FreeWorkoutRecovery.resume(candidate, in: context, scope: .guest))
        let resumedStep = try #require(resumed.steps.first)
        #expect(resumed.results(for: resumedStep).map(\.setType) == [.warmup, .working])
    }

    // Reordering exercises and removing a set keep each record's own kind and RIR.
    @Test func reorderingAndRemovingNeverMoveAKindOrRIR() throws {
        let context = try makeContext()
        let free = try start(context)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        let row = try #require(free.addExercise(exerciseId: "seated_row", title: "シーテッドロウ"))
        free.completeSet(at: 0, of: bench, reps: 15, weightKg: 20, setType: .warmup)
        free.completeSet(at: 1, of: bench, reps: 10, weightKg: 80)
        free.completeSet(at: 2, of: bench, reps: 8, weightKg: 80)
        free.recordRepsInReserve(2, at: 1, of: bench)
        free.completeSet(at: 0, of: row, reps: 12, weightKg: 40, setType: .warmup)
        #expect(free.moveExercise(from: 0, to: 1))
        #expect(free.removeSet(at: 0, from: bench))
        #expect(results(free, bench).map(\.setType) == [.working, .working])
        #expect(results(free, bench).map(\.repsInReserve) == [2, nil])
        #expect(results(free, bench).map(\.actualReps) == [10, 8])
        #expect(results(free, row).map(\.setType) == [.warmup])
    }
}

// MARK: - #264: a scope change revokes every Free Workout held before it

@MainActor
struct FreeWorkoutScopeInvalidationTests {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return ModelContext(try ModelContainer(for: schema, configurations: [config]))
    }

    // RED on the pre-fix code: the launcher took the new scope, but the open
    // workout and its session kept writing as the old account.
    @Test func aLauncherScopeChangeClosesTheWorkoutAndItsSessionStopsWriting() throws {
        let context = try makeContext()
        let a = UUID(), b = UUID()
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: .account(a))
        launcher.start()
        let model = try #require(launcher.presented)
        let free = model.session
        let step = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        #expect(free.completeSet(at: 0, of: step, reps: 10, weightKg: 80) != nil)

        launcher.configure(context: context, scope: .account(b))

        #expect(launcher.presented == nil)
        #expect(free.completeSet(at: 1, of: step, reps: 8, weightKg: 80) == nil)
        #expect(free.results(for: step).count == 1)
    }
}

@MainActor
extension FreeWorkoutScopeInvalidationTests {

    /// What a refused mutation must leave untouched.
    private struct Snapshot: Equatable {
        struct Row: Equatable {
            let id: UUID, setIndex: Int, done: Bool, reps: Int?, weight: Double?
            let duration: Int?, rir: Int?, type: String?, owner: UUID?
        }
        let sessionId: UUID, status: SessionStatus, owner: UUID?
        let endedAt: Date?, totalSeconds: Int
        let routineCount: Int, stepIds: [UUID], stepSets: [Int], rows: [Row]
    }

    private func snapshot(_ free: FreeWorkoutSession, _ context: ModelContext) throws -> Snapshot {
        let rows = try context.fetch(FetchDescriptor<StepResult>())
            .filter { $0.sessionId == free.session.id }
            .sorted { ($0.stepId.uuidString, $0.setIndex) < ($1.stepId.uuidString, $1.setIndex) }
            .map { Snapshot.Row(id: $0.id, setIndex: $0.setIndex, done: $0.done, reps: $0.actualReps, weight: $0.weightKg,
                                duration: $0.actualDurationSeconds, rir: $0.repsInReserve, type: $0.setTypeRaw, owner: $0.ownerAccountID) }
        let routineId = free.routine.id
        let steps = try context.fetch(FetchDescriptor<Step>()).filter { $0.routineId == routineId }.sorted { $0.order < $1.order }
        return Snapshot(sessionId: free.session.id, status: free.session.status, owner: free.session.ownerAccountID,
                        endedAt: free.session.endedAt, totalSeconds: free.session.totalSeconds,
                        routineCount: try context.fetch(FetchDescriptor<Routine>()).filter { $0.id == routineId }.count,
                        stepIds: steps.map(\.id), stepSets: steps.map(\.sets), rows: rows)
    }

    /// A workout of `owner` with a Warm-up set at RIR 2 (80 kg × 10), a
    /// working set, a skipped set, a timed set, and an empty exercise.
    private func recordedWorkout(_ context: ModelContext, scope: WorkoutDataScope, authority: WorkoutScopeAuthority) throws -> (FreeWorkoutSession, bench: Step, timed: Step, empty: Step) {
        let free = try #require(FreeWorkoutSession.start(in: context, scope: scope, authority: authority).session)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        let timed = try #require(free.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ"))
        let empty = try #require(free.addExercise(exerciseId: "seated_row", title: "シーテッドロー"))
        #expect(free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80, setType: .warmup) != nil)
        #expect(free.recordRepsInReserve(2, at: 0, of: bench) != nil)
        #expect(free.completeSet(at: 1, of: bench, reps: 8, weightKg: 100) != nil)
        #expect(free.skipSet(at: 2, of: bench) != nil)
        #expect(free.completeTimedSet(at: 0, of: timed, durationSeconds: 600) != nil)
        try context.save()
        return (free, bench, timed, empty)
    }

    /// Every FreeWorkoutSession mutation, each through its real API, refused.
    private func expectEveryMutationRefused(_ free: FreeWorkoutSession, bench: Step, timed: Step, empty: Step, _ context: ModelContext) throws {
        let before = try snapshot(free, context)
        let warmupId = try #require(free.results(for: bench).first?.id)
        #expect(!free.isActive)
        #expect(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス") == nil)
        #expect(free.addExercise(try #require(ExerciseLibrary.exercise(for: ExerciseID("bench_press")))) == nil)
        #expect(!free.canRemoveExercise(empty))
        #expect(!free.removeExercise(empty))
        #expect(!free.moveExercise(from: 0, to: 2))
        #expect(!free.addSet(to: bench))
        #expect(!free.removeSet(at: 0, from: bench))
        #expect(free.completeSet(at: 0, of: bench, reps: 5, weightKg: 50) == nil)                 // rerecord
        #expect(free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80, setType: .working) == nil)
        #expect(free.completeTimedSet(at: 0, of: timed, durationSeconds: 30) == nil)
        #expect(free.skipSet(at: 0, of: bench) == nil)
        #expect(free.skipSet(at: 2, of: bench, setType: .warmup) == nil)
        #expect(free.recordRepsInReserve(4, at: 0, of: bench) == nil)
        #expect(free.recordRepsInReserve(nil, at: 0, of: bench) == nil)
        #expect(free.recordSetType(.working, resultId: warmupId, at: 0, of: bench) == nil)
        #expect(free.finish(now: Date().addingTimeInterval(3600)) == .notActive)
        #expect(!free.discard())
        try context.save()
        #expect(try snapshot(free, context) == before)
    }

    // A, B, C, D and guest → undetermined: the held object refuses everything.
    @Test(arguments: [
        (WorkoutDataScope.account(UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!), WorkoutDataScope.account(UUID())),
        (.account(UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!), .guest),
        (.guest, .account(UUID())),
        (.account(UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!), .undetermined),
        (.guest, .undetermined),
    ])
    func aScopeChangeRevokesTheHeldSessionForEveryMutation(from: WorkoutDataScope, to: WorkoutDataScope) throws {
        let context = try makeContext()
        let authority = WorkoutScopeAuthority(scope: from)
        let (free, bench, timed, empty) = try recordedWorkout(context, scope: from, authority: authority)
        #expect(free.isActive)

        authority.update(to)

        try expectEveryMutationRefused(free, bench: bench, timed: timed, empty: empty, context)
        let results = free.results(for: bench)
        #expect(results.map(\.setTypeRaw) == ["warmup", nil, nil])
        #expect(results[0].repsInReserve == 2 && results[0].actualReps == 10 && results[0].weightKg == 80)
        #expect(free.session.status == .inProgress)              // revoked, not discarded or finished
        #expect(free.session.endedAt == nil)
        #expect(FreeWorkoutSession.start(in: context, scope: from, authority: authority).session == nil)  // a stale scope creates nothing
    }

    // E: A → B → A. The first A object stays dead; only a re-opened one writes.
    @Test func comingBackToTheSameAccountNeverRevivesAnOldSession() throws {
        let context = try makeContext()
        let a = UUID()
        let authority = WorkoutScopeAuthority(scope: .account(a))
        let (old, bench, timed, empty) = try recordedWorkout(context, scope: .account(a), authority: authority)
        let resultIds = old.results(for: bench).map(\.id)

        authority.update(.account(UUID()))
        authority.update(.account(a))

        #expect(authority.scope == .account(a))
        try expectEveryMutationRefused(old, bench: bench, timed: timed, empty: empty, context)

        // Recovery: the same workout, intact, under a new object.
        let candidate = try #require(FreeWorkoutRecovery.candidates(in: context, scope: .account(a)).first)
        let fresh = try #require(FreeWorkoutRecovery.resume(candidate, in: context, scope: .account(a), authority: authority))
        #expect(fresh.session.id == old.session.id)
        let kept = fresh.results(for: bench)
        #expect(kept.map(\.id) == resultIds)
        #expect(kept.map(\.setTypeRaw) == ["warmup", nil, nil])
        #expect(kept[0].repsInReserve == 2 && kept[0].actualReps == 10 && kept[0].weightKg == 80)
        #expect(kept[1].actualReps == 8 && kept[1].weightKg == 100 && !kept[2].done)
        #expect(fresh.results(for: timed).first?.actualDurationSeconds == 600)
        #expect(fresh.isActive)
        #expect(fresh.completeSet(at: 2, of: bench, reps: 6, weightKg: 100) != nil)
        #expect(fresh.recordSetType(.working, resultId: resultIds[0], at: 0, of: bench)?.setTypeRaw == nil)
        #expect(!old.isActive)                                     // still dead after the new one wrote
        #expect(old.completeSet(at: 1, of: bench, reps: 1, weightKg: 1) == nil)
        #expect(fresh.finish() == .saved)
    }

    // F, G: re-stating the same scope keeps every grant and normal operations.
    @Test(arguments: [WorkoutDataScope.account(UUID()), .guest])
    func reStatingTheSameScopeKeepsTheWorkout(scope: WorkoutDataScope) throws {
        let context = try makeContext()
        let authority = WorkoutScopeAuthority(scope: scope)
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: scope, authority: authority)
        launcher.start()
        let model = try #require(launcher.presented)
        authority.update(scope)
        launcher.configure(context: context, scope: scope, authority: authority)
        #expect(launcher.presented === model)
        let free = model.session
        #expect(free.isActive)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        let timed = try #require(free.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ"))
        #expect(free.addSet(to: bench))
        let done = try #require(free.completeSet(at: 0, of: bench, reps: 10, weightKg: 80, setType: .warmup))
        #expect(free.recordRepsInReserve(2, at: 0, of: bench) != nil)
        #expect(free.recordSetType(.working, resultId: done.id, at: 0, of: bench) != nil)
        #expect(free.skipSet(at: 1, of: bench) != nil)
        #expect(free.removeSet(at: 2, from: bench))
        #expect(free.completeTimedSet(at: 0, of: timed, durationSeconds: 300) != nil)
        #expect(free.moveExercise(from: 1, to: 0))
        #expect(free.finish() == .saved)
    }

    @Test func aSameScopeDiscardStillWorks() throws {
        let context = try makeContext()
        let authority = WorkoutScopeAuthority(scope: .guest)
        let (free, _, _, _) = try recordedWorkout(context, scope: .guest, authority: authority)
        #expect(free.discard())
        #expect(try context.fetch(FetchDescriptor<Session>()).isEmpty)
    }

    // Presentation + ViewModel + stale closure, through the production wiring.
    @Test func aScopeChangeClosesTheScreenAndItsViewModelAndActionsGoNowhere() throws {
        let context = try makeContext()
        let a = UUID(), b = UUID()
        let drafts = FreeWorkoutDraftStore()
        let resolver = WorkoutDataScopeResolver(fixed: .account(a))
        let launcher = FreeWorkoutLauncher(drafts: drafts)
        launcher.configure(context: context, scope: resolver.scope, authority: resolver.authority)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let bench = try #require(model.cards.first?.id)
        let key = FreeWorkoutViewModel.RowKey(stepId: bench, setIndex: 0)
        model.setWeight(80, for: key)
        model.complete(key)
        model.addSet(to: bench)
        let open = FreeWorkoutViewModel.RowKey(stepId: bench, setIndex: 1)
        model.setWeight(60, for: open)
        let staleComplete = { model.complete(open) }                 // an action made while it was open
        let staleDrafts = drafts.drafts(for: model.id)
        let before = try snapshot(model.session, context)

        // The account changes; the screen is still on screen until SwiftUI's
        // next update delivers `onChange`.
        let authority = resolver.authority
        authority.update(.account(b))
        staleComplete()
        model.setWeight(100, for: open)
        model.setRepsInReserve(3, for: key)
        model.skip(open)
        model.addSet(to: bench)
        model.removeSet(key)
        model.removeExercise(bench)
        model.addExercise(exerciseId: "seated_row", title: "シーテッドロー")
        model.finish()
        model.discard()
        #expect(model.finishOutcome == nil)
        #expect(try snapshot(model.session, context) == before)
        #expect(drafts.drafts(for: model.id) == staleDrafts)

        launcher.configure(context: context, scope: .account(b), authority: authority)
        #expect(launcher.presented == nil)

        // B starts its own workout; A's stale action never lands in it.
        launcher.start()
        let other = try #require(launcher.presented)
        #expect(other.id != model.id && other.session.session.ownerAccountID == b)
        other.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        staleComplete()
        model.complete(key)
        #expect(other.session.steps.flatMap { other.session.results(for: $0) }.isEmpty)
        #expect(try snapshot(model.session, context) == before)
        #expect(drafts.drafts(for: other.id).values.allSatisfy { !$0.edited })
    }

    // Two launchers (Training and History) share the app's authority: a
    // workout opened from either is revoked by one scope change.
    @Test func everyLauncherSWorkoutIsRevokedByOneScopeChange() throws {
        let context = try makeContext()
        let a = UUID()
        let authority = WorkoutScopeAuthority(scope: .account(a))
        let training = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        let history = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        training.configure(context: context, scope: .account(a), authority: authority)
        history.configure(context: context, scope: .account(a), authority: authority)
        training.start()
        let first = try #require(training.presented)
        #expect(history.resume(sessionId: first.id))
        let second = try #require(history.presented)
        #expect(second.session !== first.session)

        authority.update(.guest)                                    // before either hears of it

        #expect(!first.session.isActive && !second.session.isActive)
        #expect(first.session.addExercise(exerciseId: "bench_press", title: "ベンチプレス") == nil)
        #expect(second.session.addExercise(exerciseId: "bench_press", title: "ベンチプレス") == nil)
        // An action racing the change sees the authority's scope, not the
        // launcher's stale one: nothing is created under A.
        training.workoutScreenClosed(try #require(training.presented))
        training.start()
        #expect(training.presented?.session.session.ownerAccountID == nil)
        #expect(try context.fetch(FetchDescriptor<Session>()).filter { $0.ownerAccountID == a }.count == 1)
    }
}

@MainActor
extension FreeWorkoutScopeInvalidationTests {

    // A's screen is closed by the scope change; its close callback arriving
    // late must not close B's newly opened screen.
    @Test func aLateCloseFromTheOldScreenLeavesTheNewOneOpen() throws {
        let context = try makeContext()
        let authority = WorkoutScopeAuthority(scope: .account(UUID()))
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: authority.scope, authority: authority)
        launcher.start()
        let old = try #require(launcher.presented)
        // The views' `onClose`, bound to the workout the screen showed.
        let staleClose = { launcher.workoutScreenClosed(old) }

        authority.update(.account(UUID()))
        launcher.configure(context: context, scope: authority.scope, authority: authority)
        launcher.start()
        let current = try #require(launcher.presented)
        #expect(current.id != old.id)

        staleClose()

        #expect(launcher.presented === current)
        launcher.workoutScreenClosed(current)                     // its own close still closes it
        #expect(launcher.presented == nil)
    }
}

@MainActor
extension FreeWorkoutScopeInvalidationTests {

    // A → B → A, then the same stored workout is resumed: the new screen has
    // the old one's session id but is a different screen, and the old one's
    // late close must not close it.
    @Test func aLateCloseFromTheSameResumedSessionLeavesTheNewScreenOpen() throws {
        let context = try makeContext()
        let a = UUID()
        let authority = WorkoutScopeAuthority(scope: .account(a))
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: authority.scope, authority: authority)
        launcher.start()
        let oldModel = try #require(launcher.presented)
        let bench = try #require(oldModel.session.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        #expect(oldModel.session.completeSet(at: 0, of: bench, reps: 10, weightKg: 80, setType: .warmup) != nil)
        #expect(oldModel.session.recordRepsInReserve(2, at: 0, of: bench) != nil)
        try context.save()
        let staleClose = closeAction(launcher, oldModel)

        authority.update(.account(UUID()))
        launcher.configure(context: context, scope: authority.scope, authority: authority)
        authority.update(.account(a))
        launcher.configure(context: context, scope: authority.scope, authority: authority)
        let candidate = try #require(launcher.candidates.first)
        launcher.resume(candidate)
        let newModel = try #require(launcher.presented)
        #expect(oldModel.id == newModel.id)
        #expect(oldModel !== newModel)
        #expect(launcher.presented === newModel)
        let before = try snapshot(newModel.session, context)

        staleClose()
        staleClose()

        #expect(launcher.presented === newModel)
        #expect(newModel.session.isActive)
        #expect(!oldModel.session.isActive)
        #expect(try snapshot(newModel.session, context) == before)
        #expect(newModel.session.results(for: bench).first?.setTypeRaw == "warmup")

        closeAction(launcher, newModel)()                         // its own close still closes it
        #expect(launcher.presented == nil)
        #expect(newModel.session.session.status == .inProgress)  // closing is not finishing
    }

    // No scope change: the screen is closed and the same workout resumed.
    @Test func aLateCloseAfterASameScopeResumeLeavesTheNewScreenOpen() throws {
        let context = try makeContext()
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        let authority = WorkoutScopeAuthority(scope: .guest)
        launcher.configure(context: context, scope: .guest, authority: authority)
        launcher.start()
        let oldModel = try #require(launcher.presented)
        oldModel.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let staleClose = closeAction(launcher, oldModel)
        staleClose()
        #expect(launcher.presented == nil)

        #expect(launcher.resume(sessionId: oldModel.id))
        let newModel = try #require(launcher.presented)
        #expect(newModel !== oldModel && newModel.id == oldModel.id)

        staleClose()

        #expect(launcher.presented === newModel)
        #expect(newModel.session.isActive)
    }
}

@MainActor
extension FreeWorkoutScopeInvalidationTests {
    /// The `onClose` TrainingMoreView and HistoryView hand the screen,
    /// captured when it was shown.
    fileprivate func closeAction(_ launcher: FreeWorkoutLauncher, _ model: FreeWorkoutViewModel) -> () -> Void {
        { launcher.workoutScreenClosed(model) }
    }
}

// MARK: - Set Type controls (PR-C)

/// Free Workout set kinds through the production ViewModel and domain: the
/// open-row draft, logging, changing a logged set, numbering, prefill by
/// working position, and that an action made for one row never lands on
/// another — after removals, re-adds, a close and resume, or a scope change.
@MainActor
struct FreeWorkoutSetTypeControlTests {
    private typealias Key = FreeWorkoutViewModel.RowKey

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        return ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
    }

    private func results(_ context: ModelContext) -> [StepResult] {
        ((try? context.fetch(FetchDescriptor<StepResult>())) ?? []).sorted { $0.setIndex < $1.setIndex }
    }

    /// A finished bench workout in the past, working sets only.
    private func pastBench(_ context: ModelContext, _ sets: [(Double, Int)], owner: UUID? = nil, daysAgo: Double = 2) {
        let date = Date().addingTimeInterval(-daysAgo * 86_400)
        let routine = Routine(name: "胸の日")
        let step = Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: sets.count, repsTarget: 10,
                        restSeconds: 90, exerciseId: "bench_press")
        let session = Session(routineId: routine.id, dayDate: date, startedAt: date, endedAt: date, status: .completed,
                              ownerAccountID: owner)
        context.insert(routine); context.insert(step); context.insert(session)
        for (index, set) in sets.enumerated() {
            StepResultWriter.record(in: context, sessionId: session.id, ownerAccountID: owner, step: step,
                                    setIndex: index, done: true, actualReps: set.1, weightKg: set.0)
        }
        try? context.save()
    }

    private func launcher(_ context: ModelContext, _ drafts: FreeWorkoutDraftStore? = nil,
                          scope: WorkoutDataScope = .guest, authority: WorkoutScopeAuthority? = nil) -> FreeWorkoutLauncher {
        let launcher = FreeWorkoutLauncher(drafts: drafts ?? FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: scope, authority: authority)
        return launcher
    }

    /// A workout with one bench card of `sets` rows.
    /// A workout whose bench rows were there from the start (not added by
    /// the user with ＋): their values come from the last performance by
    /// working position.
    private func plannedBenchWorkout(_ launcher: FreeWorkoutLauncher, sets: Int) throws -> (FreeWorkoutViewModel, UUID) {
        launcher.start()
        let started = try #require(launcher.presented)
        let step = try #require(started.session.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: sets))
        launcher.workoutScreenClosed(started)
        launcher.resume(try #require(launcher.candidates.first { $0.id == started.id }))
        return (try #require(launcher.presented), step.id)
    }

    private func benchWorkout(_ launcher: FreeWorkoutLauncher, sets: Int) throws -> (FreeWorkoutViewModel, UUID) {
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let bench = try #require(model.cards.first?.id)
        for _ in 1..<sets { model.addSet(to: bench) }
        return (model, bench)
    }

    private func rows(_ model: FreeWorkoutViewModel, _ stepId: UUID) -> [FreeWorkoutViewModel.SetRow] {
        model.cards.first { $0.id == stepId }?.rows ?? []
    }

    private func labels(_ model: FreeWorkoutViewModel, _ stepId: UUID) -> [String] {
        rows(model, stepId).map(\.label.shortText)
    }

    private func setType(_ model: FreeWorkoutViewModel, _ type: WorkoutSetType, row index: Int, of stepId: UUID) {
        let row = rows(model, stepId)[index]
        model.setSetType(type, for: row.identity, at: row.key)
    }

    // MARK: numbering (pure)

    @Test func numberingCountsWorkingSetsOnly() {
        func text(_ types: [WorkoutSetType]) -> [String] {
            let labels = SetTypeNumbering.labels(types.enumerated().map { (setIndex: $0.offset, setType: $0.element) })
            return types.indices.map { labels[$0]!.shortText }
        }
        #expect(text([.working, .working, .working]) == ["1", "2", "3"])
        #expect(text([.warmup, .warmup, .working, .working, .working]) == ["W", "W", "1", "2", "3"])
        #expect(text([.working, .warmup, .working, .warmup, .working]) == ["1", "W", "2", "W", "3"])
        // A gap (a set never recorded) keeps "セット N" by setIndex without warm-ups.
        let gap = SetTypeNumbering.labels([(setIndex: 0, setType: .working), (setIndex: 2, setType: .working)])
        #expect(gap[2] == .working(3))
        #expect(SetTypeNumbering.Label.warmup.spokenText == "ウォームアップセット")
        #expect(SetTypeNumbering.Label.working(2).text == "セット 2")
    }

    @Test func numberingFollowsKindChangesSkipsAndRemovals() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 4)
        setType(model, .warmup, row: 0, of: bench)
        #expect(labels(model, bench) == ["W", "1", "2", "3"])
        setType(model, .working, row: 0, of: bench)
        #expect(labels(model, bench) == ["1", "2", "3", "4"])
        setType(model, .warmup, row: 1, of: bench)
        #expect(labels(model, bench) == ["1", "W", "2", "3"])
        // A skipped working set keeps its number; a skipped warm-up stays W.
        model.skip(rows(model, bench)[2].key)
        model.skip(rows(model, bench)[1].key)
        #expect(labels(model, bench) == ["1", "W", "2", "3"])
        #expect(rows(model, bench)[1].state == .skipped)
        #expect(results(context).first { $0.setIndex == 1 }?.setType == .warmup)
        #expect(results(context).first { $0.setIndex == 2 }?.setType == .working)
        model.removeSet(rows(model, bench)[1].key)
        #expect(labels(model, bench) == ["1", "2", "3"])
    }

    @Test func historyNumbersTheSameWayAndLegacyReadsAsBefore() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 4)
        setType(model, .warmup, row: 0, of: bench)
        for row in rows(model, bench) { model.complete(row.key) }
        let shown = labels(model, bench)
        let group = try #require(SessionHistoryPresentation.groupedResults(results: results(context), steps: model.session.steps).first)
        let history = SessionHistoryPresentation.setLabels(group)
        #expect(group.results.map { history[$0.id]!.shortText } == shown)
        #expect(shown == ["W", "1", "2", "3"])
        #expect(SessionHistoryPresentation.setAccessibilityLabel(group.results[0], label: history[group.results[0].id]).hasPrefix("ウォームアップセット、完了"))
        #expect(SessionHistoryPresentation.setAccessibilityLabel(group.results[1], label: history[group.results[1].id]).hasPrefix("セット 1、完了"))

        // Legacy and unknown kinds: "セット N" from setIndex, as before.
        pastBench(context, [(80, 10), (80, 9)])
        let legacy = results(context).filter { $0.sessionId != model.id }
        legacy[1].setTypeRaw = "future_kind"
        let legacyGroup = try #require(SessionHistoryPresentation.groupedResults(results: legacy, steps: []).first)
        let legacyLabels = SessionHistoryPresentation.setLabels(legacyGroup)
        #expect(legacyGroup.results.map { legacyLabels[$0.id]! } == [.working(1), .working(2)])
        #expect(SessionHistoryPresentation.setAccessibilityLabel(legacy[0]) == "セット 1、完了、80キログラム、10回")
        #expect(legacy[1].setTypeRaw == "future_kind")
    }

    // MARK: draft

    @Test func anOpenRowsKindIsADraftOnlyAndIsLoggedWithTheSet() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 3)
        #expect(rows(model, bench).allSatisfy { $0.setType == .working })
        setType(model, .warmup, row: 0, of: bench)
        setType(model, .warmup, row: 1, of: bench)
        #expect(results(context).isEmpty)                    // choosing a kind logs nothing
        #expect(rows(model, bench).allSatisfy { $0.state == .draft })

        model.complete(rows(model, bench)[0].key)            // warm-up complete
        model.skip(rows(model, bench)[1].key)                // warm-up skip
        model.complete(rows(model, bench)[2].key)            // working complete
        let stored = results(context)
        #expect(stored.map(\.setType) == [.warmup, .warmup, .working])
        #expect(stored.map(\.done) == [true, false, true])
        #expect(stored[2].setTypeRaw == nil)                 // working stays nil on disk

        // Finishing never keeps a row whose only change was its kind.
        model.addSet(to: bench)
        setType(model, .warmup, row: 3, of: bench)
        model.finish()
        #expect(model.finishOutcome == .saved)
        #expect(results(context).count == 3)
        #expect(results(context).allSatisfy { $0.plannedSetsAtExecution == 3 })
    }

    @Test func aDoneSetChangesKindKeepingEverythingElseAndReRecordingKeepsIt() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 1)
        let key = rows(model, bench)[0].key
        model.setWeight(80, for: key)
        model.setReps(8, for: key)
        model.complete(key)
        model.setRepsInReserve(2, for: key)
        let before = try #require(results(context).first)
        let id = before.id, owner = before.ownerAccountID, snapshot = before.plannedSetsAtExecution

        setType(model, .warmup, row: 0, of: bench)
        let after = try #require(results(context).first)
        #expect(after.id == id && after.setType == .warmup)
        #expect(after.weightKg == 80 && after.actualReps == 8 && after.repsInReserve == 2 && after.done)
        #expect(after.ownerAccountID == owner && after.plannedSetsAtExecution == snapshot)
        #expect(after.exerciseIdAtExecution == "bench_press")

        model.setWeight(82.5, for: key)                       // re-record: kind kept
        #expect(results(context).first?.setType == .warmup)
        #expect(results(context).first?.repsInReserve == 2)
        // A skipped set offers no kind change.
        model.addSet(to: bench)
        model.skip(rows(model, bench)[1].key)
        #expect(!model.acceptsSetType(rows(model, bench)[1].key))
        setType(model, .warmup, row: 1, of: bench)
        #expect(results(context).first { $0.setIndex == 1 }?.setType == .working)
        // Completing a skipped row keeps its kind (nil = unchanged).
        model.complete(rows(model, bench)[1].key)
        #expect(results(context).first { $0.setIndex == 1 }?.setType == .working)
    }

    @Test func removingARowMovesTheDraftsBelowWithEverythingTheyHold() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 3)
        let c = rows(model, bench)[2]
        setType(model, .warmup, row: 2, of: bench)
        model.setWeight(42.5, for: c.key)
        model.setReps(12, for: c.key)
        model.removeSet(rows(model, bench)[0].key)
        let moved = rows(model, bench)[1]
        #expect(moved.identity == c.identity)
        #expect(moved.setType == .warmup && moved.weightKg == 42.5 && moved.reps == 12)
        #expect(labels(model, bench) == ["1", "W"])
    }

    @Test func closeAndResumeKeepsAnOpenRowsKind() throws {
        let context = try makeContext()
        let drafts = FreeWorkoutDraftStore()
        let launcher = launcher(context, drafts)
        let (model, bench) = try benchWorkout(launcher, sets: 2)
        setType(model, .warmup, row: 1, of: bench)
        launcher.workoutScreenClosed(model)
        let candidate = try #require(launcher.candidates.first)
        launcher.resume(candidate)
        let reopened = try #require(launcher.presented)
        #expect(reopened !== model)
        #expect(labels(reopened, bench) == ["1", "W"])
        #expect(results(context).isEmpty)
    }

    // MARK: identity

    @Test func aStaleActionForARemovedRowNeverReachesTheRowThatMovedUp() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 3)
        // Done B (between A and C), open C.
        model.complete(rows(model, bench)[0].key)
        model.setWeight(70, for: rows(model, bench)[1].key)
        model.complete(rows(model, bench)[1].key)
        model.setRepsInReserve(1, for: rows(model, bench)[1].key)
        let doneB = rows(model, bench)[1]
        model.setWeight(90, for: rows(model, bench)[2].key)
        let openC = rows(model, bench)[2]
        model.removeSet(doneB.key)
        model.setSetType(.warmup, for: doneB.identity, at: doneB.key)   // stale: C is at B's key now
        #expect(rows(model, bench)[1].identity == openC.identity)
        #expect(rows(model, bench)[1].setType == .working && rows(model, bench)[1].weightKg == 90)
        #expect(results(context).allSatisfy { $0.setType == .working })

        // Open row: remove it, then act for it.
        model.addSet(to: bench)
        let openD = rows(model, bench)[2]
        model.removeSet(rows(model, bench)[1].key)                      // C goes, D moves up
        model.setSetType(.warmup, for: openC.identity, at: openC.key)
        #expect(rows(model, bench)[1].identity == openD.identity)
        #expect(rows(model, bench)[1].setType == .working)
        #expect(rows(model, bench)[0].setType == .working)
    }

    @Test func aRowAddedWhereARemovedOneWasIsNewAndWorking() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 2)
        let b = rows(model, bench)[1]
        setType(model, .warmup, row: 1, of: bench)
        model.setWeight(20, for: b.key)
        model.removeSet(b.key)
        model.addSet(to: bench)
        let d = rows(model, bench)[1]
        #expect(d.key == b.key && d.identity != b.identity)
        #expect(d.setType == .working && d.weightKg != 20)
        model.setSetType(.warmup, for: b.identity, at: b.key)
        #expect(rows(model, bench)[1].setType == .working)
    }

    @Test func aRemovedExerciseAndAnotherWorkoutTakeNoStaleAction() throws {
        let context = try makeContext()
        let drafts = FreeWorkoutDraftStore()
        let launcher = launcher(context, drafts)
        let (model, bench) = try benchWorkout(launcher, sets: 1)
        let row = rows(model, bench)[0]
        model.removeExercise(bench)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let next = try #require(model.cards.first)
        model.setSetType(.warmup, for: row.identity, at: row.key)
        model.setSetType(.warmup, for: row.identity, at: next.rows[0].key)
        #expect(next.rows[0].setType == .working && rows(model, next.id)[0].setType == .working)

        // The same action against another workout's screen.
        model.finish()
        launcher.workoutScreenClosed(model)
        let (other, otherBench) = try benchWorkout(launcher, sets: 1)
        other.setSetType(.warmup, for: row.identity, at: Key(stepId: otherBench, setIndex: 0))
        #expect(rows(other, otherBench)[0].setType == .working)
    }

    /// RED on the pre-fix code: a closed screen kept writing into the drafts
    /// the resumed screen of the same workout reads.
    @Test func aClosedScreenOfTheSameWorkoutWritesNothingAfterResume() throws {
        let context = try makeContext()
        let drafts = FreeWorkoutDraftStore()
        let launcher = launcher(context, drafts)
        let (old, bench) = try benchWorkout(launcher, sets: 2)
        let row = rows(old, bench)[1]
        launcher.workoutScreenClosed(old)
        launcher.resume(try #require(launcher.candidates.first))
        let reopened = try #require(launcher.presented)
        let before = drafts.drafts(for: reopened.id)

        old.setWeight(99, for: row.key)
        old.setReps(30, for: row.key)
        old.complete(rows(old, bench)[0].key)
        old.setSetType(.warmup, for: row.identity, at: row.key)
        #expect(drafts.drafts(for: reopened.id) == before)
        #expect(results(context).isEmpty)
        reopened.addSet(to: bench)                                       // rebuild from the store
        #expect(rows(reopened, bench)[1].weightKg != 99 && rows(reopened, bench)[1].reps != 30)
        #expect(rows(reopened, bench).allSatisfy { $0.setType == .working })
        // The new screen works.
        setType(reopened, .warmup, row: 1, of: bench)
        #expect(labels(reopened, bench) == ["1", "W", "2"])
    }

    @Test func aScopeChangeRefusesKindChangesEvenBackOnTheSameAccount() throws {
        let context = try makeContext()
        let a = UUID(), b = UUID()
        let resolver = WorkoutDataScopeResolver(fixed: .account(a))
        let launcher = launcher(context, scope: resolver.scope, authority: resolver.authority)
        let (model, bench) = try benchWorkout(launcher, sets: 2)
        model.complete(rows(model, bench)[0].key)
        let done = rows(model, bench)[0], open = rows(model, bench)[1]
        let draftsBefore = rows(model, bench)
        for scope in [WorkoutDataScope.account(b), .guest, .undetermined, .account(a)] {
            resolver.authority.update(scope)
            model.setSetType(.warmup, for: done.identity, at: done.key)
            model.setSetType(.warmup, for: open.identity, at: open.key)
        }
        #expect(results(context).allSatisfy { $0.setType == .working })
        #expect(rows(model, bench) == draftsBefore)
        // guest → account: a guest workout's actions die too.
        let guestResolver = WorkoutDataScopeResolver(fixed: .guest)
        let guestLauncher = self.launcher(try makeContext(), scope: .guest, authority: guestResolver.authority)
        let (guest, gBench) = try benchWorkout(guestLauncher, sets: 1)
        let gRow = rows(guest, gBench)[0]
        guestResolver.authority.update(.account(a))
        guest.setSetType(.warmup, for: gRow.identity, at: gRow.key)
        #expect(rows(guest, gBench)[0].setType == .working)
    }

    // MARK: prefill

    /// RED on the pre-fix code: a working row took the warm-up above it, and
    /// the previous working sets were matched by physical position.
    @Test func workingRowsPrefillByWorkingPositionAndWarmupsGetNoWorkingValues() throws {
        let context = try makeContext()
        pastBench(context, [(80, 10), (80, 8), (77.5, 10)])
        let (model, bench) = try plannedBenchWorkout(launcher(context), sets: 6)
        let step = try #require(model.session.steps.first)
        model.session.completeSet(at: 0, of: step, reps: 15, weightKg: 20, setType: .warmup)
        model.session.completeSet(at: 1, of: step, reps: 10, weightKg: 40, setType: .warmup)
        model.setReps(10, for: rows(model, bench)[5].key)                // any action rebuilds the rows
        let values = rows(model, bench).map { ($0.weightKg, $0.reps) }
        #expect(values[2] == (80, 10))
        #expect(values[3] == (80, 8))
        #expect(values[4] == (77.5, 10))
        #expect(values[5] == (77.5, 10))                                // past the end: the last one
    }

    @Test func openWarmupRowsShowNoWorkingDefaultsAndManualValuesStay() throws {
        let context = try makeContext()
        pastBench(context, [(80, 10), (80, 8), (77.5, 10)])
        let (model, bench) = try plannedBenchWorkout(launcher(context), sets: 4)
        // Working-only: the old physical rule.
        #expect(rows(model, bench).map(\.weightKg) == [80, 80, 77.5, 77.5])
        // Untouched → warm-up: working defaults removed.
        setType(model, .warmup, row: 0, of: bench)
        #expect(rows(model, bench)[0].weightKg == nil && rows(model, bench)[0].reps == FreeWorkoutSession.defaultRepsTarget)
        // Later working rows follow their new working position.
        #expect(rows(model, bench)[1...3].map(\.weightKg) == [80, 80, 77.5])
        #expect(rows(model, bench)[1...3].map(\.reps) == [10, 8, 10])
        // Manual values stay through kind changes; only the untouched field follows.
        let second = rows(model, bench)[1].key
        model.setWeight(80, for: second)                                 // typed, equal to the default
        setType(model, .warmup, row: 1, of: bench)
        #expect(rows(model, bench)[1].weightKg == 80)                    // manual weight kept
        #expect(rows(model, bench)[1].reps == FreeWorkoutSession.defaultRepsTarget) // auto reps left with the kind
        setType(model, .working, row: 1, of: bench)
        #expect(rows(model, bench)[1].weightKg == 80 && rows(model, bench)[1].reps == 10)
        let third = rows(model, bench)[2].key
        model.setWeight(20, for: third)
        model.setReps(15, for: third)
        setType(model, .warmup, row: 2, of: bench)
        #expect(rows(model, bench)[2].weightKg == 20 && rows(model, bench)[2].reps == 15)
        setType(model, .working, row: 2, of: bench)
        #expect(rows(model, bench)[2].weightKg == 20 && rows(model, bench)[2].reps == 15)
        // Warm-up → working on an untouched row takes its working default.
        setType(model, .working, row: 0, of: bench)
        #expect(rows(model, bench)[0].weightKg == 80 && rows(model, bench)[0].reps == 10)
        // Removing a row above moves the working position of untouched rows.
        setType(model, .warmup, row: 0, of: bench)
        model.removeSet(rows(model, bench)[0].key)
        #expect(rows(model, bench)[0].weightKg == 80)                    // manual (row 1 before)
        #expect(rows(model, bench)[2].weightKg == 77.5)
    }

    @Test func doneSetsNeverChangeWhenRowsAboveChangeKind() throws {
        let context = try makeContext()
        pastBench(context, [(80, 10), (60, 8)])
        let (model, bench) = try plannedBenchWorkout(launcher(context), sets: 2)
        model.complete(rows(model, bench)[1].key)
        model.setRepsInReserve(3, for: rows(model, bench)[1].key)
        let done = try #require(results(context).first { $0.sessionId == model.id })
        setType(model, .warmup, row: 0, of: bench)
        #expect(done.weightKg == 60 && done.actualReps == 8 && done.repsInReserve == 3 && done.setType == .working)
        #expect(rows(model, bench)[1].label == .working(1))
    }

    @Test func noPreviousMeansNoInventedWeightAndNewRowsAreWorking() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 2)
        setType(model, .warmup, row: 1, of: bench)
        model.addSet(to: bench)
        #expect(rows(model, bench).map(\.weightKg) == [nil, nil, nil])
        #expect(rows(model, bench)[2].setType == .working)              // not inherited from the warm-up above
    }

    // MARK: compatibility

    @Test func timedRowsHaveNoKindAndNumberAsBefore() throws {
        let context = try makeContext()
        let launcher = launcher(context)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミル")
        let tread = try #require(model.cards.first?.id)
        model.addSet(to: tread)
        let row = rows(model, tread)[0]
        #expect(!model.acceptsSetType(row.key))
        model.setSetType(.warmup, for: row.identity, at: row.key)
        #expect(labels(model, tread) == ["1", "2"])
        model.setDuration(DurationEntry(totalSeconds: 600), for: row.key)
        model.complete(row.key)
        let stored = try #require(results(context).first)
        #expect(stored.actualDurationSeconds == 600 && stored.setTypeRaw == nil && stored.actualReps == nil)
    }

    @Test func bodyweightAndAssistedKeepTheirLoadSemantics() throws {
        for id in ["pull_up_bar", "assisted_pull_up"] {
            let context = try makeContext()
            let launcher = launcher(context)
            launcher.start()
            let model = try #require(launcher.presented)
            model.addExercise(exerciseId: id, title: id)
            let card = try #require(model.cards.first)
            let key = card.rows[0].key
            #expect(model.acceptsSetType(key))
            setType(model, .warmup, row: 0, of: card.id)
            model.setWeight(10, for: key)
            model.complete(key)
            let stored = try #require(results(context).first)
            #expect(stored.setType == .warmup && stored.weightKg == 10)
        }
    }

    // MARK: actual complete / skip / finish integration

    @Test func aRealWorkoutWithAWorkingSkipNeverEarnsAnIncrease() throws {
        let context = try makeContext()
        let launcher = launcher(context)
        let (model, bench) = try benchWorkout(launcher, sets: 6)
        setType(model, .warmup, row: 0, of: bench)
        setType(model, .warmup, row: 1, of: bench)
        func log(_ i: Int, _ kg: Double, _ reps: Int) {
            let key = rows(model, bench)[i].key
            model.setWeight(kg, for: key); model.setReps(reps, for: key); model.complete(key)
        }
        log(0, 20, 15)
        model.skip(rows(model, bench)[1].key)                             // warm-up skip
        log(2, 80, 10)
        log(3, 80, 10)
        model.skip(rows(model, bench)[4].key)                             // working skip
        // row 5: untouched, never logged
        model.finish()
        #expect(model.finishOutcome == .saved)
        let stored = results(context)
        #expect(stored.map(\.setType) == [.warmup, .warmup, .working, .working, .working])
        #expect(stored.map(\.done) == [true, false, true, true, false])
        #expect(stored.allSatisfy { $0.plannedSetsAtExecution == 5 })     // trimmed to the logged rows

        let step = try #require(model.session.steps.first)
        let previous = try #require(PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
            steps: [step], sessions: [model.session.session], results: stored))
        #expect(previous.plannedSetCount == 3 && previous.sets.count == 2)
        let suggestion = ProgressionRule.suggest(previous: previous, baselineReps: 10, expectedSets: 3,
                                                 allowsRepProgression: true, allowsWeightProgression: true)
        #expect(suggestion?.kind == .holdWeight && suggestion?.suggestedWeightKg == 80)
        let insight = WorkoutProgressQuery.exerciseInsights(steps: [step], sessions: [model.session.session], results: stored).first
        #expect(insight?.latestReps == [10, 10] && insight?.personalBestReps == 10)
        let summary = try #require(model.completion)
        #expect(summary.completedSetCount == 3 && summary.totalReps == 35 && summary.totalVolumeKg == 1_900)
    }

    @Test func aRealWorkoutWithAllWorkingSetsDoneMatchesAWorkingOnlyOne() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 7)
        for i in 0..<3 { setType(model, .warmup, row: i, of: bench) }
        func log(_ i: Int, _ kg: Double, _ reps: Int) {
            let key = rows(model, bench)[i].key
            model.setWeight(kg, for: key); model.setReps(reps, for: key); model.complete(key)
        }
        log(0, 20, 15); log(1, 40, 10)
        model.skip(rows(model, bench)[2].key)
        log(3, 80, 10); log(4, 80, 10); log(5, 80, 10)
        model.finish()
        let stored = results(context)
        #expect(stored.count == 6 && stored.allSatisfy { $0.plannedSetsAtExecution == 6 })
        let step = try #require(model.session.steps.first)
        let previous = try #require(PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
            steps: [step], sessions: [model.session.session], results: stored))
        #expect(previous.plannedSetCount == 3 && previous.sets.count == 3 && previous.uniformWeightKg == 80)
        let mixed = ProgressionRule.suggest(previous: previous, baselineReps: 10, expectedSets: 3,
                                            allowsRepProgression: true, allowsWeightProgression: true)
        let workingOnly = ProgressionRule.suggest(previous: PreviousPerformance(date: previous.date, setReps: [10, 10, 10],
                                                                                setWeightsKg: [80, 80, 80], plannedSetCount: 3),
                                                  baselineReps: 10, expectedSets: 3,
                                                  allowsRepProgression: true, allowsWeightProgression: true)
        #expect(mixed == workingOnly && mixed?.suggestedWeightKg == 82.5)
        let summary = try #require(model.completion)
        #expect(summary.completedSetCount == 5 && summary.totalReps == 55 && summary.totalVolumeKg == 3_100)
    }
}

// MARK: - Free Workout rest timer (Rest Timer PR-1)

@MainActor
private final class RestNotificationSpy: RunnerNotificationManaging {
    var status: UNAuthorizationStatus = .authorized
    var holdAuthorization = false
    var heldAuthorization: [(UNAuthorizationStatus) -> Void] = []
    var holdScheduleCompletion = false
    var heldScheduleCompletions: [() -> Void] = []
    private(set) var pending: [String: Date] = [:]
    private(set) var scheduleCount = 0
    private(set) var removed: [String] = []

    func getAuthorizationStatus(completion: @escaping (UNAuthorizationStatus) -> Void) {
        if holdAuthorization { heldAuthorization.append(completion) } else { completion(status) }
    }
    func scheduleRestNotification(deadline: Date, identifier: String, completion: @escaping () -> Void) {
        pending[identifier] = deadline
        scheduleCount += 1
        if holdScheduleCompletion { heldScheduleCompletions.append(completion) } else { completion() }
    }
    func removeNotification(identifier: String) {
        pending[identifier] = nil
        removed.append(identifier)
    }
}

/// The rest store's expiry arming, held so a test fires it when it wants.
@MainActor
private final class RestExpiryQueue {
    var armed: [(delay: TimeInterval, fire: @MainActor () -> Void)] = []
    /// The app's lifecycle as the store hears it: switching posts the same
    /// notifications UIKit does, at the test clock's current time.
    let lifecycle = NotificationCenter()
    var appActive = true {
        didSet {
            guard appActive != oldValue else { return }
            lifecycle.post(name: appActive ? UIApplication.didBecomeActiveNotification : UIApplication.willResignActiveNotification, object: nil)
        }
    }
    private(set) var feedbackCount = 0
    func schedule(_ delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) { armed.append((delay, fire)) }
    func feedback() { feedbackCount += 1 }
    /// Fires everything armed so far, oldest first.
    func fireAll() {
        let pending = armed
        armed = []
        for entry in pending { entry.fire() }
    }
}

@MainActor
private final class RestClock {
    var now = Date(timeIntervalSince1970: 2_000_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// Lets the store's `Task { @MainActor }` hops run.
@MainActor
private func settle() async {
    for _ in 0..<10 { await Task.yield() }
}

struct RestCountdownTests {
    private let t0 = Date(timeIntervalSince1970: 2_000_000_000)

    @Test func countsDownFromTheDeadlineAndNeverBelowZero() throws {
        let c = try #require(RestCountdown(seconds: 120, now: t0))
        #expect(c.remainingSeconds(now: t0) == 120)
        #expect(c.remainingSeconds(now: t0.addingTimeInterval(0.4)) == 120)   // rounds up
        #expect(c.remainingSeconds(now: t0.addingTimeInterval(119.5)) == 1)
        #expect(!c.isExpired(now: t0.addingTimeInterval(119.5)))
        #expect(c.isExpired(now: t0.addingTimeInterval(120)))
        #expect(c.remaining(now: t0.addingTimeInterval(86_400 * 365)) == 0)   // a long time later
        #expect(c.remaining(now: t0.addingTimeInterval(-30)) == 150)          // before start: still bounded by the deadline
    }

    @Test func adjustingMovesOnlyTheDeadlineAndNeverRevivesAFinishedRest() throws {
        let c = try #require(RestCountdown(seconds: 120, now: t0))
        let later = t0.addingTimeInterval(30)
        let plus = c.adjusted(by: 15, now: later)
        #expect(plus.remainingSeconds(now: later) == 105)
        #expect(plus.initialDuration == 120 && plus.startedAt == t0)
        let minus = plus.adjusted(by: -15, now: later)
        #expect(minus.remainingSeconds(now: later) == 90)
        let nearEnd = t0.addingTimeInterval(110)
        #expect(c.adjusted(by: -15, now: nearEnd).isExpired(now: nearEnd))    // below 15 s: to 0
        let over = t0.addingTimeInterval(200)
        #expect(c.adjusted(by: 15, now: over).isExpired(now: over))           // a late +15 does nothing
        let capped = c.adjusted(by: 10_000, now: t0)
        #expect(capped.remaining(now: t0) == RestCountdown.maximumSeconds)
    }

    @Test func fractionStaysWithinZeroAndOneThroughAdjustments() throws {
        let c = try #require(RestCountdown(seconds: 120, now: t0))
        #expect(c.fractionRemaining(now: t0) == 1)
        #expect(c.fractionRemaining(now: t0.addingTimeInterval(60)) == 0.5)
        #expect(c.fractionRemaining(now: t0.addingTimeInterval(500)) == 0)
        let plus = c.adjusted(by: 15, now: t0)                                // +15 at the very start
        #expect(plus.fractionRemaining(now: t0) == 1)
        let mid = t0.addingTimeInterval(60)
        let extended = c.adjusted(by: 15, now: mid)                            // 75 left of 135
        #expect(abs(extended.fractionRemaining(now: mid) - 75.0 / 135.0) < 1e-9)
        #expect(c.fractionRemaining(now: t0.addingTimeInterval(-10)) == 1)
    }

    @Test func invalidDurationsStartNothing() {
        #expect(RestCountdown(seconds: 0, now: t0) == nil)
        #expect(RestCountdown(seconds: -30, now: t0) == nil)
        #expect(RestCountdown(seconds: .max, now: t0)?.initialDuration == RestCountdown.maximumSeconds)
    }
}

@MainActor
struct FreeWorkoutRestTimerTests {
    private typealias Key = FreeWorkoutViewModel.RowKey

    private struct Fixture {
        let context: ModelContext
        let clock: RestClock
        let spy: RestNotificationSpy
        let store: RestTimerStore
        let drafts: FreeWorkoutDraftStore
        let launcher: FreeWorkoutLauncher
        let resolver: WorkoutDataScopeResolver?
        let expiry: RestExpiryQueue
    }

    private func fixture(scope: WorkoutDataScope = .guest, withAuthority: Bool = false, enabled: Bool = true) throws -> Fixture {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let clock = RestClock(), spy = RestNotificationSpy(), drafts = FreeWorkoutDraftStore(), expiry = RestExpiryQueue()
        let store = RestTimerStore(notifications: spy, notificationsEnabled: { enabled }, now: { clock.now },
                                   lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                                   scheduleExpiry: { expiry.schedule($0, $1) })
        let launcher = FreeWorkoutLauncher(drafts: drafts, restTimers: store)
        let resolver = withAuthority ? WorkoutDataScopeResolver(fixed: scope) : nil
        // As the app does it (ContentView): the store follows the authority.
        if let resolver { store.observe(resolver.authority) }
        launcher.configure(context: context, scope: scope, authority: resolver?.authority)
        return Fixture(context: context, clock: clock, spy: spy, store: store, drafts: drafts, launcher: launcher, resolver: resolver, expiry: expiry)
    }

    private func bench(_ fx: Fixture, sets: Int = 3, exerciseId: String = "bench_press") throws -> (FreeWorkoutViewModel, UUID) {
        if fx.launcher.presented == nil { fx.launcher.start() }
        let model = try #require(fx.launcher.presented)
        model.addExercise(exerciseId: exerciseId, title: exerciseId)
        let stepId = try #require(model.cards.last?.id)
        for _ in 1..<sets { model.addSet(to: stepId) }
        return (model, stepId)
    }

    private func key(_ model: FreeWorkoutViewModel, _ stepId: UUID, _ index: Int) -> Key {
        model.cards.first { $0.id == stepId }!.rows[index].key
    }

    private var identifierPrefix: String { "freeWorkoutRest." }

    // MARK: auto-start

    @Test func aFirstCompletionStartsARestAtTheStepsRest() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        let step = try #require(model.session.steps.first)
        #expect(step.restSeconds == FreeWorkoutSession.defaultRestSeconds && step.restSeconds == 120)
        #expect(model.activeRest == nil)
        model.complete(key(model, b, 0))
        let rest = try #require(model.activeRest)
        #expect(rest.sessionId == model.id && rest.countdown.remainingSeconds(now: fx.clock.now) == 120)
        await settle()
        #expect(fx.spy.pending[RestTimerStore.notificationIdentifier(for: model.id)] == rest.countdown.deadline)
        #expect(RestTimerStore.notificationIdentifier(for: model.id).hasPrefix(identifierPrefix))
    }

    @Test func warmupSkippedThenDoneAndTimedCompletionsStartARest() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        let warm = model.cards[0].rows[0]
        model.setSetType(.warmup, for: warm.identity, at: warm.key)
        model.complete(warm.key)
        let first = try #require(model.activeRest?.token)
        model.skip(key(model, b, 1))
        #expect(model.activeRest?.token == first)                        // skip starts nothing
        model.complete(key(model, b, 1))                                  // skipped → done
        let second = try #require(model.activeRest?.token)
        #expect(second != first)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミル")
        let tread = try #require(model.cards.last)
        model.complete(tread.rows[0].key)                                 // no duration: refused
        #expect(model.activeRest?.token == second)
        model.setDuration(DurationEntry(totalSeconds: 300), for: tread.rows[0].key)
        model.complete(tread.rows[0].key)
        #expect(model.activeRest?.token != second)
    }

    @Test func editsOfALoggedSetAndOtherActionsNeverStartOrRestartARest() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        let k0 = key(model, b, 0)
        model.complete(k0)
        let rest = try #require(model.activeRest)
        await settle()
        let schedules = fx.spy.scheduleCount
        model.complete(k0)                                                // duplicate tap on a done set
        model.setWeight(82.5, for: k0)                                    // re-record
        model.setReps(8, for: k0)
        model.setRepsInReserve(2, for: k0)
        let done = model.cards[0].rows[0]
        model.setSetType(.warmup, for: done.identity, at: done.key)
        model.setWeight(60, for: key(model, b, 1))                        // open row edit
        model.addSet(to: b)
        model.removeSet(key(model, b, 3))
        await settle()
        #expect(model.activeRest == rest)
        #expect(fx.spy.scheduleCount == schedules)
    }

    @Test func aZeroRestStepAndARefusedCompletionStartNothing() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        try #require(model.session.steps.first).restSeconds = 0
        model.complete(key(model, b, 0))
        #expect(model.activeRest == nil && fx.store.rest == nil)
        // A revoked session's complete is refused by the domain: no rest.
        let k1 = key(model, b, 1)
        model.session.revoke()
        model.complete(k1)
        #expect(fx.store.rest == nil)
    }

    // MARK: PR-2

    @Test func aZeroRestCompletionEndsTheRunningRestAndItsNotification() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let running = try #require(model.activeRest)
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        #expect(fx.spy.pending[id] != nil)
        model.setRestSeconds(0, for: b)
        #expect(model.activeRest == running)                              // a setting never touches the running rest
        model.complete(key(model, b, 1))                                  // a real completion with no rest
        await settle()
        #expect(model.activeRest == nil && fx.store.rest == nil)
        #expect(fx.spy.pending[id] == nil)
        #expect(!fx.store.adjust(by: 15, sessionId: model.id, token: running.token))
        // Re-recording a done set is not a completion: nothing ends.
        model.setRestSeconds(120, for: b)
        model.complete(key(model, b, 2))
        let next = try #require(model.activeRest)
        model.setRestSeconds(0, for: b)
        model.complete(key(model, b, 1))                                  // already done
        #expect(model.activeRest == next)
    }

    @Test func aRefusedZeroRestCompletionLeavesTheRestAlone() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let running = try #require(fx.store.rest)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミル")
        let tread = try #require(model.cards.last)
        model.setRestSeconds(0, for: tread.id)
        model.complete(tread.rows[0].key)                                 // no duration: refused by the domain
        #expect(fx.store.rest == running)
    }

    @Test func theExercisesRestSettingIsForTheNextRestsOnly() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        #expect(model.cards[0].restSeconds == 120)
        model.complete(key(model, b, 0))
        let running = try #require(model.activeRest)
        model.setRestSeconds(60, for: b)
        #expect(model.cards[0].restSeconds == 60)
        #expect(model.activeRest == running)
        #expect(running.countdown.remainingSeconds(now: fx.clock.now) == 120)
        model.complete(key(model, b, 1))
        #expect(model.activeRest?.countdown.remainingSeconds(now: fx.clock.now) == 60)
        // Only the presets; anything else is refused and changes nothing.
        model.setRestSeconds(45, for: b)
        model.setRestSeconds(-1, for: b)
        model.setRestSeconds(900, for: b)
        #expect(model.cards[0].restSeconds == 60)
        for preset in [0, 60, 90, 120, 180] {
            model.setRestSeconds(preset, for: b)
            #expect(model.cards[0].restSeconds == preset)
        }
        // ±15 changes the rest, never the setting.
        model.setRestSeconds(90, for: b)
        model.complete(key(model, b, 2))
        let rest = try #require(model.activeRest)
        model.adjustRest(by: 15, token: rest.token)
        #expect(model.cards[0].restSeconds == 90)
        #expect(model.session.steps.first?.restSeconds == 90)
        // A revoked screen cannot change it.
        model.session.revoke()
        model.setRestSeconds(180, for: b)
        #expect(model.session.steps.first?.restSeconds == 90)
    }

    @Test func aRestEndsAtItsDeadlineAndSoundsOnlyInTheForegroundOnTime() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        #expect(fx.expiry.armed.last?.delay == 120)
        fx.clock.advance(120)
        fx.expiry.fireAll()
        #expect(fx.store.rest == nil)                                     // the entry, not only the bar
        #expect(fx.expiry.feedbackCount == 1)
        #expect(fx.spy.pending[id] != nil)                                // left for the system to deliver
        // In the background the notification speaks; the app stays silent.
        model.complete(key(model, b, 1))
        fx.expiry.appActive = false
        fx.clock.advance(120)
        fx.expiry.fireAll()
        #expect(fx.store.rest == nil && fx.expiry.feedbackCount == 1)
        // Back minutes after a rest ran out: ended, but no late beep.
        fx.expiry.appActive = true
        model.complete(key(model, b, 2))
        fx.clock.advance(400)
        fx.expiry.fireAll()
        #expect(fx.store.rest == nil && fx.expiry.feedbackCount == 1)
    }

    @Test func anOlderArmingNeverEndsANewerOrAdjustedRest() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let first = try #require(model.activeRest)
        model.adjustRest(by: 15, token: first.token)                      // re-arms for 135
        fx.clock.advance(120)
        let stale = fx.expiry.armed.removeFirst()                         // armed for the old deadline
        stale.fire()
        #expect(model.activeRest?.token == first.token)
        #expect(fx.expiry.feedbackCount == 0)
        model.complete(key(model, b, 1))                                  // a new rest
        let second = try #require(model.activeRest)
        fx.clock.advance(15)
        fx.expiry.armed.removeFirst().fire()                              // the adjusted first rest's
        #expect(model.activeRest == second && fx.expiry.feedbackCount == 0)
        // Fired early (a clock that moved back): it waits again.
        fx.expiry.armed.removeFirst().fire()
        #expect(model.activeRest == second && fx.expiry.armed.count == 1)
        // +15 after the end never revives it.
        fx.clock.advance(120)
        fx.expiry.fireAll()
        #expect(fx.store.rest == nil)
        #expect(!fx.store.adjust(by: 15, sessionId: model.id, token: second.token))
    }

    // MARK: PR-2 fix — natural expiry and feedback

    @Test func aNaturalExpiryLeavesTheNotificationForTheSystemToDeliver() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        let deadline = try #require(fx.spy.pending[id])
        fx.clock.advance(120)
        fx.expiry.fireAll()
        await settle()
        #expect(fx.store.rest == nil)
        #expect(fx.spy.pending[id] == deadline)                           // not taken back
    }

    @Test func aManualEndStillCancelsTheNotification() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let rest = try #require(model.activeRest)
        await settle()
        model.finishRest(token: rest.token)
        await settle()
        #expect(fx.spy.pending[RestTimerStore.notificationIdentifier(for: model.id)] == nil)
    }

    @Test func aBackgroundOrInactiveExpiryKeepsTheNotificationAndStaysSilent() async throws {
        for phase in ["background", "inactive"] {
            let fx = try fixture()
            let (model, b) = try bench(fx)
            model.complete(key(model, b, 0))
            await settle()
            let id = RestTimerStore.notificationIdentifier(for: model.id)
            fx.clock.advance(100)
            fx.expiry.appActive = false                                   // resigned before the deadline
            fx.clock.advance(20)
            fx.expiry.fireAll()
            await settle()
            #expect(fx.spy.pending[id] != nil, "\(phase)")
            #expect(fx.expiry.feedbackCount == 0, "\(phase)")
        }
    }

    @Test func aRestThatEndsInTheForegroundSoundsOnce() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        fx.clock.advance(120)
        fx.expiry.fireAll()
        fx.expiry.fireAll()
        #expect(fx.expiry.feedbackCount == 1)
    }

    @Test func comingBackJustAfterABackgroundExpiryDoesNotSound() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        fx.clock.advance(60)
        fx.expiry.appActive = false
        fx.clock.advance(60.5)                                            // the deadline passes in the background
        fx.expiry.appActive = true                                        // back within a second
        fx.expiry.fireAll()                                               // the suspended expiry runs now
        #expect(fx.store.rest == nil)
        #expect(fx.expiry.feedbackCount == 0)
    }

    @Test func inactiveAcrossTheDeadlineDoesNotSound() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        fx.clock.advance(119)
        fx.expiry.appActive = false                                       // e.g. Control Center pulled down
        fx.clock.advance(1.5)
        fx.expiry.appActive = true
        fx.expiry.fireAll()
        #expect(fx.expiry.feedbackCount == 0)
    }

    @Test func comingBackBeforeTheDeadlineSoundsAtTheDeadline() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        fx.expiry.appActive = false
        fx.clock.advance(60)
        fx.expiry.appActive = true                                        // back well before it ends
        fx.clock.advance(60)
        fx.expiry.fireAll()
        #expect(fx.expiry.feedbackCount == 1)
    }

    @Test func aLateScheduleAnswerAfterANaturalExpiryNeverTakesTheNotificationBack() async throws {
        let fx = try fixture()
        fx.spy.holdScheduleCompletion = true
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        #expect(fx.spy.pending[id] != nil)
        fx.clock.advance(120)
        fx.expiry.fireAll()                                               // natural end
        for completion in fx.spy.heldScheduleCompletions { completion() }
        fx.spy.heldScheduleCompletions = []
        await settle()
        #expect(fx.spy.pending[id] != nil)
    }

    @Test func aNewRestAfterANaturalExpiryOwnsItsNotificationAndOldArmingsAreInert() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        await settle()
        fx.clock.advance(120)
        let staleA = fx.expiry.armed
        fx.expiry.armed = []
        for entry in staleA { entry.fire() }                              // A ends naturally
        model.complete(key(model, b, 1))                                  // B in the same workout
        let restB = try #require(model.activeRest)
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        #expect(fx.spy.pending[id] == restB.countdown.deadline)
        for entry in staleA { entry.fire() }                              // A's armings again
        await settle()
        #expect(model.activeRest == restB)
        #expect(fx.spy.pending[id] == restB.countdown.deadline)
        #expect(fx.expiry.feedbackCount == 1)                             // A's only
    }

    // MARK: PR-2 fix — scope observation and Home resume

    @Test func everyAuthorityChangeEndsTheRestEvenABToAInOneGo() async throws {
        let a = UUID(), other = UUID()
        let fx = try fixture(scope: .account(a), withAuthority: true)
        let authority = try #require(fx.resolver?.authority)
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let rest = try #require(fx.store.rest)
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        fx.launcher.workoutScreenClosed(model)
        authority.update(.account(a))                                     // the same scope: kept
        #expect(fx.store.rest == rest)
        // A → B → A with nothing in between: no view, no launcher, no revalidate.
        authority.update(.account(other))
        authority.update(.account(a))
        await settle()
        #expect(fx.store.rest == nil)
        #expect(fx.spy.pending[id] == nil)
        #expect(!fx.store.adjust(by: 15, sessionId: model.id, token: rest.token))
        fx.clock.advance(200)
        fx.expiry.fireAll()                                               // its expiry arming is inert
        #expect(fx.expiry.feedbackCount == 0 && fx.store.rest == nil)
    }

    @Test func aNotificationLeftByANaturalEndGoesWithTheScopeOrTheWorkout() async throws {
        let a = UUID()
        let fx = try fixture(scope: .account(a), withAuthority: true)
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        fx.clock.advance(120)
        fx.expiry.fireAll()
        #expect(fx.spy.pending[id] != nil)                                // left for the system
        fx.resolver?.authority.update(.guest)
        #expect(fx.spy.pending[id] == nil)                                // another scope: taken back

        let fx2 = try fixture()
        let (model2, b2) = try bench(fx2)
        model2.complete(key(model2, b2, 0))
        await settle()
        let id2 = RestTimerStore.notificationIdentifier(for: model2.id)
        fx2.clock.advance(120)
        fx2.expiry.fireAll()
        fx2.store.revalidate(scope: .guest)                               // same scope: left alone
        #expect(fx2.spy.pending[id2] != nil)
        model2.discard()                                                  // its workout ends: taken back
        #expect(fx2.spy.pending[id2] == nil)
    }

    @Test func homeResumesOnlyTheRestItShowed() async throws {
        let a = UUID()
        let fx = try fixture(scope: .account(a), withAuthority: true)
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let shownA = try #require(fx.store.currentRest())
        fx.launcher.workoutScreenClosed(model)
        #expect(fx.launcher.presented == nil)
        #expect(fx.launcher.resumeRest(shownA))                           // the rest it showed: opens it
        let reopened = try #require(fx.launcher.presented)
        #expect(reopened.id == model.id)
        // Replaced by B: the pill drawn for A opens nothing.
        reopened.complete(key(reopened, b, 1))
        fx.launcher.workoutScreenClosed(reopened)
        #expect(!fx.launcher.resumeRest(shownA))
        #expect(fx.launcher.presented == nil)
        // Ended at its deadline: B's pill opens nothing either.
        let shownB = try #require(fx.store.currentRest())
        fx.clock.advance(121)
        #expect(!fx.launcher.resumeRest(shownB))
        // A → B → A: an old pill never opens anything.
        let reopened2 = try #require({ fx.launcher.resume(sessionId: model.id); return fx.launcher.presented }())
        reopened2.complete(key(reopened2, b, 2))
        let shownC = try #require(fx.store.currentRest())
        fx.launcher.workoutScreenClosed(reopened2)
        fx.resolver?.authority.update(.account(UUID()))
        fx.resolver?.authority.update(.account(a))
        fx.launcher.configure(context: fx.context, scope: .account(a), authority: fx.resolver?.authority)
        #expect(!fx.launcher.resumeRest(shownC))
        #expect(fx.launcher.presented == nil)
    }

    @Test func homeDoesNotResumeADiscardedWorkoutsRest() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let shown = try #require(fx.store.currentRest())
        model.discard()
        fx.launcher.workoutScreenClosed(model)
        #expect(fx.store.rest == nil)
        #expect(!fx.launcher.resumeRest(shown))
        #expect(fx.launcher.presented == nil)
    }

    @Test func homeSeesAnyWorkoutsRestButOnlyWhileItIsTheScopes() throws {
        let owner = UUID()
        let fx = try fixture(scope: .account(owner), withAuthority: true)
        let (model, b) = try bench(fx)
        #expect(fx.store.currentRest() == nil)
        model.complete(key(model, b, 0))
        let rest = try #require(fx.store.currentRest())
        #expect(rest.sessionId == model.id && rest.exerciseTitle == "bench_press")
        #expect(fx.store.activeRest(for: UUID()) == nil)                  // another workout's screen shows nothing
        fx.resolver?.authority.update(.account(UUID()))                         // the scope changes, nobody calls anything yet
        #expect(fx.store.currentRest() == nil)
    }

    @Test func aScopeChangeEndsTheRestWithNoWorkoutScreenAtAll() async throws {
        // The app-level observer's call (ContentView → `revalidate`), with no
        // launcher configured again and the workout screen closed.
        let a = UUID(), b2 = UUID()
        let fx = try fixture(scope: .account(a), withAuthority: true)
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let rest = try #require(fx.store.rest)
        await settle()
        fx.launcher.workoutScreenClosed(model)
        #expect(fx.store.rest == rest)                                    // a close keeps it
        fx.store.revalidate(scope: .account(a))                           // the same scope again keeps it
        #expect(fx.store.rest == rest)
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        fx.resolver?.authority.update(.account(b2))
        fx.store.revalidate(scope: .account(b2))
        await settle()
        #expect(fx.store.rest == nil)
        #expect(fx.spy.pending[id] == nil)
        fx.resolver?.authority.update(.account(a))
        fx.store.revalidate(scope: .account(a))
        #expect(fx.store.currentRest() == nil)
        #expect(!fx.store.adjust(by: 15, sessionId: model.id, token: rest.token))
        #expect(!fx.store.finish(sessionId: model.id, token: rest.token))
    }

    @Test func theRestSummaryKeepsThisRestApartFromTheSetting() throws {
        let t0 = Date(timeIntervalSince1970: 2_000_000_000)
        let c = try #require(RestCountdown(seconds: 120, now: t0))
        #expect(FreeWorkoutRestBar.restSummary(c) == "この休憩 02:00")
        #expect(FreeWorkoutRestBar.restSummary(c.adjusted(by: 15, now: t0.addingTimeInterval(60))).hasPrefix("この休憩 02:00（+"))
        #expect(FreeWorkoutRestBar.restSummary(c.adjusted(by: -15, now: t0.addingTimeInterval(10))).hasPrefix("この休憩 02:00（−"))
    }

    @Test func aNewCompletionReplacesTheRestAndItsNotification() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let first = try #require(model.activeRest)
        await settle()
        fx.clock.advance(40)
        model.complete(key(model, b, 1))
        let second = try #require(model.activeRest)
        await settle()
        #expect(second.token != first.token)
        #expect(second.countdown.deadline == fx.clock.now.addingTimeInterval(120))
        #expect(fx.spy.pending[RestTimerStore.notificationIdentifier(for: model.id)] == second.countdown.deadline)
        #expect(!fx.store.adjust(by: 15, sessionId: model.id, token: first.token))
        #expect(!fx.store.finish(sessionId: model.id, token: first.token))
        #expect(model.activeRest == second)
    }

    // MARK: controls

    @Test func plusMinusAndFinishTouchOnlyTheCurrentRest() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let token = try #require(model.activeRest?.token)
        let stepRest = try #require(model.session.steps.first).restSeconds
        fx.clock.advance(20)
        model.adjustRest(by: 15, token: token)
        #expect(model.activeRest?.countdown.remainingSeconds(now: fx.clock.now) == 115)
        model.adjustRest(by: -15, token: token)
        #expect(model.activeRest?.countdown.remainingSeconds(now: fx.clock.now) == 100)
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        #expect(fx.spy.pending[id] == fx.clock.now.addingTimeInterval(100))
        #expect(try #require(model.session.steps.first).restSeconds == stepRest)   // not persisted
        // Another session's or a made-up token changes nothing.
        let before = fx.store.rest
        #expect(!fx.store.adjust(by: 15, sessionId: UUID(), token: token))
        model.adjustRest(by: 15, token: UUID())
        #expect(fx.store.rest == before)
        // −15 under 15 s ends it.
        fx.clock.advance(90)
        model.adjustRest(by: -15, token: token)
        #expect(model.activeRest == nil && fx.store.rest == nil)
        #expect(fx.spy.pending[id] == nil)
        // A finished rest takes no more actions.
        model.adjustRest(by: 15, token: token)
        model.finishRest(token: token)
        #expect(fx.store.rest == nil)
    }

    @Test func finishingEarlyCancelsTheNotification() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        await settle()
        let token = try #require(model.activeRest?.token)
        model.finishRest(token: token)
        #expect(model.activeRest == nil)
        #expect(fx.spy.pending.isEmpty)
    }

    @Test func aRestThatRanOutIsOverAndComesBackNeither() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let token = try #require(model.activeRest?.token)
        fx.clock.advance(121)                                             // e.g. while in the background
        #expect(model.activeRest == nil)
        model.adjustRest(by: 15, token: token)
        #expect(model.activeRest == nil)
        model.appDidBecomeActive()
        #expect(fx.store.rest == nil)
    }

    // MARK: lifecycle

    @Test func closeKeepsTheRestResumeShowsItAndTheOldScreenCannotTouchIt() throws {
        let fx = try fixture()
        let (old, b) = try bench(fx)
        old.complete(key(old, b, 0))
        let rest = try #require(old.activeRest)
        fx.launcher.workoutScreenClosed(old)
        #expect(fx.store.rest == rest)                                    // closing is not ending
        fx.launcher.resume(try #require(fx.launcher.candidates.first))
        let reopened = try #require(fx.launcher.presented)
        #expect(reopened.activeRest == rest)
        old.adjustRest(by: 15, token: rest.token)
        old.finishRest(token: rest.token)
        #expect(fx.store.rest == rest)
        fx.launcher.workoutScreenClosed(old)                              // a late close of the old screen
        #expect(fx.launcher.presented === reopened && fx.store.rest == rest)
        reopened.adjustRest(by: 15, token: rest.token)
        #expect(fx.store.rest?.countdown.remainingSeconds(now: fx.clock.now) == 135)
    }

    @Test func finishAndDiscardEndTheRestButAnOlderWorkoutsCleanupDoesNot() async throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        await settle()
        model.finish()
        #expect(model.finishOutcome == .saved && fx.store.rest == nil && fx.spy.pending.isEmpty)
        fx.launcher.workoutScreenClosed(model)

        let (second, b2) = try bench(fx)
        second.complete(key(second, b2, 0))
        let rest = try #require(second.activeRest)
        fx.store.endRest(of: model.id)                                    // the finished workout's late cleanup
        #expect(fx.store.rest == rest)
        second.discard()
        #expect(fx.store.rest == nil)
    }

    @Test func discardingFromTheCardEndsThatWorkoutsRest() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        fx.launcher.workoutScreenClosed(model)
        fx.launcher.discard(try #require(fx.launcher.candidates.first))
        #expect(fx.store.rest == nil)
    }

    @Test func aScopeChangeEndsTheRestForGoodAndTheSameScopeKeepsIt() async throws {
        let a = UUID(), b = UUID()
        let changes: [(WorkoutDataScope, WorkoutDataScope)] = [
            (.account(a), .account(b)), (.account(a), .guest), (.guest, .account(b)),
            (.account(a), .undetermined), (.guest, .undetermined),
        ]
        for (from, to) in changes {
            let fx = try fixture(scope: from, withAuthority: true)
            let (model, s) = try bench(fx)
            model.complete(key(model, s, 0))
            let rest = try #require(model.activeRest)
            await settle()
            fx.launcher.configure(context: fx.context, scope: from, authority: fx.resolver?.authority)
            #expect(fx.store.rest == rest)                                // re-stating the scope keeps it
            fx.resolver?.authority.update(to)
            #expect(model.activeRest == nil)                              // hidden at once
            fx.launcher.configure(context: fx.context, scope: to, authority: fx.resolver?.authority)
            #expect(fx.store.rest == nil, "\(from) → \(to)")
            #expect(fx.spy.pending.isEmpty)
            #expect(!fx.store.adjust(by: 15, sessionId: model.id, token: rest.token))
        }
        // A → B → A: the old rest stays dead.
        let fx = try fixture(scope: .account(a), withAuthority: true)
        let (model, s) = try bench(fx)
        model.complete(key(model, s, 0))
        let rest = try #require(model.activeRest)
        fx.resolver?.authority.update(.account(b))
        fx.resolver?.authority.update(.account(a))
        #expect(fx.store.activeRest(for: model.id) == nil)
        #expect(!fx.store.adjust(by: 15, sessionId: model.id, token: rest.token))
        #expect(!fx.store.finish(sessionId: model.id, token: rest.token))
    }

    // MARK: notifications

    @Test func notificationsFollowSettingsAndPermissionWhileTheTimerRuns() async throws {
        let off = try fixture(enabled: false)
        let (m1, b1) = try bench(off)
        m1.complete(key(m1, b1, 0))
        await settle()
        #expect(m1.activeRest != nil && off.spy.pending.isEmpty)

        let denied = try fixture()
        denied.spy.status = .denied
        let (m2, b2) = try bench(denied)
        m2.complete(key(m2, b2, 0))
        await settle()
        #expect(m2.activeRest != nil && denied.spy.pending.isEmpty)
    }

    @Test func aLateAuthorizationAnswerNeverSchedulesForAnOlderRest() async throws {
        let fx = try fixture()
        fx.spy.holdAuthorization = true
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        let token = try #require(model.activeRest?.token)
        model.adjustRest(by: 15, token: token)
        model.adjustRest(by: 15, token: token)
        let deadline = try #require(model.activeRest?.countdown.deadline)
        for answer in fx.spy.heldAuthorization { answer(.authorized) }
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        #expect(fx.spy.pending[id] == deadline)
        #expect(fx.spy.scheduleCount == 1)                                 // only the latest one

        // Finished before the answer comes back: nothing scheduled.
        fx.spy.heldAuthorization = []
        model.complete(key(model, b, 1))
        model.finishRest(token: try #require(model.activeRest?.token))
        for answer in fx.spy.heldAuthorization { answer(.authorized) }
        await settle()
        #expect(fx.spy.pending[id] == nil)
    }

    @Test func aScheduleThatCompletesAfterTheRestEndedIsTakenBack() async throws {
        let fx = try fixture()
        fx.spy.holdScheduleCompletion = true
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        await settle()
        let id = RestTimerStore.notificationIdentifier(for: model.id)
        #expect(fx.spy.pending[id] != nil)
        model.finishRest(token: try #require(model.activeRest?.token))
        // The add that raced with the cancel comes back late.
        for done in fx.spy.heldScheduleCompletions { done() }
        await settle()
        #expect(fx.spy.pending[id] == nil)
    }

    // MARK: performance isolation

    @Test func readingTheRestNeverPublishesSavesOrRebuildsRows() throws {
        let fx = try fixture()
        let (model, b) = try bench(fx)
        model.complete(key(model, b, 0))
        try fx.context.save()
        let cards = model.cards
        var publishes = 0
        let sink = fx.store.objectWillChange.sink { publishes += 1 }
        for _ in 0..<60 {
            fx.clock.advance(1)
            _ = model.activeRest?.countdown.remainingSeconds(now: fx.clock.now)
        }
        sink.cancel()
        #expect(publishes == 0)
        #expect(!fx.context.hasChanges)
        #expect(model.cards == cards)
    }
}

// MARK: - Rest notification concurrency (#272)

/// A notification center whose answers the test releases. It runs none of
/// the manager's logic: generation, reconcile and the stores' revision
/// checks are the production code under test.
///
/// An `add` is held. `apply` is the center storing it in its pending list,
/// and `complete` is its callback. A test sequences the two separately and
/// across requests in any order, because the real center's work and its
/// callbacks are not tied to the order of the calls. A callback always
/// comes at or after its own apply; that is the one ordering it keeps.
@MainActor
final class ControlledNotificationCenter: RestNotificationCenter {
    struct HeldAdd {
        let request: UNNotificationRequest
        var applied = false
        let completion: (Error?) -> Void
    }
    struct AddFailed: Error {}

    var status: UNAuthorizationStatus = .authorized
    var holdAuthorization = false
    private(set) var heldAuthorization: [(UNAuthorizationStatus) -> Void] = []
    private(set) var held: [HeldAdd] = []
    private(set) var pending: [String: UNNotificationRequest] = [:]
    private(set) var addCount = 0

    func requestAuthorization(completion: @escaping (Bool) -> Void) { completion(true) }

    func authorizationStatus(completion: @escaping (UNAuthorizationStatus) -> Void) {
        if holdAuthorization { heldAuthorization.append(completion) } else { completion(status) }
    }

    func add(_ request: UNNotificationRequest, completion: @escaping (Error?) -> Void) {
        addCount += 1
        held.append(HeldAdd(request: request, completion: completion))
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        for identifier in identifiers { pending[identifier] = nil }
    }

    func removeAllPendingNotificationRequests() { pending.removeAll() }

    /// When set, each pending-list read is held: its list is what was pending
    /// at the call, and `resolveFetch` delivers it later — as a list the real
    /// center read some time ago and answers with now.
    var holdFetches = false
    private(set) var heldFetches: [(requests: [UNNotificationRequest], completion: ([UNNotificationRequest]) -> Void)] = []
    private(set) var fetchCount = 0

    func pendingNotificationRequests(completion: @escaping ([UNNotificationRequest]) -> Void) {
        fetchCount += 1
        let snapshot = pending.keys.sorted().compactMap { pending[$0] }
        if holdFetches { heldFetches.append((snapshot, completion)) } else { completion(snapshot) }
    }

    func resolveFetch(_ index: Int = 0) {
        // A read the test expected that never happened is a failure, not a crash.
        guard heldFetches.indices.contains(index) else {
            Issue.record("No held fetch at \(index): \(heldFetches.count) held")
            return
        }
        let fetch = heldFetches.remove(at: index)
        fetch.completion(fetch.requests)
    }

    /// A request in the center that no add of this process made: left by an
    /// earlier launch, or another feature's.
    func seed(_ identifier: String, at date: Date) {
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        pending[identifier] = UNNotificationRequest(identifier: identifier, content: .init(),
                                                    trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false))
    }

    func resolveAuthorization(at index: Int = 0) {
        guard heldAuthorization.indices.contains(index) else {
            Issue.record("No held authorization at \(index): \(heldAuthorization.count) held")
            return
        }
        heldAuthorization.remove(at: index)(status)
    }

    /// The trigger date a request was built with: second precision, as
    /// `UNCalendarNotificationTrigger` holds it. Not a delivery time.
    static func fireDate(of request: UNNotificationRequest) -> Date? {
        guard let trigger = request.trigger as? UNCalendarNotificationTrigger else { return nil }
        return Calendar.current.date(from: trigger.dateComponents)
    }

    func pendingDate(_ identifier: String) -> Date? {
        pending[identifier].flatMap(Self.fireDate)
    }

    /// The held add for `identifier` whose trigger is at `date`.
    func heldIndex(_ identifier: String, at date: Date) -> Int? {
        held.firstIndex { $0.request.identifier == identifier && Self.fireDate(of: $0.request) == date }
    }

    /// The center stores held add `index`, replacing any pending request with
    /// its identifier, and does not answer yet.
    func apply(_ index: Int) {
        held[index].applied = true
        pending[held[index].request.identifier] = held[index].request
    }

    /// Answers held add `index`. Success stores it first if `apply` has not;
    /// a failure stores nothing.
    func complete(_ index: Int, failing: Bool = false) {
        guard held.indices.contains(index) else {
            Issue.record("No held add at \(index): \(held.count) held")
            return
        }
        let add = held.remove(at: index)
        if !add.applied && !failing { pending[add.request.identifier] = add.request }
        add.completion(failing ? AddFailed() : nil)
    }
}

@MainActor
@Suite struct RestNotificationConcurrencyTests {
    private final class Switch { var on = true }

    private struct Fixture {
        let center: ControlledNotificationCenter
        let manager: NotificationManager
        let store: RestTimerStore
        let clock: RestClock
        let expiry: RestExpiryQueue
        let authority: WorkoutScopeAuthority
        let notifications: Switch
    }

    /// One manager, store, center and clock per test: nothing shared.
    private func fixture(scope: WorkoutDataScope = .guest) -> Fixture {
        let center = ControlledNotificationCenter()
        let manager = NotificationManager(center: center)
        let clock = RestClock(), expiry = RestExpiryQueue(), notifications = Switch()
        let store = RestTimerStore(notifications: manager, notificationsEnabled: { notifications.on }, now: { clock.now },
                                   lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                                   scheduleExpiry: { expiry.schedule($0, $1) })
        let authority = WorkoutScopeAuthority(scope: scope)
        store.observe(authority)
        return Fixture(center: center, manager: manager, store: store, clock: clock, expiry: expiry,
                       authority: authority, notifications: notifications)
    }

    private func id(_ session: UUID) -> String { RestTimerStore.notificationIdentifier(for: session) }

    /// Answers every held add, oldest first, letting each answer's follow-ups
    /// (a reconcile, a store re-schedule) run and be answered too. Returns how
    /// many answers that took; a loop would hit `limit`.
    @discardableResult
    private func drain(_ fx: Fixture, limit: Int = 20) async -> Int {
        var answers = 0
        await settle()
        while !fx.center.held.isEmpty && answers < limit {
            fx.center.complete(0)
            answers += 1
            await settle()
        }
        return answers
    }

    private enum Step: CustomTestStringConvertible {
        case apply(Int), complete(Int)
        var testDescription: String {
            switch self {
            case let .apply(n): "apply\(n)"
            case let .complete(n): "complete\(n)"
            }
        }
    }

    /// Runs `steps` over the requests whose trigger dates are `dates`, by
    /// date rather than by position, since positions shift as adds answer.
    private func run(_ steps: [Step], _ fx: Fixture, _ identifier: String, dates: [Date]) async throws {
        for step in steps {
            switch step {
            case let .apply(n):
                fx.center.apply(try #require(fx.center.heldIndex(identifier, at: dates[n])))
            case let .complete(n):
                fx.center.complete(try #require(fx.center.heldIndex(identifier, at: dates[n])))
                await settle()
            }
        }
    }

    // MARK: same-session replacement

    /// Every order the center may apply and answer A's (0) and B's (1) adds.
    private static let replacementOrders: [[Step]] = [
        [.complete(1), .complete(0)],                         // B answers first, A late
        [.complete(0), .complete(1)],                         // in call order
        [.apply(0), .apply(1), .complete(1), .complete(0)],
        [.apply(1), .apply(0), .complete(1), .complete(0)],   // the center keeps A last
        [.apply(1), .apply(0), .complete(0), .complete(1)],
    ]

    @Test(arguments: replacementOrders)
    private func aReplacedRestsLateAddNeverOutlivesTheNewRest(order: [Step]) async throws {
        let fx = fixture()
        let session = UUID()
        _ = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        let a = try #require(fx.store.rest).countdown.deadline
        #expect(fx.center.held.count == 1)                                 // A's add in flight
        fx.clock.advance(10)
        let tokenB = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 90))
        await settle()
        let restB = try #require(fx.store.rest)
        let b = restB.countdown.deadline
        try await run(order, fx, id(session), dates: [a, b])
        let answers = await drain(fx)
        #expect(answers < 20)
        #expect(fx.center.pending.count == 1)
        #expect(fx.center.pendingDate(id(session)) == b)
        #expect(fx.center.held.isEmpty)
        #expect(fx.store.rest == restB && fx.store.rest?.token == tokenB)
    }

    // MARK: ±15 in a row

    private static let adjustmentOrders: [[Int]] = [
        [3, 2, 1, 0],          // newest first
        [0, 1, 2, 3],
        [1, 3, 0, 2],
        [2, 0, 3, 1],
    ]

    @Test(arguments: adjustmentOrders)
    func onlyTheLastAdjustmentsDeadlineStaysPending(order: [Int]) async throws {
        let fx = fixture()
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        for delta in [15, 15, -15] {
            #expect(fx.store.adjust(by: delta, sessionId: session, token: token))
            await settle()
        }
        let final = try #require(fx.store.rest)
        #expect(final.token == token)
        #expect(final.countdown.deadline == fx.clock.now.addingTimeInterval(135))
        #expect(fx.center.held.count == 4)
        // Answer the four adds in `order`, each by its position among the
        // four as made; the second +15 and the −15 share a date.
        var handles: [HeldAddHandle] = fx.center.held.indices.map { HeldAddHandle(position: $0) }
        for position in order {
            let index = try #require(handles.firstIndex { $0.position == position })
            fx.center.complete(index)
            handles.remove(at: index)
            await settle()
        }
        let answers = await drain(fx)
        #expect(answers < 20)
        #expect(fx.center.pending.count == 1)
        #expect(fx.center.pendingDate(id(session)) == final.countdown.deadline)
        #expect(fx.store.rest == final)
    }

    private struct HeldAddHandle { let position: Int }

    // MARK: manual end

    @Test func aLateAddAfterAManualEndBringsNothingBack() async throws {
        let fx = fixture()
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        #expect(fx.center.held.count == 1)
        #expect(fx.store.finish(sessionId: session, token: token))
        fx.center.complete(0)                                              // the center stores it now
        let answers = await drain(fx)
        #expect(answers < 20)
        #expect(fx.center.pending.isEmpty)
        #expect(fx.store.rest == nil)
        #expect(!fx.store.adjust(by: 15, sessionId: session, token: token))
        fx.clock.advance(200)
        fx.expiry.fireAll()
        #expect(fx.expiry.feedbackCount == 0)
    }

    @Test func minusFifteenToZeroWithAnAddInFlightLeavesNothing() async throws {
        let fx = fixture()
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 10))
        await settle()
        #expect(fx.store.adjust(by: -15, sessionId: session, token: token))
        #expect(fx.store.rest == nil)
        fx.center.apply(0)
        fx.center.complete(0)
        await drain(fx)
        #expect(fx.center.pending.isEmpty)
        #expect(fx.expiry.feedbackCount == 0)
    }

    // MARK: scope change

    private static let scopeChanges: [[WorkoutDataScope]] = [
        [.account(otherAccount)],
        [.guest],
        [.undetermined],
        [.account(otherAccount), .account(firstAccount)],
    ]
    private static let firstAccount = UUID()
    private static let otherAccount = UUID()

    @Test(arguments: scopeChanges)
    func aLateAddAfterAScopeChangeBringsNothingBack(changes: [WorkoutDataScope]) async throws {
        let fx = fixture(scope: .account(Self.firstAccount))
        let session = UUID()
        let grant = try #require(fx.authority.grant(forOwner: Self.firstAccount))
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: Self.firstAccount, grant: grant, seconds: 120))
        await settle()
        #expect(fx.center.held.count == 1)
        for scope in changes { fx.authority.update(scope) }               // the production observer path
        #expect(fx.store.rest == nil)
        fx.center.complete(0)
        await drain(fx)
        #expect(fx.center.pending.isEmpty)
        #expect(!fx.store.adjust(by: 15, sessionId: session, token: token))
    }

    @Test func aLateAddFromTheOldAccountLeavesTheNewAccountsRestAlone() async throws {
        let fx = fixture(scope: .account(Self.firstAccount))
        let old = UUID(), new = UUID()
        _ = try #require(fx.store.start(sessionId: old, ownerAccountID: Self.firstAccount,
                                        grant: fx.authority.grant(forOwner: Self.firstAccount), seconds: 120))
        await settle()
        fx.authority.update(.account(Self.otherAccount))
        _ = try #require(fx.store.start(sessionId: new, ownerAccountID: Self.otherAccount,
                                        grant: fx.authority.grant(forOwner: Self.otherAccount), seconds: 60))
        await settle()
        let newDeadline = try #require(fx.store.rest).countdown.deadline
        fx.center.complete(1)                                              // the new rest's add
        await settle()
        fx.center.complete(0)                                              // the old one, late
        await drain(fx)
        #expect(fx.center.pending.keys.sorted() == [id(new)])
        #expect(fx.center.pendingDate(id(new)) == newDeadline)
    }

    // MARK: natural end and the lingering notification

    @Test func aLateAddAfterANaturalEndStaysAndIsNotMadeAgain() async throws {
        let fx = fixture()
        let session = UUID()
        _ = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        let deadline = try #require(fx.store.rest).countdown.deadline
        fx.clock.advance(120)
        fx.expiry.fireAll()
        #expect(fx.store.rest == nil)
        fx.center.complete(0)                                              // answers after the end
        await drain(fx)
        #expect(fx.center.pendingDate(id(session)) == deadline)            // the system's to deliver
        #expect(fx.center.addCount == 1)                                   // not scheduled again
        #expect(fx.expiry.feedbackCount == 1)                              // foreground, on time: once
    }

    @Test func aNewRestInTheSameSessionAfterANaturalEndKeepsItsOwnNotification() async throws {
        let fx = fixture()
        let session = UUID()
        _ = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        let first = try #require(fx.store.rest).countdown.deadline
        fx.clock.advance(120)
        fx.expiry.fireAll()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 90))
        await settle()
        let second = try #require(fx.store.rest).countdown.deadline
        fx.center.complete(try #require(fx.center.heldIndex(id(session), at: second)))
        await settle()
        fx.center.complete(try #require(fx.center.heldIndex(id(session), at: first)))  // the old one, late
        await drain(fx)
        #expect(fx.center.pendingDate(id(session)) == second)
        #expect(fx.store.rest?.token == token)
    }

    @Test func anotherSessionsRestAfterANaturalEndLeavesTheFirstNotificationToTheSystem() async throws {
        let fx = fixture()
        let first = UUID(), second = UUID()
        _ = try #require(fx.store.start(sessionId: first, ownerAccountID: nil, grant: nil, seconds: 60))
        await settle()
        let firstDeadline = try #require(fx.store.rest).countdown.deadline
        fx.clock.advance(60)
        fx.expiry.fireAll()
        _ = try #require(fx.store.start(sessionId: second, ownerAccountID: nil, grant: nil, seconds: 90))
        await settle()
        let secondDeadline = try #require(fx.store.rest).countdown.deadline
        fx.center.complete(try #require(fx.center.heldIndex(id(second), at: secondDeadline)))
        await settle()
        fx.center.complete(0)                                              // the first one's, late
        await drain(fx)
        #expect(fx.center.pendingDate(id(first)) == firstDeadline)
        #expect(fx.center.pendingDate(id(second)) == secondDeadline)
    }

    private enum AfterNaturalEnd: String, CaseIterable { case scopeChange, workoutEnded }

    @Test(arguments: AfterNaturalEnd.allCases)
    private func aLingeringNotificationTakenBackStaysGoneWhenItsAddAnswersLate(after: AfterNaturalEnd) async throws {
        let fx = fixture(scope: .account(Self.firstAccount))
        let session = UUID()
        _ = try #require(fx.store.start(sessionId: session, ownerAccountID: Self.firstAccount,
                                        grant: fx.authority.grant(forOwner: Self.firstAccount), seconds: 120))
        await settle()
        fx.center.apply(0)                                                 // stored, not answered
        fx.clock.advance(120)
        fx.expiry.fireAll()
        #expect(fx.center.pending[id(session)] != nil)
        switch after {
        case .scopeChange: fx.authority.update(.guest)
        case .workoutEnded: fx.store.endRest(of: session)
        }
        #expect(fx.center.pending.isEmpty)
        fx.center.complete(0)
        await drain(fx)
        #expect(fx.center.pending.isEmpty)
        #expect(fx.center.addCount == 1)
    }

    @Test func manyRestsInARowLeaveOneNotificationAndNoWork() async throws {
        let fx = fixture()
        let session = UUID()
        var last: Date?
        for _ in 0..<12 {
            _ = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 30))
            await settle()
            last = fx.store.rest?.countdown.deadline
            await drain(fx)
            fx.clock.advance(30)
            fx.expiry.fireAll()                                            // each ends naturally
        }
        #expect(fx.center.pending.count == 1)
        #expect(fx.center.pendingDate(id(session)) == last)
        #expect(fx.center.held.isEmpty)
        fx.store.endRest(of: session)                                      // the workout ends
        #expect(fx.center.pending.isEmpty)
    }

    // MARK: several workouts' lingering notifications

    /// Starts a rest for `session` and lets it end at its deadline; its add
    /// is held, applied or answered as `add` says. Returns the deadline.
    private enum HeldAdd { case held, applied, answered }
    private func naturallyEndedRest(_ fx: Fixture, _ session: UUID, seconds: Int = 60, owner: UUID? = nil,
                                    add: HeldAdd = .held) async throws -> Date {
        _ = try #require(fx.store.start(sessionId: session, ownerAccountID: owner,
                                        grant: owner.flatMap { fx.authority.grant(forOwner: $0) }, seconds: seconds))
        await settle()
        let deadline = try #require(fx.store.rest).countdown.deadline
        let index = try #require(fx.center.heldIndex(id(session), at: deadline))
        switch add {
        case .held: break
        case .applied: fx.center.apply(index)
        case .answered:
            fx.center.complete(index)
            await settle()
        }
        fx.clock.advance(TimeInterval(seconds))
        fx.expiry.fireAll()
        #expect(fx.store.rest == nil)
        return deadline
    }

    @Test func aLateAddAfterTwoWorkoutsEndedNaturallyKeepsBothNotifications() async throws {
        let fx = fixture()
        let a = UUID(), b = UUID()
        let aDeadline = try await naturallyEndedRest(fx, a)
        let bDeadline = try await naturallyEndedRest(fx, b, seconds: 90, add: .answered)
        fx.center.complete(try #require(fx.center.heldIndex(id(a), at: aDeadline)))   // A's, after B ended too
        let answers = await drain(fx)
        #expect(answers < 20)
        #expect(fx.center.pendingDate(id(a)) == aDeadline)
        #expect(fx.center.pendingDate(id(b)) == bDeadline)
        #expect(fx.center.addCount == 2)
    }

    /// `backAgain`: the scope goes to another account and straight back, in
    /// one run loop turn.
    @Test(arguments: [false, true])
    func aScopeChangeTakesBackEveryLingeringNotificationOfTheOldScope(backAgain: Bool) async throws {
        let fx = fixture(scope: .account(Self.firstAccount))
        let a = UUID(), b = UUID()
        _ = try await naturallyEndedRest(fx, a, owner: Self.firstAccount, add: .applied)
        _ = try await naturallyEndedRest(fx, b, seconds: 90, owner: Self.firstAccount, add: .applied)
        #expect(Set(fx.center.pending.keys) == [id(a), id(b)])
        fx.authority.update(.account(Self.otherAccount))
        if backAgain { fx.authority.update(.account(Self.firstAccount)) }
        #expect(fx.center.pending.isEmpty)
        let owner = backAgain ? Self.firstAccount : Self.otherAccount
        let c = UUID()
        _ = try #require(fx.store.start(sessionId: c, ownerAccountID: owner,
                                        grant: fx.authority.grant(forOwner: owner), seconds: 120))
        await settle()
        let cDeadline = try #require(fx.store.rest).countdown.deadline
        let answers = await drain(fx)                                      // A's and B's answer late, then C's
        #expect(answers < 20)
        #expect(fx.center.pending.keys.sorted() == [id(c)])
        #expect(fx.center.pendingDate(id(c)) == cDeadline)
        #expect(fx.center.addCount == 3)
    }

    @Test func endingOneWorkoutTakesBackOnlyItsLingeringNotification() async throws {
        let fx = fixture()
        let a = UUID(), b = UUID()
        _ = try await naturallyEndedRest(fx, a, add: .applied)
        let bDeadline = try await naturallyEndedRest(fx, b, seconds: 90, add: .applied)
        fx.store.endRest(of: a)                                            // A finished or discarded
        #expect(fx.center.pending.keys.sorted() == [id(b)])
        let answers = await drain(fx)                                      // A's add answers late
        #expect(answers < 20)
        #expect(fx.center.pending.keys.sorted() == [id(b)])
        #expect(fx.center.pendingDate(id(b)) == bDeadline)
        fx.store.endRest(of: b)
        #expect(fx.center.pending.isEmpty)
    }

    @Test(arguments: [false, true])
    func threeWorkoutsEndingNaturallyKeepEveryNotificationWhateverTheAnswerOrder(newestFirst: Bool) async throws {
        let fx = fixture()
        let sessions = [UUID(), UUID(), UUID()]
        var deadlines: [Date] = []
        for (n, session) in sessions.enumerated() {
            deadlines.append(try await naturallyEndedRest(fx, session, seconds: 60 + 30 * n))
        }
        #expect(fx.center.held.count == 3)
        var answers = 0
        while !fx.center.held.isEmpty && answers < 20 {
            fx.center.complete(newestFirst ? fx.center.held.count - 1 : 0)
            answers += 1
            await settle()
        }
        #expect(answers == 3)                                              // nothing re-added or taken back
        for (session, deadline) in zip(sessions, deadlines) {
            #expect(fx.center.pendingDate(id(session)) == deadline)
        }
        #expect(fx.center.addCount == 3)
    }

    @Test func aWorkoutsNextRestDropsOnlyItsOwnLingeringEntry() async throws {
        let fx = fixture()
        let a = UUID(), b = UUID()
        let aDeadline = try await naturallyEndedRest(fx, a, add: .answered)
        _ = try await naturallyEndedRest(fx, b, add: .answered)
        let token = try #require(fx.store.start(sessionId: b, ownerAccountID: nil, grant: nil, seconds: 30))
        await settle()
        let bNext = try #require(fx.store.rest).countdown.deadline
        await drain(fx)
        #expect(fx.center.pendingDate(id(a)) == aDeadline)                 // A's still the system's
        #expect(fx.center.pendingDate(id(b)) == bNext)
        #expect(fx.store.rest?.token == token)
        fx.store.endRest(of: a)                                            // and still this store's to take back
        #expect(fx.center.pending.keys.sorted() == [id(b)])
    }

    // MARK: notifications turned off mid-flight

    private enum TurnedOff: String, CaseIterable {
        case beforeTheAddIsApplied, beforeTheAddAnswers, duringAReconcile, withLingeringNotifications
    }

    /// As the Settings switch does it: the stores read the switch, the
    /// manager takes every pending request back.
    @Test(arguments: TurnedOff.allCases)
    private func notificationsTurnedOffMidFlightLeaveNothingAndTheTimerRuns(when: TurnedOff) async throws {
        let fx = fixture()
        if when == .withLingeringNotifications {
            _ = try await naturallyEndedRest(fx, UUID(), add: .answered)
            _ = try await naturallyEndedRest(fx, UUID(), add: .held)
        }
        let feedback = fx.expiry.feedbackCount
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        var deadline = try #require(fx.store.rest).countdown.deadline
        switch when {
        case .beforeTheAddIsApplied, .withLingeringNotifications: break
        case .beforeTheAddAnswers: fx.center.apply(try #require(fx.center.heldIndex(id(session), at: deadline)))
        case .duringAReconcile:
            #expect(fx.store.adjust(by: 15, sessionId: session, token: token))
            await settle()
            deadline = try #require(fx.store.rest).countdown.deadline
            fx.center.complete(0)                                          // stale: the manager re-adds
            await settle()
            #expect(fx.center.held.count == 2)
        }
        fx.notifications.on = false
        fx.manager.removeAllPending()
        #expect(fx.center.pending.isEmpty)
        let answers = await drain(fx)
        #expect(answers < 20)
        #expect(fx.center.pending.isEmpty)
        #expect(fx.store.rest?.token == token)
        #expect(fx.store.rest?.countdown.deadline == deadline)
        #expect(fx.expiry.feedbackCount == feedback)
    }

    // MARK: slow authorization

    @Test(arguments: [false, true])
    func anOlderAuthorizationAnswerSchedulesNothingForAReplacedRest(newestFirst: Bool) async throws {
        let fx = fixture()
        fx.center.holdAuthorization = true
        let session = UUID()
        _ = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        fx.clock.advance(5)
        _ = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 60))
        let b = try #require(fx.store.rest).countdown.deadline
        #expect(fx.center.heldAuthorization.count == 2)
        fx.center.resolveAuthorization(at: newestFirst ? 1 : 0)
        await settle()
        fx.center.resolveAuthorization()
        await drain(fx)
        #expect(fx.center.addCount == 1)
        #expect(fx.center.pendingDate(id(session)) == b)
    }

    @Test func anAnswerForAnAdjustmentUndoneBackToTheSameDeadlineAddsNothingExtra() async throws {
        let fx = fixture()
        fx.center.holdAuthorization = true
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        let deadline = try #require(fx.store.rest).countdown.deadline
        #expect(fx.store.adjust(by: 15, sessionId: session, token: token))
        #expect(fx.store.adjust(by: -15, sessionId: session, token: token)) // back to the same deadline
        #expect(fx.center.heldAuthorization.count == 3)
        for _ in 0..<3 {
            fx.center.resolveAuthorization()
            await settle()
        }
        await drain(fx)
        #expect(fx.center.addCount == 1)                                   // only the newest answer adds
        #expect(fx.center.pendingDate(id(session)) == deadline)
    }

    private enum DuringAuthorization: String, CaseIterable {
        case manualEnd, scopeChange, deadlinePassed, notificationsTurnedOff
    }

    @Test(arguments: DuringAuthorization.allCases)
    private func anAuthorizationAnswerForARestThatChangedSchedulesNothing(during: DuringAuthorization) async throws {
        let fx = fixture(scope: .account(Self.firstAccount))
        fx.center.holdAuthorization = true
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: Self.firstAccount,
                                                grant: fx.authority.grant(forOwner: Self.firstAccount), seconds: 120))
        switch during {
        case .manualEnd: fx.store.finish(sessionId: session, token: token)
        case .scopeChange: fx.authority.update(.account(Self.otherAccount))
        case .deadlinePassed: fx.clock.advance(120)
        case .notificationsTurnedOff:
            // As the Settings switch does it.
            fx.notifications.on = false
            fx.manager.removeAllPending()
        }
        fx.center.resolveAuthorization()
        await drain(fx)
        #expect(fx.center.addCount == 0)
        #expect(fx.center.pending.isEmpty)
    }

    @Test func aDeniedNotificationLeavesTheTimerRunning() async throws {
        let fx = fixture()
        fx.center.status = .denied
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        #expect(fx.center.addCount == 0)
        #expect(fx.store.rest?.token == token)
        #expect(fx.store.adjust(by: 15, sessionId: session, token: token))
        fx.clock.advance(135)
        fx.expiry.fireAll()
        #expect(fx.store.rest == nil && fx.expiry.feedbackCount == 1)
    }

    // MARK: reconcile

    @Test func aStaleAnswerArrivingWhileANewerAddIsInFlightConvergesOnTheNewest() async throws {
        let fx = fixture()
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        #expect(fx.store.adjust(by: 15, sessionId: session, token: token))
        await settle()
        let final = try #require(fx.store.rest).countdown.deadline
        fx.center.apply(1)
        fx.center.apply(0)                                                 // the center keeps the old one
        fx.center.complete(0)                                              // stale: reconcile adds the newest again
        await settle()
        #expect(fx.center.held.count == 2)                                 // the newer add and the reconcile's
        #expect(fx.store.adjust(by: 15, sessionId: session, token: token)) // and a newer one still
        await settle()
        let newest = try #require(fx.store.rest).countdown.deadline
        #expect(newest != final)
        let answers = await drain(fx)
        #expect(answers < 20)
        #expect(fx.center.pendingDate(id(session)) == newest)
    }

    @Test func aRemoveDuringAReconcileLeavesNothing() async throws {
        let fx = fixture()
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        #expect(fx.store.adjust(by: 15, sessionId: session, token: token))
        await settle()
        fx.center.complete(0)                                              // stale: reconcile re-adds
        await settle()
        #expect(fx.store.finish(sessionId: session, token: token))         // removed mid-reconcile
        await drain(fx)
        #expect(fx.center.pending.isEmpty)
    }

    @Test func aFailedAddIsNotRetriedAndBringsNoOlderRequestBack() async throws {
        let fx = fixture()
        let session = UUID()
        let token = try #require(fx.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120))
        await settle()
        #expect(fx.store.adjust(by: 15, sessionId: session, token: token))
        await settle()
        fx.center.complete(1, failing: true)                               // the current add fails
        await settle()
        fx.center.complete(0, failing: true)                               // the stale one fails too
        await settle()
        let answers = await drain(fx)
        // The stale failure makes the manager re-add the current request once;
        // the current failure itself is not retried and is not reported anywhere.
        #expect(answers == 1)
        #expect(fx.center.addCount == 3)
        #expect(fx.center.pendingDate(id(session)) == fx.store.rest?.countdown.deadline)
        #expect(fx.store.rest?.token == token)
    }
}

// MARK: - Durable Free Workout rest (#274, PR-A)

/// Snapshot bytes in memory, with failures a test switches on.
final class MemoryRestSnapshotStorage: RestSnapshotStorage {
    struct Failure: Error {}
    var data: Data?
    var failReads = false, failWrites = false, failRemoves = false
    private(set) var writes = 0

    func read() throws -> Data? {
        if failReads { throw Failure() }
        return data
    }

    func write(_ data: Data) throws {
        writes += 1
        if failWrites { throw Failure() }
        self.data = data
    }

    func remove() throws {
        if failRemoves { throw Failure() }
        data = nil
    }
}

/// A relaunch is a new store, manager and expiry queue over the same
/// storage, notification center and clock — the store's restore path, not
/// a real process exit.
@MainActor
@Suite struct DurableRestTimerTests {
    @MainActor
    private final class Device {
        let storage = MemoryRestSnapshotStorage()
        let center = ControlledNotificationCenter()
        let clock = RestClock()
        /// The workouts that are still in-progress Free Workouts.
        var restorable: Set<UUID> = []
        var notificationsOn = true
    }

    private struct Launch {
        let store: RestTimerStore
        let manager: NotificationManager
        let expiry: RestExpiryQueue
        let authority: WorkoutScopeAuthority
    }

    private static let accountA = UUID(), accountB = UUID()

    private func launch(_ device: Device, scope: WorkoutDataScope = .guest) -> Launch {
        let manager = NotificationManager(center: device.center)
        let expiry = RestExpiryQueue()
        let store = RestTimerStore(notifications: manager, notificationsEnabled: { device.notificationsOn },
                                   now: { device.clock.now }, lifecycle: expiry.lifecycle, initiallyActive: true,
                                   expiryFeedback: { expiry.feedback() }, scheduleExpiry: { expiry.schedule($0, $1) },
                                   storage: device.storage)
        let authority = WorkoutScopeAuthority(scope: scope)
        store.observe(authority) { sessionId, _ in device.restorable.contains(sessionId) }
        return Launch(store: store, manager: manager, expiry: expiry, authority: authority)
    }

    private func id(_ session: UUID) -> String { RestTimerStore.notificationIdentifier(for: session) }

    @discardableResult
    private func start(_ l: Launch, _ device: Device, _ session: UUID, owner: UUID? = nil, seconds: Int = 120) throws -> UUID {
        device.restorable.insert(session)
        return try #require(l.store.start(sessionId: session, ownerAccountID: owner,
                                          grant: l.authority.grant(forOwner: owner), seconds: seconds, exerciseTitle: "Bench"))
    }

    /// Answers every add, letting follow-ups run; fails past `limit`.
    private func drain(_ device: Device, limit: Int = 20) async {
        var answers = 0
        await settle()
        while !device.center.held.isEmpty && answers < limit {
            device.center.complete(0)
            answers += 1
            await settle()
        }
        #expect(answers < limit)
    }

    private func snapshot(_ device: Device) throws -> FreeWorkoutRestSnapshot? {
        try device.storage.data.map { try JSONDecoder().decode(FreeWorkoutRestSnapshot.self, from: $0) }
    }

    // MARK: a running rest comes back

    @Test func aRunningRestComesBackWithItsTokenAndDeadline() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        let token = try start(first, device, session)
        await drain(device)
        let deadline = try #require(first.store.rest).countdown.deadline
        device.clock.advance(30)
        let second = launch(device)
        let rest = try #require(second.store.rest)
        #expect(rest.token == token && rest.countdown.deadline == deadline)
        #expect(rest.sessionId == session && rest.exerciseTitle == "Bench")
        #expect(rest.countdown.remainingSeconds(now: device.clock.now) == 90)
        #expect(second.store.activeRest(for: session)?.token == token)
        await drain(device)
        #expect(device.center.pendingDate(id(session)) == deadline)        // same request, same time
        #expect(second.expiry.armed.count == 1)
        // It is a working rest again: −15 is taken, for this token only.
        #expect(second.store.adjust(by: -15, sessionId: session, token: token))
        #expect(!second.store.adjust(by: 15, sessionId: session, token: UUID()))
    }

    @Test func anAdjustedRestComesBackAtItsAdjustedDeadline() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        let token = try start(first, device, session)
        #expect(first.store.adjust(by: 15, sessionId: session, token: token))
        #expect(first.store.adjust(by: 15, sessionId: session, token: token))
        #expect(first.store.adjust(by: -15, sessionId: session, token: token))
        await drain(device)
        let deadline = try #require(first.store.rest).countdown.deadline
        let second = launch(device)
        #expect(second.store.rest?.countdown.deadline == deadline)
        await drain(device)
        #expect(device.center.pendingDate(id(session)) == deadline)
    }

    @Test func aRestExtendedPastTenMinutesInAllStillComesBack() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        let token = try start(first, device, session, seconds: 600)
        device.clock.advance(50)
        for _ in 0..<4 { #expect(first.store.adjust(by: 15, sessionId: session, token: token)) }
        let rest = try #require(first.store.rest)
        #expect(rest.countdown.deadline.timeIntervalSince(rest.countdown.startedAt) == 650)
        let second = launch(device)
        #expect(second.store.rest?.token == token)
        #expect(second.store.rest?.countdown.deadline == rest.countdown.deadline)
    }

    // MARK: an ended rest stays ended

    private enum Ending: String, CaseIterable { case manualEnd, minusFifteenToZero, zeroRestCompletion, workoutEnded }

    @Test(arguments: Ending.allCases)
    private func anEndedRestNeverComesBack(ending: Ending) async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        let token = try start(first, device, session, seconds: 15)
        await drain(device)
        switch ending {
        case .manualEnd: #expect(first.store.finish(sessionId: session, token: token))
        case .minusFifteenToZero: #expect(first.store.adjust(by: -15, sessionId: session, token: token))
        case .zeroRestCompletion: #expect(first.store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 0) == nil)
        case .workoutEnded: first.store.endRest(of: session)
        }
        #expect(device.storage.data == nil)
        #expect(device.center.pending.isEmpty)
        let second = launch(device)
        await drain(device)
        #expect(second.store.rest == nil)
        #expect(device.center.pending.isEmpty)
        #expect(device.center.addCount == 1)
    }

    @Test func aReplacedRestComesBackAsTheNewOneOnly() async throws {
        let device = Device()
        let first = launch(device)
        let a = UUID(), b = UUID()
        try start(first, device, a)
        let token = try start(first, device, b, seconds: 60)
        await drain(device)
        let snapshot = try #require(try snapshot(device))
        #expect(snapshot.active?.sessionId == b && snapshot.lingering.isEmpty)
        let second = launch(device)
        await drain(device)
        #expect(second.store.rest?.token == token)
        #expect(device.center.pending.keys.sorted() == [id(b)])
    }

    // MARK: a natural end

    @Test func aRestThatEndedNaturallyComesBackAsItsNotificationOnly() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        try start(first, device, session, seconds: 60)
        await drain(device)
        let deadline = try #require(first.store.rest).countdown.deadline
        device.clock.advance(60)
        first.expiry.fireAll()
        let saved = try #require(try snapshot(device))
        #expect(saved.active == nil && saved.lingering.map(\.sessionId) == [session])  // one write moved it
        let second = launch(device)
        await drain(device)
        #expect(second.store.rest == nil)
        #expect(device.center.pendingDate(id(session)) == deadline)        // left for the system
        #expect(device.center.addCount == 1)                               // not made again
        #expect(second.expiry.feedbackCount == 0)
        second.store.endRest(of: session)                                  // still this store's to take back
        #expect(device.center.pending.isEmpty)
        #expect(device.storage.data == nil)
    }

    @Test func aRunningRestPastItsDeadlineAtLaunchIsNotATimerAndDoesNotSound() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        try start(first, device, session, seconds: 60)
        await drain(device)
        let deadline = try #require(first.store.rest).countdown.deadline
        device.clock.advance(300)                                          // the process was gone at the deadline
        let second = launch(device)
        await drain(device)
        #expect(second.store.rest == nil)
        #expect(second.expiry.armed.isEmpty && second.expiry.feedbackCount == 0)
        #expect(device.center.pendingDate(id(session)) == deadline)        // not taken back, not made again
        #expect(device.center.addCount == 1)
        #expect(try snapshot(device)?.lingering.map(\.sessionId) == [session])
    }

    @Test func severalWorkoutsLingeringNotificationsComeBackAndGoWithTheirScope() async throws {
        let device = Device()
        let first = launch(device, scope: .account(Self.accountA))
        let a = UUID(), b = UUID()
        try start(first, device, a, owner: Self.accountA, seconds: 60)
        await drain(device)
        device.clock.advance(60)
        first.expiry.fireAll()
        try start(first, device, b, owner: Self.accountA, seconds: 30)
        await drain(device)
        device.clock.advance(30)
        first.expiry.fireAll()
        let second = launch(device, scope: .account(Self.accountA))
        await drain(device)
        #expect(Set(device.center.pending.keys) == [id(a), id(b)])
        second.authority.update(.account(Self.accountB))
        #expect(device.center.pending.isEmpty)
        #expect(device.storage.data == nil)
    }

    // MARK: whose rest, and is its workout still there

    @Test func aRestWhoseWorkoutCannotHoldItIsDroppedWithItsNotification() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        try start(first, device, session)
        await drain(device)
        device.restorable = []                                             // gone, finished, or not a Free Workout
        let second = launch(device)
        await drain(device)
        #expect(second.store.rest == nil)
        #expect(device.center.pending.isEmpty)
        #expect(device.storage.data == nil)
    }

    @Test func onlyAnInProgressFreeWorkoutOfThatOwnerCanHoldARest() throws {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let free = Routine(name: "Free", origin: .freeWorkout), saved = Routine(name: "Saved", origin: .userSaved)
        context.insert(free)
        context.insert(saved)
        let running = Session(routineId: free.id, dayDate: Date(), ownerAccountID: Self.accountA)
        let done = Session(routineId: free.id, dayDate: Date(), status: .completed, ownerAccountID: Self.accountA)
        let routine = Session(routineId: saved.id, dayDate: Date(), ownerAccountID: Self.accountA)
        for session in [running, done, routine] { context.insert(session) }
        try context.save()
        #expect(FreeWorkoutRecovery.canHoldRest(sessionId: running.id, ownerAccountID: Self.accountA, in: context))
        #expect(!FreeWorkoutRecovery.canHoldRest(sessionId: running.id, ownerAccountID: Self.accountB, in: context))
        #expect(!FreeWorkoutRecovery.canHoldRest(sessionId: running.id, ownerAccountID: nil, in: context))
        #expect(!FreeWorkoutRecovery.canHoldRest(sessionId: done.id, ownerAccountID: Self.accountA, in: context))
        #expect(!FreeWorkoutRecovery.canHoldRest(sessionId: routine.id, ownerAccountID: Self.accountA, in: context))
        #expect(!FreeWorkoutRecovery.canHoldRest(sessionId: UUID(), ownerAccountID: Self.accountA, in: context))
    }

    private static let ownerChanges: [(saved: UUID?, launch: WorkoutDataScope)] = [
        (accountA, .account(accountB)), (accountA, .guest), (nil, .account(accountA)),
    ]

    @Test(arguments: 0..<3)
    func anotherOwnersRestIsDroppedButItsWorkoutIsLeftAlone(change: Int) async throws {
        let (owner, scope) = Self.ownerChanges[change]
        let device = Device()
        let first = launch(device, scope: owner.map(WorkoutDataScope.account) ?? .guest)
        let session = UUID()
        try start(first, device, session, owner: owner)
        await drain(device)
        let second = launch(device, scope: scope)
        await drain(device)
        #expect(second.store.rest == nil)
        #expect(device.center.pending.isEmpty)
        #expect(device.storage.data == nil)
        #expect(device.restorable.contains(session))                       // nothing asked of the workout
    }

    @Test func theSameAccountGetsItsRestBack() async throws {
        let device = Device()
        let first = launch(device, scope: .account(Self.accountA))
        let session = UUID()
        let token = try start(first, device, session, owner: Self.accountA)
        let second = launch(device, scope: .account(Self.accountA))
        #expect(second.store.rest?.token == token)
        #expect(second.store.currentRest()?.token == token)                // authorized under the new grant
    }

    // MARK: before the scope is known

    @Test func nothingComesBackOrIsDroppedUntilTheScopeIsKnown() async throws {
        let device = Device()
        let first = launch(device, scope: .account(Self.accountA))
        let session = UUID()
        let token = try start(first, device, session, owner: Self.accountA)
        await drain(device)
        let saved = device.storage.data
        let second = launch(device, scope: .undetermined)
        await drain(device)
        #expect(second.store.rest == nil && second.store.currentRest() == nil)
        #expect(!second.store.adjust(by: 15, sessionId: session, token: token))
        #expect(!second.store.finish(sessionId: session, token: token))
        #expect(device.storage.data == saved)                              // kept for the owner
        #expect(device.center.pending[id(session)] != nil)                 // not taken back
        second.authority.update(.account(Self.accountA))                   // the account confirms
        #expect(second.store.rest?.token == token)
        #expect(second.store.adjust(by: 15, sessionId: session, token: token))
    }

    @Test func aRestoredRestNeverComesBackAfterAScopeChangeAndBack() async throws {
        let device = Device()
        let first = launch(device, scope: .account(Self.accountA))
        let session = UUID()
        try start(first, device, session, owner: Self.accountA)
        await drain(device)
        let second = launch(device, scope: .account(Self.accountA))
        #expect(second.store.rest != nil)
        second.authority.update(.account(Self.accountB))
        second.authority.update(.account(Self.accountA))
        #expect(second.store.rest == nil)
        #expect(device.storage.data == nil)
        let third = launch(device, scope: .account(Self.accountA))
        #expect(third.store.rest == nil)
        await drain(device)
        #expect(device.center.pending.isEmpty)
    }

    @Test func aSavedRestIsRestoredOnce() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        let token = try start(first, device, session)
        await drain(device)
        let second = launch(device)
        await drain(device)
        let adds = device.center.addCount
        let writes = device.storage.writes
        // ContentView's task again, the same scope again, the foreground again.
        second.store.observe(second.authority) { _, _ in true }
        second.authority.update(.guest)
        second.store.revalidate(scope: .guest)
        await drain(device)
        #expect(second.store.rest?.token == token)
        #expect(device.center.addCount == adds && device.storage.writes == writes)
    }

    @Test(arguments: [false, true])
    func aRestStartedBeforeTheScopeIsKnownWinsOverTheSavedOne(sameWorkout: Bool) async throws {
        let device = Device()
        let first = launch(device)
        let saved = UUID()
        try start(first, device, saved)
        await drain(device)
        let second = launch(device, scope: .undetermined)
        let session = sameWorkout ? saved : UUID()
        let token = try start(second, device, session, seconds: 60)
        await drain(device)
        let deadline = try #require(second.store.rest).countdown.deadline
        second.authority.update(.guest)
        await drain(device)
        #expect(second.store.rest?.token == token)
        #expect(device.center.pendingDate(id(session)) == deadline)
        #expect(device.center.pending.count == 1)                          // the saved one is gone either way
    }

    // MARK: damaged or foreign snapshots

    @Test func aDamagedSnapshotIsDroppedAndNothingElseIsTouched() async throws {
        let device = Device()
        device.storage.data = Data("not a snapshot".utf8)
        let l = launch(device)
        await drain(device)
        #expect(l.store.rest == nil)
        #expect(device.storage.data == nil)
    }

    @Test func aSnapshotOfAnotherVersionIsLeftAsItIsAndNeverWrittenOver() async throws {
        let device = Device()
        let foreign = Data(#"{"version":2,"future":true}"#.utf8)
        device.storage.data = foreign
        let l = launch(device)
        #expect(l.store.rest == nil)
        let token = try start(l, device, UUID())                           // still a working timer, in memory
        #expect(l.store.rest?.token == token)
        #expect(device.storage.data == foreign)
        #expect(device.storage.writes == 0)
    }

    private func entry(_ session: UUID, start: Date, duration: TimeInterval, deadline: Date) -> FreeWorkoutRestSnapshot.Entry {
        .init(sessionId: session, ownerAccountID: nil, token: UUID(), startedAt: start, initialDuration: duration,
              deadline: deadline, exerciseTitle: "")
    }

    @Test func impossibleValuesAreDroppedWithTheirNotification() async throws {
        let device = Device()
        let now = device.clock.now
        let cases: [FreeWorkoutRestSnapshot.Entry] = [
            entry(UUID(), start: now, duration: 0, deadline: now.addingTimeInterval(60)),
            entry(UUID(), start: now, duration: 601, deadline: now.addingTimeInterval(60)),
            entry(UUID(), start: now, duration: 60, deadline: now.addingTimeInterval(-1)),     // before its start
            entry(UUID(), start: now, duration: 60, deadline: now.addingTimeInterval(900)),    // more left than a rest holds
        ]
        for bad in cases {
            device.restorable.insert(bad.sessionId)
            device.center.add(UNNotificationRequest(identifier: id(bad.sessionId), content: .init(), trigger: nil)) { _ in }
            device.center.complete(0)
            device.storage.data = try JSONEncoder().encode(FreeWorkoutRestSnapshot(active: bad))
            let l = launch(device)
            await drain(device)
            #expect(l.store.rest == nil)
            #expect(device.center.pending[id(bad.sessionId)] == nil)
            #expect(device.storage.data == nil)
        }
    }

    @Test func aSnapshotNamingOneWorkoutTwiceIsNotTrusted() async throws {
        let device = Device()
        let now = device.clock.now, session = UUID()
        device.restorable.insert(session)
        let one = entry(session, start: now, duration: 60, deadline: now.addingTimeInterval(60))
        device.storage.data = try JSONEncoder().encode(FreeWorkoutRestSnapshot(active: one, lingering: [one]))
        let l = launch(device)
        await drain(device)
        #expect(l.store.rest == nil)
        #expect(device.storage.data == nil)
    }

    // MARK: when saving fails

    @Test func aFailedSaveOfAnEndRemovesTheOlderSnapshot() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        let token = try start(first, device, session)
        await drain(device)
        device.storage.failWrites = true
        #expect(first.store.adjust(by: 15, sessionId: session, token: token))   // unsaved: the old one goes
        #expect(device.storage.data == nil)
        #expect(first.store.rest?.token == token)                          // the timer carries on in memory
        #expect(first.store.finish(sessionId: session, token: token))
        let second = launch(device)
        #expect(second.store.rest == nil)
    }

    @Test func whenNeitherSaveNorRemoveWorksAFinishedWorkoutsRestStillNeverComesBack() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        try start(first, device, session)
        await drain(device)
        device.storage.failWrites = true
        device.storage.failRemoves = true
        first.store.endRest(of: session)                                   // the workout finished
        device.restorable.remove(session)
        #expect(device.storage.data != nil)                                // the stale snapshot is still there
        let second = launch(device)
        await drain(device)
        // The workout, not the file, refuses it.
        #expect(second.store.rest == nil)
        #expect(device.center.pending.isEmpty)
    }

    @Test func anUnreadableSnapshotIsLeftInPlaceAndNotWrittenOver() async throws {
        let device = Device()
        let first = launch(device)
        try start(first, device, UUID())
        let saved = device.storage.data
        device.storage.failReads = true
        let second = launch(device)
        try start(second, device, UUID())
        #expect(second.store.rest != nil)
        #expect(device.storage.data == saved)
    }

    // MARK: backup exclusion

    @Test func aDirectoryThatCannotBeExcludedFromBackupGetsNoFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        struct Refused: Error {}
        let storage = FileRestSnapshotStorage(url: directory.appendingPathComponent("snapshot.json"),
                                              excludeFromBackup: { _ in throw Refused() })
        #expect(throws: FileRestSnapshotStorage.BackupExclusionFailed.self) { try storage.write(Data("{}".utf8)) }
        #expect(!FileManager.default.fileExists(atPath: storage.url.path))
    }

    @Test func anAlreadyExcludedDirectoryNeverBlocksAWrite() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileRestSnapshotStorage.excludeFromBackup(directory)
        try FileRestSnapshotStorage.excludeFromBackup(directory)          // already set: nothing to do
        #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func whenTheExclusionFailsTheOlderSnapshotGoesAndTheRestCarriesOn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("snapshot.json")
        struct Refused: Error {}
        var refuse = false
        let expiry = RestExpiryQueue()
        let store = RestTimerStore(notifications: NotificationManager(center: ControlledNotificationCenter()),
                                   notificationsEnabled: { false }, lifecycle: expiry.lifecycle, initiallyActive: true,
                                   expiryFeedback: {}, scheduleExpiry: { expiry.schedule($0, $1) },
                                   storage: FileRestSnapshotStorage(url: url, excludeFromBackup: { folder in
                                       if refuse { throw Refused() }
                                       try FileRestSnapshotStorage.excludeFromBackup(folder)
                                   }))
        store.observe(WorkoutScopeAuthority(scope: .guest)) { _, _ in true }
        let session = UUID()
        let token = try #require(store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 90))
        #expect(FileManager.default.fileExists(atPath: url.path))
        refuse = true
        #expect(store.adjust(by: 15, sessionId: session, token: token))
        // Not written where a backup might take it, and the old one gone with
        // the change it missed; the timer itself is unaffected.
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.rest?.token == token)
        refuse = false
        #expect(store.adjust(by: -15, sessionId: session, token: token))   // the next change saves again
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: when reading fails for a while

    @Test func aSnapshotUnreadableAtLaunchComesBackOnceStorageIs() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        let token = try start(first, device, session)
        await drain(device)
        device.storage.failReads = true
        let second = launch(device)
        #expect(second.store.rest == nil)
        device.storage.failReads = false
        second.expiry.appActive = false
        second.expiry.appActive = true                                     // storage is back
        await drain(device)
        #expect(second.store.rest?.token == token)
        #expect(second.store.activeRest(for: session)?.token == token)
    }

    @Test func aRestStartedWhileUnreadableWinsOverTheOlderSnapshot() async throws {
        let device = Device()
        let first = launch(device)
        let old = UUID()
        try start(first, device, old)
        await drain(device)
        let saved = device.storage.data
        device.storage.failReads = true
        let second = launch(device)
        let new = UUID()
        let token = try start(second, device, new)
        await drain(device)
        #expect(device.storage.data == saved)                              // version unknown: not written over
        device.storage.failReads = false
        second.expiry.appActive = false
        second.expiry.appActive = true
        await drain(device)
        #expect(second.store.rest?.token == token)                         // memory wins
        #expect(try snapshot(device)?.active?.token == token)              // and is what is saved
        #expect(try snapshot(device)?.sessionIds == [new])
        #expect(device.center.pending[id(old)] == nil)                     // the superseded rest's notification goes
        #expect(device.center.pending[id(new)] != nil)
        let third = launch(device)
        #expect(third.store.rest?.token == token)
    }

    @Test func aChangeAfterStorageRecoversSavesMemoryNotTheOlderSnapshot() async throws {
        let device = Device()
        let first = launch(device)
        try start(first, device, UUID())
        await drain(device)
        device.storage.failReads = true
        let second = launch(device)
        let new = UUID()
        let token = try start(second, device, new)
        device.storage.failReads = false
        #expect(second.store.adjust(by: 15, sessionId: new, token: token))  // the save itself reads again first
        #expect(try snapshot(device)?.sessionIds == [new])
        #expect(try snapshot(device)?.active?.deadline == second.store.rest?.countdown.deadline)
    }

    @Test func aRestEndedWhileUnreadableDoesNotBringTheOlderOneBack() async throws {
        let device = Device()
        let first = launch(device)
        let old = UUID()
        try start(first, device, old)
        await drain(device)
        device.storage.failReads = true
        let second = launch(device)
        let new = UUID()
        let token = try start(second, device, new)
        #expect(second.store.finish(sessionId: new, token: token))         // ended by hand: nothing running
        device.storage.failReads = false
        second.expiry.appActive = false
        second.expiry.appActive = true
        await drain(device)
        #expect(second.store.rest == nil)
        #expect(device.storage.data == nil)
        #expect(launch(device).store.rest == nil)
    }

    @Test func anotherVersionReadOnlyLaterIsStillNeverWrittenOver() async throws {
        let device = Device()
        let foreign = Data(#"{"version":2,"future":true}"#.utf8)
        device.storage.data = foreign
        device.storage.failReads = true
        let l = launch(device)
        let session = UUID()
        let token = try start(l, device, session)
        device.storage.failReads = false
        l.expiry.appActive = false
        l.expiry.appActive = true
        #expect(l.store.adjust(by: 15, sessionId: session, token: token))
        #expect(l.store.rest?.token == token)
        #expect(device.storage.data == foreign)
        #expect(device.storage.writes == 0)
    }

    @Test func aScopeChangeWhileUnreadableRevokesTheOlderSnapshot() async throws {
        let device = Device()
        let a = Self.accountA
        let first = launch(device, scope: .account(a))
        let session = UUID()
        try start(first, device, session, owner: a)
        await drain(device)
        device.storage.failReads = true
        let second = launch(device, scope: .account(a))
        second.authority.update(.account(Self.accountB))
        second.authority.update(.account(a))                               // A → B → A
        device.storage.failReads = false
        second.expiry.appActive = false
        second.expiry.appActive = true
        await drain(device)
        #expect(second.store.rest == nil)
        #expect(device.center.pending[id(session)] == nil)
        #expect(device.storage.data == nil)
        #expect(launch(device, scope: .account(a)).store.rest == nil)
    }

    // MARK: stopped between the save and the notification

    @Test func aRestSavedButNeverScheduledIsScheduledWhenItComesBack() async throws {
        let device = Device()
        device.center.holdAuthorization = true                             // the process goes before the add
        let first = launch(device)
        let session = UUID()
        try start(first, device, session)
        let deadline = try #require(first.store.rest).countdown.deadline
        #expect(device.center.addCount == 0)
        device.center.holdAuthorization = false
        let second = launch(device)
        await drain(device)
        #expect(second.store.rest != nil)
        #expect(device.center.pendingDate(id(session)) == deadline)
    }

    @Test func anEndSavedBeforeItsCancelRanRestoresNothing() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        try start(first, device, session)
        await drain(device)
        device.storage.data = nil                                          // the end's save, and then the process went
        let second = launch(device)
        await drain(device)
        #expect(second.store.rest == nil)
        // No snapshot names it: the startup reconciliation takes it back.
        #expect(device.center.pending[id(session)] == nil)
    }

    // MARK: everything else

    @Test func theRunnersNotificationsAreNeverTouched() async throws {
        let device = Device()
        let first = launch(device)
        let runner = "rest.\(UUID().uuidString)"
        first.manager.scheduleRestNotification(deadline: device.clock.now.addingTimeInterval(90), identifier: runner)
        let session = UUID()
        try start(first, device, session)
        await drain(device)
        device.restorable = []
        _ = launch(device)
        await drain(device)
        #expect(device.center.pending.keys.sorted() == [runner])
    }

    @Test func nothingIsSavedPerSecondOrOnRead() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session, seconds: 60)
        let writes = device.storage.writes
        for _ in 0..<59 {
            device.clock.advance(1)
            _ = l.store.currentRest()?.countdown.remainingSeconds(now: device.clock.now)
            _ = l.store.activeRest(for: session)
        }
        #expect(device.storage.writes == writes)
        device.clock.advance(1)
        l.expiry.fireAll()                                                 // the natural end: one write
        #expect(device.storage.writes == writes + 1)
    }

    @Test func theFileStorageRoundTripsAtomicallyAndStaysOutOfBackups() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = FileRestSnapshotStorage(url: directory.appendingPathComponent("FreeWorkoutRest.json"))
        #expect(try storage.read() == nil)
        try storage.remove()                                               // nothing there: fine
        let now = Date()
        let snapshot = FreeWorkoutRestSnapshot(active: entry(UUID(), start: now, duration: 60, deadline: now.addingTimeInterval(75)),
                                               lingering: [entry(UUID(), start: now, duration: 30, deadline: now)])
        try storage.write(try JSONEncoder().encode(snapshot))
        let read = try #require(try storage.read())
        #expect(try JSONDecoder().decode(FreeWorkoutRestSnapshot.self, from: read) == snapshot)
        // The exclusion is the directory's, so the file an atomic write put in
        // place is inside it.
        let folder = storage.url.deletingLastPathComponent()
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        try storage.write(try JSONEncoder().encode(FreeWorkoutRestSnapshot(active: snapshot.active)))
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        try storage.remove()
        #expect(try storage.read() == nil)
    }

    @Test func aRestComesBackThroughTheRealFileAndSerializer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("FreeWorkoutRest.json")
        let clock = RestClock(), center = ControlledNotificationCenter()
        let session = UUID()
        func store() -> (RestTimerStore, WorkoutScopeAuthority) {
            let expiry = RestExpiryQueue()
            let s = RestTimerStore(notifications: NotificationManager(center: center), notificationsEnabled: { true },
                                   now: { clock.now }, lifecycle: expiry.lifecycle, initiallyActive: true,
                                   expiryFeedback: {}, scheduleExpiry: { expiry.schedule($0, $1) },
                                   storage: FileRestSnapshotStorage(url: url))
            let authority = WorkoutScopeAuthority(scope: .guest)
            s.observe(authority) { id, _ in id == session }
            return (s, authority)
        }
        let (first, _) = store()
        let token = try #require(first.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 90))
        let deadline = try #require(first.rest).countdown.deadline
        let (second, _) = store()
        #expect(second.rest?.token == token && second.rest?.countdown.deadline == deadline)
    }
}

// MARK: - Notification reconciliation (#274, PR-B)

/// The store's `freeWorkoutRest.*` requests checked against the center at
/// launch and on becoming active, through the real `NotificationManager`.
/// The center's pending-list reads can be held, so a list read before a
/// change can be answered after it.
extension DurableRestTimerTests {
    private func foreground(_ l: Launch) async {
        l.expiry.appActive = false
        l.expiry.appActive = true
        await settle()
    }

    private func lingeringIds(_ device: Device) throws -> [UUID] {
        try snapshot(device)?.lingering.map(\.sessionId).sorted { $0.uuidString < $1.uuidString } ?? []
    }

    /// A rest that ran to its deadline with its request delivered-to-be.
    private func expire(_ l: Launch, _ device: Device, _ session: UUID, seconds: Int = 60) async throws {
        try start(l, device, session, seconds: seconds)
        await drain(device)
        device.clock.advance(TimeInterval(seconds))
        l.expiry.fireAll()
    }

    // MARK: A–C: the active rest

    @Test func aCorrectPendingRequestIsLeftAlone() async throws {
        let device = Device()
        let l = launch(device)
        try start(l, device, UUID())
        await drain(device)
        let adds = device.center.addCount, fetches = device.center.fetchCount
        await foreground(l)
        await drain(device)
        #expect(device.center.fetchCount == fetches + 1)
        #expect(device.center.addCount == adds)
    }

    @Test func aMissingRequestIsAddedAtTheCurrentDeadline() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session)
        await drain(device)
        let deadline = try #require(l.store.rest).countdown.deadline
        device.center.removePendingNotificationRequests(withIdentifiers: [id(session)])   // lost by the system
        await foreground(l)
        await drain(device)
        #expect(device.center.pendingDate(id(session)) == deadline)
    }

    @Test func aRequestAtAnOlderDeadlineIsMovedToTheCurrentOne() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session)
        await drain(device)
        let deadline = try #require(l.store.rest).countdown.deadline
        device.center.seed(id(session), at: deadline.addingTimeInterval(-30))
        await foreground(l)
        await drain(device)
        #expect(device.center.pendingDate(id(session)) == deadline)
    }

    @Test func aFractionOfASecondIsNoDifference() throws {
        let deadline = Date(timeIntervalSince1970: 2_000_000_100.4)
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: deadline)
        let request = UNNotificationRequest(identifier: "x", content: .init(),
                                            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false))
        #expect(RestTimerStore.trigger(of: request, matches: Date(timeIntervalSince1970: 2_000_000_100.9)))
        #expect(!RestTimerStore.trigger(of: request, matches: Date(timeIntervalSince1970: 2_000_000_101.0)))
        let interval = UNNotificationRequest(identifier: "x", content: .init(),
                                             trigger: UNTimeIntervalNotificationTrigger(timeInterval: 60, repeats: false))
        #expect(!RestTimerStore.trigger(of: interval, matches: deadline))
    }

    @Test func aRestoredRestWithItsRequestPendingIsNotAddedAgain() async throws {
        let device = Device()
        let first = launch(device)
        try start(first, device, UUID())
        await drain(device)
        let adds = device.center.addCount
        let second = launch(device)
        await drain(device)
        #expect(second.store.rest != nil)
        #expect(device.center.addCount == adds)
    }

    // MARK: D: requests nothing accounts for

    @Test func unknownFreeWorkoutRequestsGoAndEveryOtherRequestStays() async throws {
        let device = Device()
        let at = device.clock.now.addingTimeInterval(90)
        let leftover = id(UUID()), malformed = "freeWorkoutRest.not-a-uuid"
        let runner = "rest.\(UUID().uuidString)", other = "reminder.daily"
        for identifier in [leftover, malformed, runner, other] { device.center.seed(identifier, at: at) }
        let l = launch(device)
        await settle()
        await drain(device)
        #expect(device.center.pending.keys.sorted() == [other, runner].sorted())
        #expect(l.store.rest == nil)
    }

    @Test func nothingIsCleanedUpBeforeTheScopeIsKnown() async throws {
        let device = Device()
        let leftover = id(UUID())
        device.center.seed(leftover, at: device.clock.now.addingTimeInterval(90))
        let l = launch(device, scope: .undetermined)
        await foreground(l)
        #expect(device.center.fetchCount == 0)
        #expect(device.center.pending[leftover] != nil)
        l.authority.update(.guest)
        await settle()
        #expect(device.center.pending[leftover] == nil)
    }

    @Test func nothingIsCleanedUpWhileTheSnapshotIsUnreadable() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        let token = try start(first, device, session)
        await drain(device)
        device.storage.failReads = true
        let second = launch(device)
        await foreground(second)
        #expect(device.center.pending[id(session)] != nil)                 // maybe a rest still to restore
        device.storage.failReads = false
        await foreground(second)                                            // readable: restored, then reconciled
        await drain(device)
        #expect(second.store.rest?.token == token)
        #expect(device.center.pending[id(session)] != nil)
    }

    @Test func storageThatRecoversWithNothingToRestoreCleansUp() async throws {
        let device = Device()
        let leftover = id(UUID())
        device.center.seed(leftover, at: device.clock.now.addingTimeInterval(90))
        device.storage.data = try JSONEncoder().encode(FreeWorkoutRestSnapshot())
        device.storage.failReads = true
        let l = launch(device)
        await settle()
        #expect(device.center.pending[leftover] != nil)
        device.storage.failReads = false
        await foreground(l)
        #expect(device.center.pending[leftover] == nil)
    }

    @Test func anotherVersionsSnapshotHoldsTheCleanupBack() async throws {
        let device = Device()
        let foreign = Data(#"{"version":2,"future":true}"#.utf8)
        device.storage.data = foreign
        let leftover = id(UUID())
        device.center.seed(leftover, at: device.clock.now.addingTimeInterval(90))
        let l = launch(device)
        await foreground(l)
        #expect(device.center.pending[leftover] != nil)
        #expect(device.storage.data == foreign)
    }

    // MARK: E: lingering requests

    @Test func lingeringRequestsStillPendingAreKeptForEveryWorkout() async throws {
        let device = Device()
        let l = launch(device)
        let a = UUID(), b = UUID()
        try await expire(l, device, a)
        try await expire(l, device, b)
        let adds = device.center.addCount
        await foreground(l)
        await drain(device)
        #expect(try lingeringIds(device) == [a, b].sorted { $0.uuidString < $1.uuidString })
        #expect(device.center.pending[id(a)] != nil && device.center.pending[id(b)] != nil)
        #expect(device.center.addCount == adds)                             // never added again
    }

    @Test func aLingeringRequestNoLongerPendingIsPrunedAndThePruneIsSaved() async throws {
        let device = Device()
        let l = launch(device)
        let a = UUID(), b = UUID()
        try await expire(l, device, a)
        try await expire(l, device, b)
        device.center.removePendingNotificationRequests(withIdentifiers: [id(a)])   // delivered
        await foreground(l)
        #expect(try lingeringIds(device) == [b])
        #expect(device.center.pending[id(b)] != nil)
        let relaunched = launch(device)
        await settle()
        #expect(try lingeringIds(device) == [b])
        _ = relaunched
    }

    @Test func aLingeringRequestWhoseAddIsStillOnItsWayIsNotPruned() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session, seconds: 60)
        await settle()                                                      // the add is handed over, unanswered
        #expect(device.center.held.count == 1)
        device.clock.advance(60)
        l.expiry.fireAll()
        await foreground(l)
        #expect(try lingeringIds(device) == [session])
        await drain(device)
        #expect(device.center.pending[id(session)] != nil)
    }

    @Test func aNewRestOnTheSameWorkoutIsUntouchedByItsOldEntrysPrune() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try await expire(l, device, session)
        device.center.removePendingNotificationRequests(withIdentifiers: [id(session)])
        device.center.holdFetches = true
        await foreground(l)
        let token = try start(l, device, session)                           // the same workout rests again
        await drain(device)
        device.center.resolveFetch()                                        // the list from before
        await settle()
        device.center.resolveFetch()                                        // read again
        await settle()
        #expect(l.store.rest?.token == token)
        #expect(device.center.pending[id(session)] != nil)
    }

    // MARK: F: a workout or owner that no longer holds

    @Test func aRequestForAnotherOwnersRestGoesWithItsEntry() async throws {
        let device = Device()
        let a = Self.accountA
        let first = launch(device, scope: .account(a))
        let session = UUID()
        try start(first, device, session, owner: a)
        await drain(device)
        let second = launch(device, scope: .account(Self.accountB))
        await drain(device)
        #expect(second.store.rest == nil)
        #expect(device.center.pending[id(session)] == nil)
        #expect(device.storage.data == nil)
    }

    // MARK: G: notifications off, permission denied

    @Test func notificationsOffTakeTheRequestBackAndKeepTheTimer() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        let token = try start(l, device, session)
        await drain(device)
        let deadline = try #require(l.store.rest).countdown.deadline
        device.notificationsOn = false
        await foreground(l)
        await drain(device)
        #expect(device.center.pending[id(session)] == nil)
        #expect(l.store.rest?.token == token && l.store.rest?.countdown.deadline == deadline)
    }

    @Test func deniedPermissionAddsNothingAndKeepsTheTimer() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        let token = try start(l, device, session)
        await drain(device)
        device.center.removePendingNotificationRequests(withIdentifiers: [id(session)])
        device.center.status = .denied
        let adds = device.center.addCount
        await foreground(l)
        await drain(device)
        #expect(device.center.addCount == adds)
        #expect(l.store.rest?.token == token)
    }

    // MARK: a list read before a change, answered after it

    @Test func anOldListNeverRemovesTheRequestOfARestStartedSince() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session)
        await drain(device)
        device.center.holdFetches = true
        await foreground(l)                                                 // lists the first rest's request
        device.clock.advance(10)
        try start(l, device, session, seconds: 90)                          // a new rest, same workout
        await drain(device)
        let deadline = try #require(l.store.rest).countdown.deadline
        device.center.resolveFetch()
        await settle()
        while !device.center.heldFetches.isEmpty { device.center.resolveFetch(); await settle() }
        await drain(device)
        #expect(device.center.pendingDate(id(session)) == deadline)
    }

    @Test func anOldListNeverPutsAnAdjustedDeadlineBack() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        let token = try start(l, device, session)
        await drain(device)
        device.center.holdFetches = true
        await foreground(l)
        #expect(l.store.adjust(by: 15, sessionId: session, token: token))
        await drain(device)
        let deadline = try #require(l.store.rest).countdown.deadline
        device.center.resolveFetch()
        await settle()
        while !device.center.heldFetches.isEmpty { device.center.resolveFetch(); await settle() }
        await drain(device)
        #expect(device.center.pendingDate(id(session)) == deadline)
    }

    @Test func anOldListNeverBringsAnEndedRestsRequestBack() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        let token = try start(l, device, session)
        await drain(device)
        device.center.holdFetches = true
        await foreground(l)
        #expect(l.store.finish(sessionId: session, token: token))
        device.center.resolveFetch()
        await settle()
        while !device.center.heldFetches.isEmpty { device.center.resolveFetch(); await settle() }
        await drain(device)
        #expect(device.center.pending[id(session)] == nil)
        #expect(l.store.rest == nil)
    }

    @Test func anOldListNeverBringsBackARestAScopeChangeEnded() async throws {
        let device = Device()
        let a = Self.accountA
        let l = launch(device, scope: .account(a))
        let session = UUID()
        try start(l, device, session, owner: a)
        await drain(device)
        device.center.holdFetches = true
        await foreground(l)
        l.authority.update(.account(Self.accountB))
        l.authority.update(.account(a))                                    // A → B → A
        device.center.resolveFetch()
        await settle()
        while !device.center.heldFetches.isEmpty { device.center.resolveFetch(); await settle() }
        await drain(device)
        #expect(l.store.rest == nil)
        #expect(device.center.pending[id(session)] == nil)
    }

    @Test func anOldListMissingARequestStillBeingAddedAddsNoSecond() async throws {
        let device = Device()
        let l = launch(device)
        await settle()
        device.center.holdFetches = true
        await foreground(l)                                                 // lists nothing
        let session = UUID()
        try start(l, device, session)
        await settle()                                                      // its add handed over, unanswered
        #expect(device.center.held.count == 1)
        device.center.resolveFetch()
        await settle()
        while !device.center.heldFetches.isEmpty { device.center.resolveFetch(); await settle() }
        #expect(device.center.addCount == 1)
        await drain(device)
        #expect(device.center.addCount == 1)
        #expect(device.center.pending[id(session)] != nil)
    }

    @Test func anOlderReadAnsweringAfterANewerOneChangesNothing() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        let token = try start(l, device, session)
        await drain(device)
        device.center.holdFetches = true
        await foreground(l)                                                 // read 0
        #expect(l.store.adjust(by: 15, sessionId: session, token: token))
        await drain(device)
        await foreground(l)                                                 // read 1, after the change
        #expect(device.center.heldFetches.count == 2)
        let deadline = try #require(l.store.rest).countdown.deadline
        let adds = device.center.addCount
        device.center.resolveFetch(1)                                       // the newer answers first
        await settle()
        device.center.resolveFetch(0)                                       // the older, late
        await settle()
        await drain(device)
        #expect(device.center.heldFetches.isEmpty)
        #expect(device.center.addCount == adds)
        #expect(device.center.pendingDate(id(session)) == deadline)
    }

    @Test func aDeadlineReachedWhileReadingAddsNothingAndSoundsNothing() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session, seconds: 60)
        await drain(device)
        device.center.removePendingNotificationRequests(withIdentifiers: [id(session)])
        device.center.holdFetches = true
        await foreground(l)
        device.clock.advance(61)                                            // past it, expiry not yet run
        let adds = device.center.addCount
        device.center.resolveFetch()
        await settle()
        while !device.center.heldFetches.isEmpty { device.center.resolveFetch(); await settle() }
        await drain(device)
        #expect(device.center.addCount == adds)
        #expect(l.store.currentRest() == nil)
        #expect(l.expiry.feedbackCount == 0)
    }

    // MARK: add failures and repeats

    @Test func aFailedAddIsRecoveredByTheNextReconciliation() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        let token = try start(l, device, session)
        await settle()
        device.center.complete(0, failing: true)
        await settle()
        #expect(device.center.pending[id(session)] == nil)
        #expect(l.store.rest?.token == token)                               // the timer is unaffected
        await foreground(l)
        await drain(device)
        #expect(device.center.pendingDate(id(session)) == l.store.rest?.countdown.deadline)
    }

    @Test func anAddThatAlwaysFailsIsRetriedOnlyALimitedNumberOfTimes() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session, seconds: 600)
        await settle()
        device.center.complete(0, failing: true)
        await settle()
        for _ in 0..<8 {
            await foreground(l)
            while !device.center.held.isEmpty { device.center.complete(0, failing: true); await settle() }
        }
        #expect(device.center.addCount == RestTimerStore.maximumAddFailures)
        #expect(l.store.rest != nil)
    }

    @Test func repeatedBecomeActiveCallsShareOneRead() async throws {
        let device = Device()
        let l = launch(device)
        try start(l, device, UUID())
        await drain(device)
        device.center.holdFetches = true
        let fetches = device.center.fetchCount
        for _ in 0..<5 { await foreground(l) }
        #expect(device.center.fetchCount == fetches + 1)
    }

    @Test func nothingIsReadOrSavedPerSecond() async throws {
        let device = Device()
        let l = launch(device)
        try start(l, device, UUID(), seconds: 120)
        await drain(device)
        let fetches = device.center.fetchCount, writes = device.storage.writes
        for _ in 0..<60 {
            device.clock.advance(1)
            _ = l.store.currentRest()
            await settle()
        }
        #expect(device.center.fetchCount == fetches)
        #expect(device.storage.writes == writes)
    }
}

// MARK: - The notification setting (PR-C)

extension DurableRestTimerTests {
    /// The setting changing as `SettingsStore` reports it: the value first,
    /// then the post, synchronously.
    private func setNotifications(_ on: Bool, _ l: Launch, _ device: Device) {
        device.notificationsOn = on
        l.expiry.lifecycle.post(name: .restNotificationPreferenceDidChange, object: nil)
    }

    // MARK: off and on

    @Test func offTakesTheRequestBackAndOnPutsItBackAtTheSameDeadline() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        let token = try start(l, device, session)
        await drain(device)
        let deadline = try #require(l.store.rest?.countdown.deadline)
        let saved = device.storage.data, writes = device.storage.writes
        setNotifications(false, l, device)
        await drain(device)
        #expect(device.center.pending[id(session)] == nil)
        #expect(l.store.rest?.token == token)                                // the timer goes on
        #expect(l.store.rest?.countdown.deadline == deadline)
        setNotifications(true, l, device)
        await drain(device)
        #expect(RestTimerStore.trigger(of: try #require(device.center.pending[id(session)]), matches: deadline))
        #expect(l.store.rest?.token == token)
        #expect(l.store.rest?.countdown.deadline == deadline)
        #expect(device.storage.writes == writes)                            // the setting is not the snapshot's
        #expect(device.storage.data == saved)
    }

    @Test func aRestStartedWhileOffIsScheduledWhenTurnedOn() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        setNotifications(false, l, device)
        try start(l, device, session)
        await drain(device)
        #expect(device.center.addCount == 0)
        setNotifications(true, l, device)
        await drain(device)
        #expect(device.center.pending[id(session)] != nil)
        #expect(device.center.addCount == 1)
    }

    @Test func aRestPastItsDeadlineIsNotScheduledWhenTurnedOn() async throws {
        let device = Device()
        let l = launch(device)
        try start(l, device, UUID(), seconds: 60)
        await drain(device)
        setNotifications(false, l, device)
        device.clock.advance(61)                                            // its expiry has not run yet
        let adds = device.center.addCount
        setNotifications(true, l, device)
        await drain(device)
        #expect(device.center.addCount == adds)
    }

    @Test func aNaturallyEndedRestIsNotScheduledAgainWhenTurnedOn() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try await expire(l, device, session)
        l.manager.removeAllPending()                                        // the Settings toggle's own removal
        setNotifications(false, l, device)
        let adds = device.center.addCount
        setNotifications(true, l, device)
        await drain(device)
        #expect(device.center.addCount == adds)
        #expect(device.center.pending[id(session)] == nil)
    }

    @Test func turningTheSettingOnOffOnAtOnceEndsWithOneRequestAtTheDeadline() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        let token = try start(l, device, session)
        await drain(device)
        setNotifications(false, l, device)
        setNotifications(true, l, device)
        setNotifications(false, l, device)
        setNotifications(true, l, device)
        await drain(device)
        #expect(device.center.pending.keys.filter { $0 == id(session) }.count == 1)
        #expect(device.center.pending[id(session)] != nil)
        #expect(l.store.rest?.token == token)
        setNotifications(false, l, device)                                  // and the last word is off
        await drain(device)
        #expect(device.center.pending[id(session)] == nil)
    }

    // MARK: answers from before the change

    @Test(arguments: [false, true])
    func anAuthorizationAnswerFromBeforeTheChangeAddsNothing(endsOn: Bool) async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        device.center.holdAuthorization = true
        try start(l, device, session)                                       // answer #0 held
        setNotifications(false, l, device)
        if endsOn { setNotifications(true, l, device) }                     // answer #1 held: the current one
        device.center.resolveAuthorization(at: 0)                           // the old answer, setting on or not
        await settle()
        #expect(device.center.addCount == 0)
        device.center.holdAuthorization = false
        while !device.center.heldAuthorization.isEmpty { device.center.resolveAuthorization(); await settle() }
        await drain(device)
        #expect(device.center.addCount == (endsOn ? 1 : 0))
        #expect((device.center.pending[id(session)] != nil) == endsOn)
    }

    @Test(arguments: [false, true])
    func anAddOnItsWayWhenTheSettingChangesBringsNothingOld(endsOn: Bool) async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session)
        await settle()
        #expect(device.center.held.count == 1)                              // added, not answered
        setNotifications(false, l, device)
        if endsOn { setNotifications(true, l, device) }
        await settle()
        device.center.complete(0)                                           // the old add lands late
        await drain(device)
        #expect((device.center.pending[id(session)] != nil) == endsOn)
        if endsOn {
            let deadline = try #require(l.store.rest?.countdown.deadline)
            #expect(RestTimerStore.trigger(of: try #require(device.center.pending[id(session)]), matches: deadline))
        }
    }

    @Test func anAnswerForAManuallyEndedRestAddsNothingAfterTheSettingFlips() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        device.center.holdAuthorization = true
        let token = try start(l, device, session)
        #expect(l.store.finish(sessionId: session, token: token))
        setNotifications(false, l, device)
        setNotifications(true, l, device)
        while !device.center.heldAuthorization.isEmpty { device.center.resolveAuthorization(); await settle() }
        await drain(device)
        #expect(device.center.addCount == 0)
        #expect(device.center.pending.isEmpty)
    }

    @Test func anAnswerFromBeforeAnAccountRoundTripAddsNothing() async throws {
        let device = Device()
        let a = Self.accountA
        let l = launch(device, scope: .account(a))
        let session = UUID()
        device.center.holdAuthorization = true
        try start(l, device, session, owner: a)
        l.authority.update(.account(Self.accountB))
        l.authority.update(.account(a))                                     // A → B → A: the rest is gone
        await settle()
        setNotifications(false, l, device)
        setNotifications(true, l, device)
        while !device.center.heldAuthorization.isEmpty { device.center.resolveAuthorization(); await settle() }
        await drain(device)
        #expect(l.store.rest == nil)
        #expect(device.center.pending[id(session)] == nil)
        #expect(device.center.addCount == 0)
    }

    // MARK: the add-failure budget

    @Test func aDeniedPermissionSpendsNothingAndAGrantLaterSchedules() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        device.center.status = .denied
        try start(l, device, session)
        for _ in 0..<(RestTimerStore.maximumAddFailures + 3) {                // checks, never requests
            await foreground(l)
            await drain(device)
        }
        #expect(device.center.addCount == 0)
        device.center.status = .authorized                                   // allowed in iOS Settings
        await foreground(l)
        await drain(device)
        #expect(device.center.pending[id(session)] != nil)
        #expect(device.center.addCount == 1)
    }

    @Test func aSettingThatWasOffSpendsNothing() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        device.notificationsOn = false
        try start(l, device, session)
        for _ in 0..<(RestTimerStore.maximumAddFailures + 3) { await foreground(l); await drain(device) }
        device.notificationsOn = true                                       // read again, without an explicit "on"
        await foreground(l)
        await drain(device)
        #expect(device.center.pending[id(session)] != nil)
    }

    @Test func turningOnRecoversARestWhoseAddsRanOutOfRetries() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session, seconds: 600)
        await settle()
        for _ in 0..<RestTimerStore.maximumAddFailures {
            while !device.center.held.isEmpty { device.center.complete(0, failing: true); await settle() }
            await foreground(l)
        }
        let adds = device.center.addCount
        await foreground(l)
        #expect(device.center.addCount == adds)                             // out of retries
        setNotifications(false, l, device)
        setNotifications(true, l, device)                                   // the person asks again
        await settle()
        #expect(device.center.addCount == adds + 1)
        device.center.complete(0, failing: true)                            // and that add fails too
        await settle()
        await foreground(l)                                                 // a fresh count: retried
        await drain(device)
        #expect(device.center.addCount == adds + 2)
        #expect(device.center.pending[id(session)] != nil)
    }

    @Test func aSuccessStartsTheCountOver() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session, seconds: 600)
        await settle()
        for _ in 0..<(RestTimerStore.maximumAddFailures - 1) {
            device.center.complete(0, failing: true); await settle()
            await foreground(l)
        }
        await drain(device)                                                 // this one lands
        device.center.removePendingNotificationRequests(withIdentifiers: [id(session)])
        for _ in 0..<(RestTimerStore.maximumAddFailures - 1) {
            await foreground(l)
            device.center.complete(0, failing: true); await settle()
        }
        await foreground(l)
        await drain(device)
        #expect(device.center.pending[id(session)] != nil)                  // two fresh failures: still retried
    }

    @Test func theNextRestOfTheSameWorkoutStartsWithAFullBudget() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        let first = try start(l, device, session, seconds: 600)
        await settle()
        for _ in 0..<RestTimerStore.maximumAddFailures {
            while !device.center.held.isEmpty { device.center.complete(0, failing: true); await settle() }
            await foreground(l)
        }
        #expect(l.store.finish(sessionId: session, token: first))
        try start(l, device, session, seconds: 600)                         // the same workout rests again
        await settle()
        device.center.complete(0, failing: true)
        await settle()
        let adds = device.center.addCount
        await foreground(l)
        await drain(device)
        #expect(device.center.addCount == adds + 1)
        #expect(device.center.pending[id(session)] != nil)
    }

    @Test func aFailureOfASupersededAddCostsTheCurrentOneNothing() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session, seconds: 600)
        await settle()
        setNotifications(false, l, device)
        setNotifications(true, l, device)                                   // a second add, now the current one
        await settle()
        while !device.center.held.isEmpty { device.center.complete(0, failing: true); await settle() }
        // The superseded add's failure did not count: two more retries remain.
        for _ in 0..<(RestTimerStore.maximumAddFailures - 1) {
            let adds = device.center.addCount
            await foreground(l)
            #expect(device.center.addCount == adds + 1)
            while !device.center.held.isEmpty { device.center.complete(0, failing: true); await settle() }
        }
        let adds = device.center.addCount
        await foreground(l)
        #expect(device.center.addCount == adds)
    }

    // MARK: with the reconciliation

    @Test(arguments: [false, true])
    func aListReadBeforeTheSettingChangedDecidesNothing(endsOn: Bool) async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session)
        await drain(device)
        device.center.holdFetches = true
        await foreground(l)                                                 // read with the request in it
        setNotifications(false, l, device)
        if endsOn { setNotifications(true, l, device) }
        await settle()
        device.center.holdFetches = false
        while !device.center.heldFetches.isEmpty { device.center.resolveFetch(); await settle() }
        await drain(device)
        #expect((device.center.pending[id(session)] != nil) == endsOn)
        if endsOn {
            let deadline = try #require(l.store.rest?.countdown.deadline)
            #expect(RestTimerStore.trigger(of: try #require(device.center.pending[id(session)]), matches: deadline))
        }
    }

    @Test func turningOnWhileAForegroundReadsAddsOnce() async throws {
        let device = Device()
        let l = launch(device)
        let session = UUID()
        try start(l, device, session)
        await drain(device)
        setNotifications(false, l, device)
        await drain(device)
        device.center.holdAuthorization = true
        setNotifications(true, l, device)                                   // asking authorization
        await foreground(l)                                                 // sees nothing pending
        await settle()
        let adds = device.center.addCount
        device.center.holdAuthorization = false
        while !device.center.heldAuthorization.isEmpty { device.center.resolveAuthorization(); await settle() }
        await foreground(l)                                                 // and again, the add on its way
        await drain(device)
        #expect(device.center.addCount == adds + 1)
        #expect(device.center.pending[id(session)] != nil)
    }

    @Test func aSettingChangeWhileStorageIsUnreadableIsSettledOnceItRecovers() async throws {
        let device = Device()
        let first = launch(device)
        let session = UUID()
        let token = try start(first, device, session)
        await drain(device)
        device.storage.failReads = true
        let second = launch(device)
        setNotifications(false, second, device)                             // nothing restored to take back yet
        setNotifications(true, second, device)
        await drain(device)
        #expect(second.store.rest == nil)
        device.storage.failReads = false
        await foreground(second)
        await drain(device)
        #expect(second.store.rest?.token == token)
        #expect(device.center.pending[id(session)] != nil)
        #expect(device.center.pending.count == 1)
    }
}

/// The tests above predate `RowRef` (#269) and act on "the row at this key
/// now", which is what they test. These overloads keep that meaning: the row
/// is looked up when the call is made, never held across another action.
@MainActor
extension FreeWorkoutViewModel {
    private func now(_ key: RowKey) -> RowRef? { row(key)?.ref }
    func setWeight(_ kg: Double?, for key: RowKey) { now(key).map { setWeight(kg, for: $0) } }
    func adjustWeight(by delta: Double, for key: RowKey) { now(key).map { adjustWeight(by: delta, for: $0) } }
    func setReps(_ reps: Int, for key: RowKey) { now(key).map { setReps(reps, for: $0) } }
    func adjustReps(by delta: Int, for key: RowKey) { now(key).map { adjustReps(by: delta, for: $0) } }
    func setDuration(_ entry: DurationEntry, for key: RowKey) { now(key).map { setDuration(entry, for: $0) } }
    func setRepsInReserve(_ value: Int?, for key: RowKey) { now(key).map { setRepsInReserve(value, for: $0) } }
    func complete(_ key: RowKey) { now(key).map { complete($0) } }
    func skip(_ key: RowKey) { now(key).map { skip($0) } }
    func removeSet(_ key: RowKey) { now(key).map { removeSet($0) } }
}

/// #269: every row action carries the row it was made for (`RowRef`) and
/// does nothing unless that same row is still at its key — after a removal,
/// a re-add, a completion, a removed exercise, a finish or a scope change.
/// The ones marked RED fail on the index-only code: the action landed on the
/// row that moved into the removed row's place.
@MainActor
struct FreeWorkoutRowIdentityTests {
    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        return ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
    }

    private func results(_ context: ModelContext) -> [StepResult] {
        ((try? context.fetch(FetchDescriptor<StepResult>())) ?? []).sorted { $0.setIndex < $1.setIndex }
    }

    private func launcher(_ context: ModelContext, scope: WorkoutDataScope = .guest,
                          authority: WorkoutScopeAuthority? = nil) -> FreeWorkoutLauncher {
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore())
        launcher.configure(context: context, scope: scope, authority: authority)
        return launcher
    }

    private func benchWorkout(_ launcher: FreeWorkoutLauncher, sets: Int) throws -> (FreeWorkoutViewModel, UUID) {
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let bench = try #require(model.cards.first?.id)
        for _ in 1..<sets { model.addSet(to: bench) }
        return (model, bench)
    }

    private func rows(_ model: FreeWorkoutViewModel, _ stepId: UUID) -> [FreeWorkoutViewModel.SetRow] {
        model.cards.first { $0.id == stepId }?.rows ?? []
    }

    /// Open rows A, B, C weighing 50, 70, 90.
    private func threeOpenRows(_ context: ModelContext) throws -> (FreeWorkoutViewModel, UUID) {
        let (model, bench) = try benchWorkout(launcher(context), sets: 3)
        for (index, kg) in [50.0, 70, 90].enumerated() { model.setWeight(kg, for: rows(model, bench)[index].ref) }
        return (model, bench)
    }

    /// Every row action, all made for `ref`.
    private func everyAction(_ model: FreeWorkoutViewModel, _ ref: FreeWorkoutViewModel.RowRef) {
        model.setWeight(11, for: ref)
        model.adjustWeight(by: 2.5, for: ref)
        model.setReps(3, for: ref)
        model.adjustReps(by: 1, for: ref)
        model.setRepsInReserve(4, for: ref)
        model.setSetType(.warmup, for: ref.identity, at: ref.key)
        model.complete(ref)
        model.skip(ref)
        model.removeSet(ref)
    }

    @Test func rowsHaveDistinctIdentitiesThatSurviveEditsAndAdds() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 3)
        let before = rows(model, bench).map(\.identity)
        #expect(Set(before).count == 3)
        let a = rows(model, bench)[0].ref
        model.setWeight(60, for: a)
        model.setReps(8, for: a)
        model.setSetType(.warmup, for: a.identity, at: a.key)
        model.addSet(to: bench)
        let after = rows(model, bench).map(\.identity)
        #expect(Array(after.prefix(3)) == before)
        #expect(Set(after).count == 4)
        // Same values, still different rows.
        model.setWeight(60, for: rows(model, bench)[1].ref)
        model.setReps(8, for: rows(model, bench)[1].ref)
        #expect(rows(model, bench)[0].identity != rows(model, bench)[1].identity)
    }

    @Test func aRowKeepsItsIdentityWhenARowAboveIsRemoved() throws {
        let context = try makeContext()
        let (model, bench) = try threeOpenRows(context)
        let c = rows(model, bench)[2]
        model.removeSet(rows(model, bench)[0].ref)
        let moved = rows(model, bench)[1]
        #expect(moved.identity == c.identity && moved.key != c.key && moved.weightKg == 90)
        // Acting for the row where it is now works.
        model.setWeight(95, for: moved.ref)
        #expect(rows(model, bench)[1].weightKg == 95)
    }

    /// RED on the index-only code: B's actions landed on C.
    @Test func everyActionForARemovedOpenRowIsRefused() throws {
        let context = try makeContext()
        let (model, bench) = try threeOpenRows(context)
        let b = rows(model, bench)[1].ref
        model.removeSet(b)
        let before = rows(model, bench)
        everyAction(model, b)
        #expect(rows(model, bench) == before)
        #expect(rows(model, bench).map(\.weightKg) == [50, 90])
        #expect(results(context).isEmpty)
    }

    @Test func aRowAddedWhereARemovedOneWasTakesNoneOfItsActions() throws {
        let context = try makeContext()
        let (model, bench) = try benchWorkout(launcher(context), sets: 2)
        let b = rows(model, bench)[1].ref
        model.removeSet(b)
        model.addSet(to: bench)
        let d = rows(model, bench)[1]
        #expect(d.key == b.key && d.identity != b.identity)
        everyAction(model, b)
        #expect(rows(model, bench)[1] == d)
        #expect(results(context).isEmpty)
    }

    /// RED on the index-only code: done B's RIR, weight and skip reached done C.
    @Test func everyActionForARemovedLoggedSetIsRefused() throws {
        let context = try makeContext()
        let (model, bench) = try threeOpenRows(context)
        for index in 0..<3 { model.complete(rows(model, bench)[index].ref) }
        let b = rows(model, bench)[1].ref
        model.setRepsInReserve(1, for: rows(model, bench)[2].ref)
        model.removeSet(b)
        let before = rows(model, bench)
        let recorded = results(context).map { [$0.weightKg, $0.repsInReserve.map(Double.init), $0.done ? 1.0 : 0.0] as [Double?] }
        everyAction(model, b)
        #expect(rows(model, bench) == before)
        #expect(results(context).map { [$0.weightKg, $0.repsInReserve.map(Double.init), $0.done ? 1.0 : 0.0] as [Double?] } == recorded)
        #expect(results(context).map(\.weightKg) == [50, 90])
        #expect(results(context).allSatisfy { $0.setType == .working })
    }

    @Test func actionsLandOnTheirOwnRowAfterAShift() throws {
        let context = try makeContext()
        let (model, bench) = try threeOpenRows(context)
        model.removeSet(rows(model, bench)[0].ref)                       // B, C move up
        let b = rows(model, bench)[0], c = rows(model, bench)[1]
        model.complete(c.ref)
        model.setRepsInReserve(2, for: rows(model, bench)[1].ref)
        model.setSetType(.warmup, for: b.identity, at: b.key)
        model.skip(rows(model, bench)[0].ref)
        let logged = results(context)
        #expect(logged.count == 2)
        #expect(logged[0].setIndex == 0 && !logged[0].done && logged[0].setType == .warmup)
        #expect(logged[1].setIndex == 1 && logged[1].done && logged[1].weightKg == 90 && logged[1].repsInReserve == 2)
    }

    /// An open row once logged is a result: input still carrying its draft
    /// identity changes nothing, and a second ✓ does not log it again.
    @Test func inputMadeForAnOpenRowIsRefusedOnceItIsLogged() throws {
        let context = try makeContext()
        let (model, bench) = try threeOpenRows(context)
        let a = rows(model, bench)[0].ref
        model.complete(a)
        let token = model.activeRest?.token
        model.setWeight(99, for: a)
        model.setReps(1, for: a)
        model.complete(a)
        model.skip(a)
        #expect(results(context).count == 1 && results(context)[0].weightKg == 50 && results(context)[0].done)
        #expect(model.activeRest?.token == token)
        // The logged row takes edits made for it as it is now.
        model.setWeight(52.5, for: rows(model, bench)[0].ref)
        #expect(results(context)[0].weightKg == 52.5)
    }

    @Test func aRemovedExercisesRowsTakeNoAction() throws {
        let context = try makeContext()
        let (model, bench) = try threeOpenRows(context)
        let refs = rows(model, bench).map(\.ref)
        model.removeExercise(bench)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let next = try #require(model.cards.first)
        refs.forEach { everyAction(model, $0) }
        #expect(model.cards == [next])
        #expect(results(context).isEmpty)
    }

    @Test func aFinishedWorkoutTakesNoRowAction() throws {
        let context = try makeContext()
        let (model, bench) = try threeOpenRows(context)
        model.complete(rows(model, bench)[0].ref)
        let refs = rows(model, bench).map(\.ref)
        model.finish()
        let recorded = results(context).map { [$0.setIndex, $0.done ? 1 : 0] }
        refs.forEach { everyAction(model, $0) }
        #expect(results(context).map { [$0.setIndex, $0.done ? 1 : 0] } == recorded)
    }

    @Test func aScopeChangeRefusesEveryRowAction() throws {
        let context = try makeContext()
        let a = UUID()
        let resolver = WorkoutDataScopeResolver(fixed: .account(a))
        let launcher = launcher(context, scope: resolver.scope, authority: resolver.authority)
        let (model, bench) = try benchWorkout(launcher, sets: 2)
        model.complete(rows(model, bench)[0].ref)
        let refs = rows(model, bench).map(\.ref)
        let before = rows(model, bench)
        let recorded = results(context).map { [$0.weightKg, $0.done ? 1.0 : 0.0] }
        for scope in [WorkoutDataScope.account(UUID()), .guest, .undetermined, .account(a)] {
            resolver.authority.update(scope)
            refs.forEach { everyAction(model, $0) }
        }
        #expect(rows(model, bench) == before)
        #expect(results(context).map { [$0.weightKg, $0.done ? 1.0 : 0.0] } == recorded)
    }
}

/// Drop sets in Free Workout: a drop follows its working set (by `setIndex`),
/// is recorded with its own weight, reps, RIR and state, counts in volume and
/// reps, never in working performance, and the group's rest starts only once
/// its last set is done.
@MainActor
struct FreeWorkoutDropSetTests {
    private typealias Ref = FreeWorkoutViewModel.RowRef

    private struct Fixture {
        let context: ModelContext
        let launcher: FreeWorkoutLauncher
    }

    private func fixture() throws -> Fixture {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let clock = RestClock(), expiry = RestExpiryQueue()
        let store = RestTimerStore(notifications: RestNotificationSpy(), notificationsEnabled: { true }, now: { clock.now },
                                   lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                                   scheduleExpiry: { expiry.schedule($0, $1) })
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore(), restTimers: store)
        launcher.configure(context: context, scope: .guest, authority: nil)
        return Fixture(context: context, launcher: launcher)
    }

    private func bench(_ fx: Fixture, sets: Int = 1) throws -> (FreeWorkoutViewModel, UUID) {
        fx.launcher.start()
        let model = try #require(fx.launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let stepId = try #require(model.cards.first?.id)
        for _ in 1..<sets { model.addSet(to: stepId) }
        return (model, stepId)
    }

    private func rows(_ model: FreeWorkoutViewModel, _ stepId: UUID) -> [FreeWorkoutViewModel.SetRow] {
        model.cards.first { $0.id == stepId }?.rows ?? []
    }

    private func results(_ context: ModelContext) -> [StepResult] {
        ((try? context.fetch(FetchDescriptor<StepResult>())) ?? []).sorted { $0.setIndex < $1.setIndex }
    }

    private func ref(_ model: FreeWorkoutViewModel, _ stepId: UUID, _ index: Int) -> Ref { rows(model, stepId)[index].ref }

    @Test func aDropFollowsItsWorkingSetUnnumberedAndStartsFromIt() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.setWeight(100, for: ref(model, bench, 0))
        model.setReps(8, for: ref(model, bench, 0))
        #expect(model.canAddDrop(to: bench))
        model.addDrop(to: bench)
        model.addDrop(to: bench)
        let r = rows(model, bench)
        #expect(r.map(\.setType) == [.working, .drop, .drop])
        #expect(r.map(\.label.shortText) == ["1", "D1", "D2"])
        #expect(r[1].label.spokenText == "セット 1のドロップ1" && r[2].label.spokenText == "セット 1のドロップ2")
        #expect(r[1].weightKg == 100 && r[1].reps == 8 && r[1].state == .draft)
        #expect(Set(r.map(\.identity)).count == 3)
        // The next working set keeps its own number and defaults.
        model.addSet(to: bench)
        #expect(rows(model, bench)[3].setType == .working && rows(model, bench)[3].label == .working(2))
    }

    @Test func noDropAfterAWarmupOrOnATimedExercise() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.setSetType(.warmup, for: rows(model, bench)[0].identity, at: rows(model, bench)[0].key)
        #expect(!model.canAddDrop(to: bench))
        model.addDrop(to: bench)
        #expect(rows(model, bench).count == 1)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        let timed = try #require(model.cards.last)
        #expect(!timed.tracksReps)
        #expect(!model.canAddDrop(to: timed.id))
    }

    @Test func theRestStartsOnlyWhenTheGroupsLastSetIsDone() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        model.complete(ref(model, bench, 0))
        #expect(model.activeRest == nil, "a rest started mid-group")
        model.complete(ref(model, bench, 1))
        #expect(model.activeRest != nil, "no rest once the drop was done")
    }

    @Test func onlyTheGroupsLastDropStartsTheRestAndOnlyOnce() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        model.addDrop(to: bench)
        model.complete(ref(model, bench, 0))
        model.complete(ref(model, bench, 1))
        #expect(model.activeRest == nil, "a rest started at a middle drop")
        let last = ref(model, bench, 2)
        model.complete(last)
        let token = try #require(model.activeRest?.token)
        model.complete(last)                                              // stale: now a result
        model.complete(ref(model, bench, 2))                              // re-record: no new rest
        #expect(model.activeRest?.token == token)
    }

    @Test func skippingTheGroupsDropsStartsTheRestTheDoneSetHeldBack() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        model.addDrop(to: bench)
        model.complete(ref(model, bench, 0))
        model.skip(ref(model, bench, 1))
        #expect(model.activeRest == nil)
        model.skip(ref(model, bench, 2))
        #expect(model.activeRest != nil, "all drops skipped and still no rest")
        // A group with nothing done starts no rest when its drops are skipped.
        model.finishRest(token: try #require(model.activeRest?.token))
        model.addSet(to: bench)
        model.addDrop(to: bench)
        model.skip(ref(model, bench, 3))
        model.skip(ref(model, bench, 4))
        #expect(model.activeRest == nil)
    }

    @Test func theDropCountNamesWhatARemovalTakes() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        #expect(model.dropCount(after: ref(model, bench, 0)) == 0)
        model.complete(ref(model, bench, 0))
        model.addDrop(to: bench)
        model.complete(ref(model, bench, 1))
        model.addDrop(to: bench)
        #expect(model.dropCount(after: ref(model, bench, 0)) == 2)
        #expect(model.dropCount(after: ref(model, bench, 1)) == 0)
        let parent = ref(model, bench, 0)
        model.removeSet(parent)
        // The exercise's last row is cleared, not removed: one open working row.
        #expect(rows(model, bench).map(\.setType) == [.working] && rows(model, bench)[0].state == .draft)
        #expect(results(fx.context).isEmpty)
        #expect(model.dropCount(after: parent) == 0)
    }

    @Test func aDropAddedAfterTheSetWasDoneEndsItsRestUntilTheDropIsDone() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.complete(ref(model, bench, 0))
        let first = try #require(model.activeRest?.token)
        model.addDrop(to: bench)
        #expect(model.activeRest == nil)
        model.complete(ref(model, bench, 1))
        let second = try #require(model.activeRest?.token)
        #expect(second != first)
    }

    @Test func dropsAreRecordedAndCountedInVolumeButNeverAsPerformance() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        // Working 100×8, its drop 80×6 (RIR 0), then working 100×7.
        model.setWeight(100, for: ref(model, bench, 0)); model.setReps(8, for: ref(model, bench, 0))
        model.complete(ref(model, bench, 0))
        model.addDrop(to: bench)
        model.setWeight(80, for: ref(model, bench, 1)); model.setReps(6, for: ref(model, bench, 1))
        model.complete(ref(model, bench, 1))
        model.setRepsInReserve(0, for: ref(model, bench, 1))
        model.addSet(to: bench)
        #expect(rows(model, bench)[2].weightKg == 100, "a working set took its default from the drop")
        model.setReps(7, for: ref(model, bench, 2))
        model.complete(ref(model, bench, 2))

        let logged = results(fx.context)
        #expect(logged.map(\.setType) == [.working, .drop, .working])
        let drop = logged[1]
        #expect(drop.done && drop.weightKg == 80 && drop.actualReps == 6 && drop.repsInReserve == 0)
        #expect(drop.setTypeRaw == "drop")
        let performed = WorkingSetSelection.performedWorkingSets(logged)
        #expect(performed.map(\.setIndex) == [0, 2] && performed.allSatisfy { $0.weightKg == 100 })

        model.finish()
        let summary = try #require(model.completion)
        #expect(summary.totalReps == 8 + 6 + 7)
        #expect(summary.totalVolumeKg == 100 * 8 + 80 * 6 + 100 * 7)
    }

    @Test func thePlannedWorkingCountLeavesDropsOut() {
        let session = UUID(), step = UUID()
        func result(_ index: Int, _ type: WorkoutSetType) -> StepResult {
            StepResult(sessionId: session, stepId: step, setIndex: index, done: true, actualReps: 8,
                       plannedSetsAtExecution: 4, setTypeRaw: type.storedRawValue)
        }
        let record = [result(0, .working), result(1, .drop), result(2, .drop), result(3, .working)]
        let planned = WorkingSetSelection.plannedWorkingSetCount(recordResults: record)
        #expect(planned.count == 2 && !planned.isInconsistent)
    }

    @Test func removingAWorkingSetTakesItsDropsAndNothingElse() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        model.addDrop(to: bench)
        model.addSet(to: bench)
        model.setWeight(60, for: ref(model, bench, 3))
        let next = rows(model, bench)[3]
        model.removeSet(ref(model, bench, 0))
        #expect(rows(model, bench).count == 1)
        #expect(rows(model, bench)[0].identity == next.identity && rows(model, bench)[0].weightKg == 60)
        // A drop alone goes alone.
        model.addDrop(to: bench)
        model.addDrop(to: bench)
        model.removeSet(ref(model, bench, 1))
        #expect(rows(model, bench).map(\.setType) == [.working, .drop])
    }

    @Test func aDropAndASetWithDropsKeepTheirKind() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        #expect(!model.acceptsSetType(rows(model, bench)[0].key))
        #expect(!model.acceptsSetType(rows(model, bench)[1].key))
        let working = rows(model, bench)[0]
        model.setSetType(.warmup, for: working.identity, at: working.key)
        #expect(rows(model, bench).map(\.setType) == [.working, .drop])
    }

    @Test func aStaleActionForARemovedDropIsRefused() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        let drop = ref(model, bench, 1)
        model.removeSet(drop)
        model.addSet(to: bench)
        let after = rows(model, bench)
        model.setWeight(5, for: drop)
        model.complete(drop)
        #expect(rows(model, bench) == after)
        #expect(results(fx.context).isEmpty)
    }

    @Test func historyNumbersWorkingSetsAroundTheirDrops() {
        let labels = SetTypeNumbering.labels([(0, .warmup), (1, .working), (2, .drop), (3, .working), (4, .drop), (5, .drop)])
        #expect(labels[0] == .warmup && labels[1] == .working(1) && labels[2] == .drop(set: 1, number: 1))
        #expect(labels[3] == .working(2) && labels[4] == .drop(set: 2, number: 1) && labels[5] == .drop(set: 2, number: 2))
        // A stray drop read from storage (first, or after a warm-up) names no set.
        let stray = SetTypeNumbering.labels([(0, .drop), (1, .warmup), (2, .drop), (3, .working)])
        #expect(stray[0] == .drop(set: 0, number: 1) && stray[2] == .drop(set: 0, number: 1) && stray[3] == .working(1))
        #expect(SetTypeNumbering.Label.drop(set: 0, number: 1).spokenText == "ドロップ1")
    }

    @Test func anOpenDropSurvivesClosingAndResumingTheScreen() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        let drop = rows(model, bench)[1]
        fx.launcher.workoutScreenClosed(model)
        fx.launcher.resume(try #require(fx.launcher.candidates.first))
        let reopened = try #require(fx.launcher.presented)
        #expect(rows(reopened, bench).map(\.setType) == [.working, .drop])
        #expect(rows(reopened, bench)[1].identity == drop.identity)
    }
}

/// Removing a drop added after a done set brings that set's rest back with
/// the time it had left — never restarted, never after its deadline, never
/// over another rest, and under a new token.
@MainActor
struct FreeWorkoutHeldRestTests {
    private func fixture() throws -> (FreeWorkoutLauncher, RestClock, ModelContext) {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let clock = RestClock(), expiry = RestExpiryQueue()
        let store = RestTimerStore(notifications: RestNotificationSpy(), notificationsEnabled: { true }, now: { clock.now },
                                   lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                                   scheduleExpiry: { expiry.schedule($0, $1) })
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore(), restTimers: store)
        launcher.configure(context: context, scope: .guest, authority: nil)
        return (launcher, clock, context)
    }

    private func bench(_ launcher: FreeWorkoutLauncher) throws -> (FreeWorkoutViewModel, UUID) {
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        return (model, try #require(model.cards.first?.id))
    }

    private func ref(_ model: FreeWorkoutViewModel, _ stepId: UUID, _ index: Int) -> FreeWorkoutViewModel.RowRef {
        model.cards.first { $0.id == stepId }!.rows[index].ref
    }

    @Test func removingTheDropBringsTheRestBackWithItsTimeLeft() throws {
        let (launcher, clock, _) = try fixture()
        let (model, bench) = try bench(launcher)
        model.complete(ref(model, bench, 0))
        let first = try #require(model.activeRest)
        clock.now = clock.now.addingTimeInterval(30)
        model.addDrop(to: bench)
        #expect(model.activeRest == nil)
        clock.now = clock.now.addingTimeInterval(10)
        model.removeSet(ref(model, bench, 1))
        let back = try #require(model.activeRest)
        #expect(back.countdown.deadline == first.countdown.deadline)
        #expect(back.countdown.remainingSeconds(now: clock.now) == 120 - 40)
        #expect(back.token != first.token)
        model.finishRest(token: first.token)                              // the ended rest's token acts on nothing
        #expect(model.activeRest?.token == back.token)
    }

    @Test func noRestComesBackAfterItsDeadline() throws {
        let (launcher, clock, _) = try fixture()
        let (model, bench) = try bench(launcher)
        model.complete(ref(model, bench, 0))
        model.addDrop(to: bench)
        clock.now = clock.now.addingTimeInterval(121)
        model.removeSet(ref(model, bench, 1))
        #expect(model.activeRest == nil)
    }

    @Test func noRestComesBackOnceAnythingElseHappened() throws {
        let (launcher, _, _) = try fixture()
        let (model, bench) = try bench(launcher)
        // The drop was done or skipped: its own rest rules apply instead.
        model.complete(ref(model, bench, 0))
        model.addDrop(to: bench)
        model.skip(ref(model, bench, 1))
        let afterSkip = model.activeRest?.token
        model.removeSet(ref(model, bench, 1))
        #expect(model.activeRest?.token == afterSkip)
        // Two drops: removing one keeps holding, removing both brings it back.
        model.addSet(to: bench)
        model.complete(ref(model, bench, 1))
        model.addDrop(to: bench)
        model.addDrop(to: bench)
        model.removeSet(ref(model, bench, 3))
        #expect(model.activeRest == nil)
        model.removeSet(ref(model, bench, 2))
        #expect(model.activeRest != nil)
    }

    @Test func noRestComesBackAfterTheWorkoutEnds() throws {
        let (launcher, _, context) = try fixture()
        let (model, bench) = try bench(launcher)
        model.complete(ref(model, bench, 0))
        model.addDrop(to: bench)
        let drop = ref(model, bench, 1)
        model.finish()
        model.removeSet(drop)
        #expect(model.activeRest == nil)
        #expect(((try? context.fetch(FetchDescriptor<StepResult>())) ?? []).count == 1)
    }
}

// MARK: - Explicit drop parents (V18)

@MainActor
struct FreeWorkoutDropParentTests {
    private struct Fixture {
        let context: ModelContext
        let launcher: FreeWorkoutLauncher
    }

    private func fixture() throws -> Fixture {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let clock = RestClock(), expiry = RestExpiryQueue()
        let store = RestTimerStore(notifications: RestNotificationSpy(), notificationsEnabled: { true }, now: { clock.now },
                                   lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                                   scheduleExpiry: { expiry.schedule($0, $1) })
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore(), restTimers: store)
        launcher.configure(context: context, scope: .guest, authority: nil)
        return Fixture(context: context, launcher: launcher)
    }

    private func bench(_ fx: Fixture) throws -> (FreeWorkoutViewModel, UUID) {
        fx.launcher.start()
        let model = try #require(fx.launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        return (model, try #require(model.cards.first?.id))
    }

    private func rows(_ model: FreeWorkoutViewModel, _ stepId: UUID) -> [FreeWorkoutViewModel.SetRow] {
        model.cards.first { $0.id == stepId }?.rows ?? []
    }

    private func results(_ context: ModelContext) -> [StepResult] {
        ((try? context.fetch(FetchDescriptor<StepResult>())) ?? []).sorted { $0.setIndex < $1.setIndex }
    }

    private func ref(_ model: FreeWorkoutViewModel, _ stepId: UUID, _ index: Int) -> FreeWorkoutViewModel.RowRef {
        rows(model, stepId)[index].ref
    }

    @Test func dropsRecordedAfterTheirSetStoreItAsTheirParent() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        model.addDrop(to: bench)
        for index in 0..<3 { model.complete(ref(model, bench, index)) }
        let r = results(fx.context)
        #expect(r.map(\.setType) == [.working, .drop, .drop])
        #expect(r[0].dropParentResultId == nil)
        #expect(r[1].dropParentResultId == r[0].id && r[2].dropParentResultId == r[0].id)
        #expect(rows(model, bench).map(\.label.shortText) == ["1", "D1", "D2"])
    }

    @Test func aDropRecordedBeforeItsSetIsLinkedWhenTheSetIs() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        model.complete(ref(model, bench, 1))
        #expect(results(fx.context).first { $0.setType == .drop }?.dropParentResultId == nil)
        model.complete(ref(model, bench, 0))
        let r = results(fx.context)
        #expect(r[1].dropParentResultId == r[0].id)
    }

    @Test func aSkippedSetIsStillItsDropsParent() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        model.skip(ref(model, bench, 0))
        model.complete(ref(model, bench, 1))
        let r = results(fx.context)
        #expect(!r[0].done && r[1].dropParentResultId == r[0].id)
    }

    @Test func eachGroupKeepsItsOwnParentAcrossRemovals() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        model.addSet(to: bench)
        model.addDrop(to: bench)
        for index in 0..<4 { model.complete(ref(model, bench, index)) }
        var r = results(fx.context)
        let secondSet = r[2].id
        #expect(r[1].dropParentResultId == r[0].id && r[3].dropParentResultId == secondSet)

        // Removing the first set takes its drop with it; the second group
        // moves up two places and keeps its parent.
        model.removeSet(ref(model, bench, 0))
        r = results(fx.context)
        #expect(r.map(\.setIndex) == [0, 1])
        #expect(r[0].id == secondSet && r[1].dropParentResultId == secondSet)
        #expect(rows(model, bench).map(\.label.shortText) == ["1", "D1"])
    }

    @Test func removingOneDropLeavesTheOthersLinked() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.addDrop(to: bench)
        model.addDrop(to: bench)
        for index in 0..<3 { model.complete(ref(model, bench, index)) }
        let parent = results(fx.context)[0].id
        model.removeSet(ref(model, bench, 1))
        let r = results(fx.context)
        #expect(r.count == 2 && r[1].dropParentResultId == parent)
    }

    @Test func dropTotalsAndPerformanceAreUnchanged() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.setWeight(100, for: ref(model, bench, 0))
        model.setReps(8, for: ref(model, bench, 0))
        model.addDrop(to: bench)
        model.setWeight(80, for: ref(model, bench, 1))
        model.setReps(6, for: ref(model, bench, 1))
        model.complete(ref(model, bench, 0))
        model.complete(ref(model, bench, 1))
        let r = results(fx.context)
        #expect(r[1].dropParentResultId == r[0].id)
        let working = WorkingSetSelection.performedWorkingSets(r)
        #expect(working.map(\.id) == [r[0].id])
    }
}

// MARK: - Durable Free Workout drafts (#289)

/// A relaunch is a new draft store and launcher over the same storage and
/// the same model store — the restore path, not a real process exit.
@MainActor
@Suite struct DurableFreeWorkoutDraftTests {
    private typealias RowKey = FreeWorkoutViewModel.RowKey

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        return ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
    }

    private func store(_ storage: MemoryRestSnapshotStorage) -> FreeWorkoutDraftStore {
        FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() })
    }

    private func launcher(_ context: ModelContext, _ drafts: FreeWorkoutDraftStore,
                          scope: WorkoutDataScope = .guest) -> FreeWorkoutLauncher {
        let launcher = FreeWorkoutLauncher(drafts: drafts)
        launcher.configure(context: context, scope: scope)
        return launcher
    }

    /// Opens the scope's leftover workout as a relaunched app would.
    private func relaunch(_ context: ModelContext, _ storage: MemoryRestSnapshotStorage,
                          scope: WorkoutDataScope = .guest) throws -> (FreeWorkoutDraftStore, FreeWorkoutViewModel) {
        let drafts = store(storage)
        let launcher = launcher(context, drafts, scope: scope)
        launcher.resume(try #require(launcher.candidates.first))
        return (drafts, try #require(launcher.presented))
    }

    /// A workout with one exercise: a warm-up, a working set with typed
    /// values, and a drop under the last working set.
    private func typedWorkout(_ context: ModelContext, _ storage: MemoryRestSnapshotStorage,
                              scope: WorkoutDataScope = .guest) throws -> FreeWorkoutViewModel {
        let launcher = launcher(context, store(storage), scope: scope)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let stepId = try #require(model.cards.first?.id)
        while model.cards[0].rows.count < 2 { model.addSet(to: stepId) }
        let first = model.cards[0].rows[0]
        model.setSetType(.warmup, for: first.identity, at: first.key)
        model.setWeight(40, for: model.cards[0].rows[0].ref)
        model.setWeight(82.5, for: model.cards[0].rows[1].ref)
        model.setReps(7, for: model.cards[0].rows[1].ref)
        model.addDrop(to: stepId)
        model.setWeight(60, for: try #require(model.cards[0].rows.last).ref)
        return model
    }

    @Test func typedRowsTheirKindsAndIdentitiesSurviveARelaunch() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let before = try typedWorkout(context, storage).cards[0].rows

        let (_, after) = try relaunch(context, storage)
        let rows = after.cards[0].rows
        #expect(rows.map(\.setType) == before.map(\.setType))
        #expect(rows.first?.setType == .warmup)
        #expect(rows.last?.setType == .drop)
        #expect(rows.map(\.identity) == before.map(\.identity))
        #expect(rows.map(\.weightKg) == before.map(\.weightKg))
        #expect(rows[1].weightKg == 82.5 && rows[1].reps == 7)
        #expect(rows.last?.weightKg == 60)
        #expect(rows.allSatisfy { $0.state == .draft })
    }

    @Test func aTypedDurationSurvivesARelaunch() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let launcher = launcher(context, store(storage))
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミルウォームアップ")
        model.setDuration(DurationEntry(minutes: "1", seconds: "30"), for: model.cards[0].rows[0].ref)

        let (_, after) = try relaunch(context, storage)
        #expect(after.cards[0].rows[0].duration == DurationEntry(minutes: "1", seconds: "30"))
    }

    @Test func aSetLoggedAfterTheLastDraftSaveKeepsItsRecord() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        // The process ends after the set is saved, before its draft is:
        // the file still holds the open row.
        storage.failWrites = true
        storage.failRemoves = true
        model.complete(model.cards[0].rows[1].ref)
        let logged = try #require(model.cards[0].rows[1])
        #expect(logged.state == .done)

        storage.failWrites = false
        storage.failRemoves = false
        let (drafts, after) = try relaunch(context, storage)
        #expect(after.cards[0].rows[1].state == .done)
        #expect(after.cards[0].rows[1].identity == logged.identity)
        #expect(drafts.drafts(for: after.id)[RowKey(stepId: after.cards[0].id, setIndex: 1)] == nil)
        #expect(after.unsavedDurationEdits.isEmpty)
        let results = after.session.steps.flatMap { after.session.results(for: $0) }
        #expect(results.count == 1)
        // The other open rows are still there.
        #expect(after.cards[0].rows.first?.setType == .warmup)
        #expect(after.cards[0].rows.last?.setType == .drop)
    }

    @Test func aRemovedRowStaysRemovedAfterARelaunch() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        let count = model.cards[0].rows.count
        model.removeSet(model.cards[0].rows[0].ref)          // the warm-up
        let before = model.cards[0].rows

        let (_, after) = try relaunch(context, storage)
        #expect(after.cards[0].rows.count == count - 1)
        #expect(after.cards[0].rows.map(\.identity) == before.map(\.identity))
        #expect(after.cards[0].rows.map(\.setType) == before.map(\.setType))
        #expect(!after.cards[0].rows.contains { $0.setType == .warmup })
    }

    @Test func removingAWorkingSetTakesItsDropAcrossARelaunch() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        let parent = model.cards[0].rows[model.cards[0].rows.count - 2]
        model.removeSet(parent.ref)

        let (_, after) = try relaunch(context, storage)
        #expect(!after.cards[0].rows.contains { $0.setType == .drop })
        #expect(after.cards[0].rows.map(\.identity) == model.cards[0].rows.map(\.identity))
    }

    /// The rows are saved at once; the draft file a main-queue turn later.
    /// A process that ends in between leaves the file from before the
    /// removal: its rows must not land on the rows that moved up.
    @Test func aRemovalTheDraftFileMissedNeverShiftsDraftsOntoOtherRows() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        var pending: [@MainActor () -> Void] = []
        let drafts = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { pending.append($0) })
        let launcher = launcher(context, drafts)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let stepId = try #require(model.cards.first?.id)
        while model.cards[0].rows.count < 3 { model.addSet(to: stepId) }
        let first = model.cards[0].rows[0]
        model.setSetType(.warmup, for: first.identity, at: first.key)
        model.setWeight(40, for: model.cards[0].rows[0].ref)
        model.setWeight(82.5, for: model.cards[0].rows[1].ref)
        pending.forEach { $0() }; pending = []

        model.removeSet(model.cards[0].rows[0].ref)          // the warm-up; file not written yet
        #expect(!pending.isEmpty)

        let (_, after) = try relaunch(context, storage)
        let rows = after.cards[0].rows
        #expect(rows.count == 2)
        #expect(!rows.contains { $0.setType == .warmup })
        #expect(!rows.contains { $0.weightKg == 40 })
        #expect(rows[0].identity != first.identity)
    }

    @Test func draftsSavedWithoutARowCountAreDropped() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        var snapshot = try JSONDecoder().decode(FreeWorkoutDraftSnapshot.self, from: try #require(storage.data))
        snapshot.sessions = snapshot.sessions.map { session in
            .init(sessionId: session.sessionId, ownerAccountID: session.ownerAccountID, rows: session.rows.map { row in
                var row = row
                row.stepSets = nil
                return row
            })
        }
        storage.data = try JSONEncoder().encode(snapshot)

        let (_, after) = try relaunch(context, storage)
        #expect(after.id == model.id)
        #expect(after.cards[0].rows.allSatisfy { $0.setType == .working })
        #expect(after.cards[0].rows[1].weightKg != 82.5)
    }

    /// Neither the write nor the removal can reach the file: the file from
    /// before stays, but a set logged since keeps its record.
    @Test func aStaleFileThatCouldNotBeRemovedNeverOverridesARecord() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        let stale = storage.data
        storage.failWrites = true
        storage.failRemoves = true
        model.setWeight(100, for: model.cards[0].rows[1].ref)
        model.complete(model.cards[0].rows[1].ref)
        #expect(storage.data == stale)
        storage.failWrites = false
        storage.failRemoves = false

        let (_, after) = try relaunch(context, storage)
        let row = after.cards[0].rows[1]
        #expect(row.state == .done && row.weightKg == 100)
        #expect(after.session.steps.flatMap { after.session.results(for: $0) }.count == 1)
    }

    @Test func finishingOrDiscardingLeavesNoDraftsOnDisk() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        #expect(storage.data != nil)
        model.discard()
        #expect(storage.data == nil)

        let second = try typedWorkout(context, storage)
        second.complete(second.cards[0].rows[1].ref)
        second.finish()
        #expect(storage.data == nil)
    }

    @Test func draftsOfAWorkoutFinishedElsewhereArePrunedAtLaunch() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        // Finished while the draft file could not be updated.
        storage.failWrites = true
        storage.failRemoves = true
        model.complete(model.cards[0].rows[1].ref)
        model.finish()
        storage.failWrites = false
        storage.failRemoves = false

        let drafts = store(storage)
        #expect(drafts.sessionIds == [model.id])
        let launcher = launcher(context, drafts)
        #expect(launcher.candidates.isEmpty)
        #expect(drafts.sessionIds.isEmpty)
        #expect(storage.data == nil)
    }

    @Test func anotherAccountsDraftsAreNeitherShownNorErased() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let a = UUID(), b = UUID()
        let model = try typedWorkout(context, storage, scope: .account(a))

        let drafts = store(storage)
        let other = launcher(context, drafts, scope: .account(b))
        #expect(other.candidates.isEmpty)
        #expect(!drafts.drafts(for: model.id).isEmpty)

        let guest = launcher(context, drafts, scope: .guest)
        #expect(guest.candidates.isEmpty)
        #expect(!drafts.drafts(for: model.id).isEmpty)

        let (_, back) = try relaunch(context, storage, scope: .account(a))
        #expect(back.cards[0].rows.first?.setType == .warmup)
    }

    @Test func draftsSavedUnderAnotherOwnerAreDroppedWhenTheWorkoutOpens() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        // The file names the guest's workout under some account.
        var snapshot = try JSONDecoder().decode(FreeWorkoutDraftSnapshot.self, from: try #require(storage.data))
        snapshot.sessions = snapshot.sessions.map { .init(sessionId: $0.sessionId, ownerAccountID: UUID(), rows: $0.rows) }
        storage.data = try JSONEncoder().encode(snapshot)

        let (drafts, after) = try relaunch(context, storage)
        #expect(after.id == model.id)
        #expect(after.cards[0].rows.allSatisfy { $0.setType == .working })
        #expect(after.cards[0].rows[1].weightKg != 82.5)
        #expect(drafts.drafts(for: after.id).values.allSatisfy { !$0.isUserChoice })
    }

    @Test func aDamagedFileIsDroppedAndAnotherVersionIsNeverOverwritten() throws {
        let damaged = MemoryRestSnapshotStorage()
        damaged.data = Data("not json".utf8)
        let fresh = store(damaged)
        #expect(fresh.sessionIds.isEmpty)
        #expect(damaged.data == nil)

        let future = MemoryRestSnapshotStorage()
        let bytes = Data(#"{"version":99,"sessions":[]}"#.utf8)
        future.data = bytes
        let drafts = store(future)
        drafts.set([RowKey(stepId: UUID(), setIndex: 0): .init(weightKg: 50, reps: 5, edited: true)],
                   for: UUID(), ownerAccountID: nil)
        drafts.flush()
        #expect(future.data == bytes)
        #expect(future.writes == 0)
    }

    @Test func anUnreadableFileIsNotWrittenOverUntilItIsRead() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        let saved = storage.data

        storage.failReads = true
        let drafts = store(storage)
        drafts.set([RowKey(stepId: UUID(), setIndex: 0): .init(weightKg: 50, reps: 5, edited: true)],
                   for: UUID(), ownerAccountID: nil)
        #expect(storage.data == saved)

        storage.failReads = false
        drafts.flush()
        let snapshot = try JSONDecoder().decode(FreeWorkoutDraftSnapshot.self, from: try #require(storage.data))
        #expect(snapshot.sessions.count == 2)
        #expect(snapshot.sessions.contains { $0.sessionId == model.id })
    }

    @Test func aFailedWriteLeavesNoOlderDraftBehind() throws {
        let context = try makeContext()
        let storage = MemoryRestSnapshotStorage()
        let model = try typedWorkout(context, storage)
        storage.failWrites = true
        model.setWeight(90, for: model.cards[0].rows[1].ref)
        #expect(storage.data == nil)
        // Memory keeps the value for this process.
        #expect(model.cards[0].rows[1].weightKg == 90)
    }

    @Test func editsInOneTurnAreWrittenOnce() throws {
        let storage = MemoryRestSnapshotStorage()
        var pending: [@MainActor () -> Void] = []
        let drafts = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { pending.append($0) })
        let session = UUID(), step = UUID()
        for reps in 1...5 {
            drafts.set([RowKey(stepId: step, setIndex: 0): .init(weightKg: 50, reps: reps, edited: true)],
                       for: session, ownerAccountID: nil)
        }
        #expect(storage.writes == 0)
        #expect(pending.count == 1)
        pending.forEach { $0() }
        #expect(storage.writes == 1)
        let snapshot = try JSONDecoder().decode(FreeWorkoutDraftSnapshot.self, from: try #require(storage.data))
        #expect(snapshot.sessions.first?.rows.first?.reps == 5)
    }
}

// MARK: - Superset plan (#295)

struct SupersetPlanTests {
    private typealias Item = SupersetPlan.Item
    private let routine = UUID()

    private func item(_ order: Int, sets: Int, rest: Int = 90, group: UUID? = nil,
                      routine: UUID? = nil, id: UUID = UUID()) -> Item {
        Item(stepId: id, routineId: routine ?? self.routine, order: order, sets: sets, restSeconds: rest, groupId: group)
    }

    private func names(_ plan: SupersetPlan, _ labels: [UUID: String]) -> [String] {
        plan.slots.map { "\(labels[$0.stepId]!)\($0.setIndex + 1)" }
    }

    @Test func roundsSkipMembersWithNoSetLeftAndNothingIsMadeUp() {
        let g = UUID()
        let a = item(0, sets: 3, rest: 30, group: g), b = item(1, sets: 2, rest: 45, group: g), c = item(2, sets: 1, rest: 120, group: g)
        let plan = SupersetPlan(routineId: routine, items: [c, a, b])
        #expect(names(plan, [a.stepId: "A", b.stepId: "B", c.stepId: "C"]) == ["A1", "B1", "C1", "A2", "B2", "A3"])
        // No rest inside a round; the group's rest (the last member's) after each round, also when C has no set left.
        #expect(plan.slots.map(\.restAfterSeconds) == [0, 0, 120, 0, 120, 120])
        #expect(plan.slots.map(\.endsRound) == [false, false, true, false, true, true])
        #expect(plan.slots.map(\.endsGroup) == [false, false, false, false, false, true])
        #expect(plan.slots.map(\.round) == [0, 0, 0, 1, 1, 2])
        #expect(plan.slots.map(\.position) == [0, 1, 2, 0, 1, 0])
        // Each member keeps exactly its planned sets.
        #expect(plan.slots.filter { $0.stepId == a.stepId }.count == 3)
        #expect(plan.slots.filter { $0.stepId == b.stepId }.count == 2)
        #expect(plan.slots.filter { $0.stepId == c.stepId }.count == 1)
    }

    @Test func plainExercisesAndSeveralGroupsMixInOrder() {
        let g1 = UUID(), g2 = UUID()
        let warm = item(0, sets: 1, rest: 30)
        let a = item(1, sets: 2, rest: 10, group: g1), b = item(2, sets: 2, rest: 60, group: g1)
        let plain = item(3, sets: 2, rest: 90)
        let c = item(4, sets: 1, rest: 15, group: g2), d = item(5, sets: 1, rest: 75, group: g2)
        let plan = SupersetPlan(routineId: routine, items: [d, plain, b, warm, c, a].shuffled())
        let labels = [warm.stepId: "W", a.stepId: "A", b.stepId: "B", plain.stepId: "P", c.stepId: "C", d.stepId: "D"]
        #expect(names(plan, labels) == ["W1", "A1", "B1", "A2", "B2", "P1", "P2", "C1", "D1"])
        #expect(plan.slots.map(\.restAfterSeconds) == [30, 0, 60, 0, 60, 90, 90, 0, 75])
        #expect(plan.slots.filter { $0.groupId == nil }.allSatisfy { $0.position == nil && $0.round == nil })
        #expect(plan.blocks.count == 4)
    }

    @Test func aGroupNeedsTwoMembersOfTheSameRoutine() {
        let g = UUID()
        let lone = item(0, sets: 2, group: g)
        let elsewhere = item(1, sets: 2, group: g, routine: UUID())
        let plan = SupersetPlan(routineId: routine, items: [lone, elsewhere])
        #expect(plan.blocks == [.single(lone)])
        #expect(plan.slots.allSatisfy { $0.groupId == nil })
        #expect(plan.execution(of: lone.stepId) == nil)
        #expect(plan.execution(of: elsewhere.stepId) == nil)
    }

    @Test func aSplitGroupRunsAsPlainExercisesWithNothingMovedLostOrRepeated() {
        let g = UUID()
        let a = item(0, sets: 2, rest: 5, group: g), x = item(1, sets: 1), b = item(2, sets: 1, rest: 50, group: g)
        let plan = SupersetPlan(routineId: routine, items: [a, x, b])
        #expect(names(plan, [a.stepId: "A", x.stepId: "X", b.stepId: "B"]) == ["A1", "A2", "X1", "B1"])
        #expect(plan.slots.allSatisfy { $0.groupId == nil })
        #expect(plan.slots.map(\.restAfterSeconds) == [5, 5, 90, 50])
        #expect(plan.execution(of: a.stepId) == nil)
    }

    @Test func zeroSetMembersAndAGroupLeftWithOneMemberLoseNothing() {
        let g = UUID(), h = UUID()
        let a = item(0, sets: 0, group: g), b = item(1, sets: 2, rest: 40, group: g)
        let lone = item(2, sets: 1, group: h)
        let plan = SupersetPlan(routineId: routine, items: [a, b, lone])
        #expect(names(plan, [a.stepId: "A", b.stepId: "B", lone.stepId: "L"]) == ["B1", "B2", "L1"])
        #expect(plan.slots.map(\.position) == [1, 1, nil])
        #expect(plan.slots.map(\.restAfterSeconds) == [40, 40, 90])
        // Every planned set appears exactly once.
        #expect(Set(plan.slots.map { "\($0.stepId)-\($0.setIndex)" }).count == plan.slots.count)
    }

    private typealias Rec = SupersetPlan.RecordedSet

    @Test func aRunnerDropBelongsToItsParentsRoundAndStartsNoRestMidRound() {
        let g = UUID()
        let a = item(0, sets: 2, group: g), b = item(1, sets: 2, rest: 60, group: g)
        let plan = SupersetPlan(routineId: routine, items: [a, b])
        let a1 = Rec(id: UUID(), stepId: a.stepId, setIndex: 0)
        // Runner drops sit past the planned range (setIndex 2, 3): never a round.
        let d1 = Rec(id: UUID(), stepId: a.stepId, setIndex: 2, setType: .drop, dropParentResultId: a1.id)
        let d2 = Rec(id: UUID(), stepId: a.stepId, setIndex: 3, setType: .drop, dropParentResultId: a1.id)
        let records = [a1, d1, d2]
        for drop in [d1, d2] {
            let owner = plan.owningSlot(of: drop, among: records, numbering: .setIndex)
            #expect(owner?.setIndex == 0 && owner?.round == 0)
            // A1 → A1-D1 → A1-D2 → B1: no rest after the drops, B1 is next.
            #expect(owner?.restAfterSeconds == 0 && owner?.endsRound == false)
            #expect(plan.next(after: a.stepId, setIndex: owner!.setIndex)?.stepId == b.stepId)
        }
    }

    @Test func aDropWithAWrongParentFallsBackToNothing() {
        let g = UUID()
        let a = item(0, sets: 2, group: g), b = item(1, sets: 2, group: g)
        let plan = SupersetPlan(routineId: routine, items: [a, b])
        let a1 = Rec(id: UUID(), stepId: a.stepId, setIndex: 0)
        let b1 = Rec(id: UUID(), stepId: b.stepId, setIndex: 0)
        let warm = Rec(id: UUID(), stepId: a.stepId, setIndex: 1, setType: .warmup)
        let records = [a1, b1, warm]
        for parent in [UUID(), b1.id, warm.id] as [UUID?] + [nil] {
            let drop = Rec(id: UUID(), stepId: a.stepId, setIndex: 2, setType: .drop, dropParentResultId: parent)
            #expect(plan.owningSlot(of: drop, among: records, numbering: .setIndex) == nil)
        }
        #expect(plan.owningSlot(of: warm, among: records, numbering: .setIndex) == nil)
        // A working index past the plan is no slot either.
        #expect(plan.owningSlot(of: Rec(id: UUID(), stepId: a.stepId, setIndex: 5), among: records, numbering: .setIndex) == nil)
    }

    @Test func freeWorkoutCountsWorkingSetsPastWarmupsAndDrops() {
        let g = UUID()
        let a = item(0, sets: 2, group: g), b = item(1, sets: 2, rest: 60, group: g)
        let plan = SupersetPlan(routineId: routine, items: [a, b])
        // Saved order: W(0) · A-1(1) · drop(2) · A-2 skipped(3).
        let w = Rec(id: UUID(), stepId: a.stepId, setIndex: 0, setType: .warmup)
        let first = Rec(id: UUID(), stepId: a.stepId, setIndex: 1)
        let drop = Rec(id: UUID(), stepId: a.stepId, setIndex: 2, setType: .drop, dropParentResultId: first.id)
        let second = Rec(id: UUID(), stepId: a.stepId, setIndex: 3)
        let records = [w, first, drop, second]
        #expect(plan.owningSlot(of: w, among: records, numbering: .workingOrdinal) == nil)
        #expect(plan.owningSlot(of: first, among: records, numbering: .workingOrdinal)?.round == 0)
        #expect(plan.owningSlot(of: drop, among: records, numbering: .workingOrdinal)?.round == 0)
        #expect(plan.owningSlot(of: second, among: records, numbering: .workingOrdinal)?.round == 1)
        // Raw index 1 would wrongly read as round 1.
        #expect(plan.owningSlot(of: first, among: records, numbering: .setIndex)?.round == 1)
    }

    @Test func aRoutineWithoutGroupsRunsExactlyAsBefore() {
        let a = item(0, sets: 3, rest: 45), b = item(1, sets: 2, rest: 90)
        let plan = SupersetPlan(routineId: routine, items: [b, a])
        #expect(names(plan, [a.stepId: "A", b.stepId: "B"]) == ["A1", "A2", "A3", "B1", "B2"])
        #expect(plan.slots.map(\.restAfterSeconds) == [45, 45, 45, 90, 90])
        #expect(plan.slots.allSatisfy { $0.groupId == nil && $0.round == nil && !$0.endsRound })
    }

    @Test func positionsAreZeroBasedAndTiesAreBrokenDeterministically() throws {
        let g = UUID()
        let first = item(0, sets: 1, group: g, id: try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001")))
        let second = item(0, sets: 1, group: g, id: try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002")))
        let plan = SupersetPlan(routineId: routine, items: [second, first])
        #expect(plan.execution(of: first.stepId)?.position == 0)
        #expect(plan.execution(of: second.stepId)?.position == 1)
        #expect(plan.execution(of: second.stepId)?.groupId == g)
        #expect(plan == SupersetPlan(routineId: routine, items: [first, second]))
    }

    @Test func nextFollowsPlannedSetsAndNeverADrop() {
        let g = UUID()
        let a = item(0, sets: 2, group: g), b = item(1, sets: 2, rest: 60, group: g)
        let plan = SupersetPlan(routineId: routine, items: [a, b])
        #expect(plan.next(after: a.stepId, setIndex: 0)?.stepId == b.stepId)
        let afterB1 = plan.next(after: b.stepId, setIndex: 0)
        #expect(afterB1?.stepId == a.stepId && afterB1?.setIndex == 1)
        #expect(plan.next(after: b.stepId, setIndex: 1) == nil)
        // A drop of A1 is recorded past the planned range: not a slot.
        #expect(plan.next(after: a.stepId, setIndex: 2) == nil)
        #expect(plan.slot(a.stepId, setIndex: 2) == nil)
    }

    @Test func aPlanIsBuiltFromSteps() {
        let g = UUID()
        let steps = [
            Step(routineId: routine, order: 0, title: "A", sets: 2, repsTarget: 8, restSeconds: 20, supersetGroupId: g),
            Step(routineId: routine, order: 1, title: "B", sets: 2, repsTarget: 8, restSeconds: 70, supersetGroupId: g),
        ]
        let plan = SupersetPlan(routineId: routine, steps: steps)
        #expect(plan.slots.count == 4)
        #expect(plan.slots.map(\.restAfterSeconds) == [0, 70, 0, 70])
        #expect(steps[0].duplicated().supersetGroupId == g)
    }
}

// MARK: - Free Workout supersets (#295)

@MainActor
struct FreeWorkoutSupersetTests {
    private struct Fixture {
        let context: ModelContext
        let launcher: FreeWorkoutLauncher
        let drafts: FreeWorkoutDraftStore
        let store: RestTimerStore
    }

    private func fixture() throws -> Fixture {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let clock = RestClock(), expiry = RestExpiryQueue()
        let store = RestTimerStore(notifications: RestNotificationSpy(), notificationsEnabled: { true }, now: { clock.now },
                                   lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                                   scheduleExpiry: { expiry.schedule($0, $1) })
        let drafts = FreeWorkoutDraftStore()
        let launcher = FreeWorkoutLauncher(drafts: drafts, restTimers: store)
        launcher.configure(context: context, scope: .guest, authority: nil)
        return Fixture(context: context, launcher: launcher, drafts: drafts, store: store)
    }

    /// Exercises with (sets, rest); all bench-like rep exercises.
    private func workout(_ fx: Fixture, _ spec: [(Int, Int)]) throws -> (FreeWorkoutViewModel, [UUID]) {
        fx.launcher.start()
        let model = try #require(fx.launcher.presented)
        var ids: [UUID] = []
        for (index, entry) in spec.enumerated() {
            model.addExercise(exerciseId: "bench_press", title: "E\(index)")
            let id = try #require(model.cards.last?.id)
            for _ in 1..<entry.0 { model.addSet(to: id) }
            model.setRestSeconds(entry.1, for: id)
            ids.append(id)
        }
        return (model, ids)
    }

    private func rows(_ model: FreeWorkoutViewModel, _ id: UUID) -> [FreeWorkoutViewModel.SetRow] {
        model.cards.first { $0.id == id }?.rows ?? []
    }

    private func ref(_ model: FreeWorkoutViewModel, _ id: UUID, _ index: Int) -> FreeWorkoutViewModel.RowRef {
        rows(model, id)[index].ref
    }

    private func results(_ fx: Fixture) -> [StepResult] {
        (try? fx.context.fetch(FetchDescriptor<StepResult>())) ?? []
    }

    private func restSeconds(_ model: FreeWorkoutViewModel) -> Int? {
        model.activeRest.map { Int($0.countdown.initialDuration) }
    }

    @Test func groupingShowsTheEditorsLabelsAndARoundRestsOnceWhenProcessed() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(3, 30), (2, 90)])
        #expect(model.canLinkWithNext(ids[0]) && !model.canLinkWithNext(ids[1]))
        model.linkWithNext(ids[0])
        let a = try #require(model.cards[0].superset), b = try #require(model.cards[1].superset)
        #expect(a.letter == "A" && a.number == 1 && a.isFirst && b.number == 2 && b.isLast)
        #expect(a.rounds == 3 && a.restSeconds == 90 && a.currentRound == 1)
        model.complete(ref(model, ids[0], 0))                    // A1: no rest mid-round
        #expect(model.activeRest == nil)
        #expect(model.selected == rows(model, ids[1])[0].key, "B1 is suggested next")
        model.complete(ref(model, ids[1], 0))                    // B1: the round ends
        #expect(restSeconds(model) == 90)
        #expect(model.cards[0].superset?.currentRound == 2)
        model.finishRest(token: try #require(model.activeRest?.token))
        // Round 3 holds A3 alone: it ends the round and the group.
        model.complete(ref(model, ids[0], 1))
        model.complete(ref(model, ids[1], 1))
        #expect(restSeconds(model) == 90)
        model.finishRest(token: try #require(model.activeRest?.token))
        model.complete(ref(model, ids[0], 2))
        #expect(restSeconds(model) == 90)
        #expect(model.cards[0].superset?.currentRound == nil)
    }

    @Test func anyOrderKeepsEachSetInItsOwnRoundAndRestsOnlyWhenARoundEnds() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(2, 30), (2, 60)])
        model.linkWithNext(ids[0])
        model.complete(ref(model, ids[1], 0))                    // B1 before A1
        #expect(model.activeRest == nil)
        model.complete(ref(model, ids[0], 1))                    // A2 before A1: round 2, still open
        #expect(model.activeRest == nil)
        model.complete(ref(model, ids[0], 0))                    // A1 ends round 1
        #expect(restSeconds(model) == 60)
        model.finishRest(token: try #require(model.activeRest?.token))
        model.complete(ref(model, ids[1], 1))                    // B2 ends round 2
        #expect(restSeconds(model) == 60)
        let group = model.cards[0].superset.map { _ in fx.context }
        #expect(group != nil)
        let rs = results(fx)
        #expect(rs.count == 4 && rs.allSatisfy { $0.supersetGroupIdAtExecution != nil })
        #expect(rs.filter { $0.stepId == ids[0] }.allSatisfy { $0.supersetPositionAtExecution == 0 })
        #expect(rs.filter { $0.stepId == ids[1] }.allSatisfy { $0.supersetPositionAtExecution == 1 })
    }

    @Test func anAllSkippedRoundHasNoRestAndAPartlyDoneOneRests() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(2, 30), (2, 60)])
        model.linkWithNext(ids[0])
        model.skip(ref(model, ids[0], 0))
        model.skip(ref(model, ids[1], 0))
        #expect(model.activeRest == nil)
        model.complete(ref(model, ids[0], 1))
        model.skip(ref(model, ids[1], 1))
        #expect(restSeconds(model) == 60)
        // A skipped set is processed, never counted as done.
        #expect(results(fx).filter(\.done).count == 1)
    }

    @Test func aRoundRestsOnceEvenWhenASetIsAddedToItLater() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(1, 30), (1, 60)])
        model.linkWithNext(ids[0])
        model.complete(ref(model, ids[0], 0))
        model.complete(ref(model, ids[1], 0))
        #expect(restSeconds(model) == 60)
        model.finishRest(token: try #require(model.activeRest?.token))
        // Adding a set alone never starts a rest.
        model.addSet(to: ids[0])
        #expect(model.activeRest == nil)
        // A2 opens round 2 (A only): its completion rests for round 2, once.
        model.complete(ref(model, ids[0], 1))
        #expect(restSeconds(model) == 60)
        model.finishRest(token: try #require(model.activeRest?.token))
        // Re-recording a done set never rests again.
        model.setWeight(50, for: ref(model, ids[0], 1))
        #expect(model.activeRest == nil)
    }

    @Test func dropsBelongToTheirSetsRoundAndTheRoundsLastDropEndsIt() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(1, 30), (1, 60)])
        model.linkWithNext(ids[0])
        model.complete(ref(model, ids[1], 0))                    // B1 first
        model.addDrop(to: ids[0])
        model.addDrop(to: ids[0])
        model.complete(ref(model, ids[0], 0))                    // A1: its drops are open
        #expect(model.activeRest == nil)
        model.complete(ref(model, ids[0], 1))                    // A1-D1
        #expect(model.activeRest == nil)
        model.complete(ref(model, ids[0], 2))                    // A1-D2 ends round 1
        #expect(restSeconds(model) == 60)
        #expect(rows(model, ids[0]).map(\.label.shortText) == ["1", "D1", "D2"])
        let rs = results(fx)
        let a1 = try #require(rs.first { $0.stepId == ids[0] && $0.setType == .working })
        for drop in rs.filter({ $0.setType == .drop }) {
            #expect(drop.dropParentResultId == a1.id)
            #expect(drop.supersetGroupIdAtExecution == a1.supersetGroupIdAtExecution && drop.supersetPositionAtExecution == 0)
        }
    }

    @Test func aDropAddedDuringTheRoundsRestHoldsItAndRemovingItBringsItBack() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(1, 30), (1, 60)])
        model.linkWithNext(ids[0])
        model.complete(ref(model, ids[0], 0))
        model.complete(ref(model, ids[1], 0))
        let deadline = try #require(model.activeRest?.countdown.deadline)
        model.addDrop(to: ids[1])                                // B1's drop: the round is open again
        #expect(model.activeRest == nil)
        model.removeSet(ref(model, ids[1], 1))
        #expect(model.activeRest?.countdown.deadline == deadline, "the held rest is back, its deadline unchanged")
        // A new drop, now completed, ends the round again: one rest.
        model.finishRest(token: try #require(model.activeRest?.token))
        model.addDrop(to: ids[1])
        model.complete(ref(model, ids[1], 1))
        #expect(restSeconds(model) == 60)
    }

    @Test func warmupRowsAreOutsideTheRoundsAndAWarmupExerciseIsNeverGrouped() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(2, 30), (1, 60)])
        model.linkWithNext(ids[0])
        let first = rows(model, ids[0])[0]
        model.setSetType(.warmup, for: first.identity, at: first.key)  // A: W · 1
        #expect(model.cards[0].superset?.rounds == 1)
        model.complete(ref(model, ids[0], 0))                    // the warm-up: not a round
        #expect(model.supersetRound(of: rows(model, ids[0])[0].key) == nil)
        model.complete(ref(model, ids[0], 1))                    // A's first working set
        #expect(model.supersetRound(of: rows(model, ids[0])[1].key)?.round == 0)
        model.complete(ref(model, ids[1], 0))
        #expect(restSeconds(model) == 60)
        let warm = try #require(results(fx).first { $0.setType == .warmup })
        #expect(warm.supersetGroupIdAtExecution == nil, "a warm-up row runs outside the superset")
        // A whole warm-up exercise (Step.isWarmup) cannot be grouped.
        let steps = (try? fx.context.fetch(FetchDescriptor<Step>())) ?? []
        let other = try #require(steps.first { $0.id == ids[1] })
        model.ungroup(ids[0])
        other.isWarmup = true
        #expect(!model.canLinkWithNext(ids[0]))
        model.linkWithNext(ids[0])
        #expect(model.cards.allSatisfy { $0.superset == nil })
    }

    @Test func regroupingNeverRewritesWhatWasRecorded() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(2, 30), (2, 60), (1, 45)])
        model.linkWithNext(ids[0])
        model.complete(ref(model, ids[0], 0))
        let group = try #require(results(fx).first?.supersetGroupIdAtExecution)
        model.ungroup(ids[0])
        #expect(model.cards.allSatisfy { $0.superset == nil })
        model.setWeight(70, for: ref(model, ids[0], 0))          // re-record the done set
        model.complete(ref(model, ids[0], 1))                    // a plain set now
        let a = results(fx).filter { $0.stepId == ids[0] }.sorted { $0.setIndex < $1.setIndex }
        #expect(a[0].supersetGroupIdAtExecution == group && a[0].supersetPositionAtExecution == 0)
        #expect(a[1].supersetGroupIdAtExecution == nil)
        // Linking the other way joins a new group; the old record stays.
        model.linkWithNext(ids[1])
        #expect(model.cards[1].superset?.letter == "A" && model.cards[0].superset == nil)
        #expect(results(fx).first { $0.id == a[0].id }?.supersetGroupIdAtExecution == group)
    }

    @Test func movingAndRemovingNeverLeavesASplitOrLoneGroup() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(1, 30), (1, 60), (1, 45)])
        model.linkWithNext(ids[0])                               // A = E0 E1
        model.moveBlock(of: ids[1], by: 1)                       // the group moves below E2
        #expect(model.cards.map(\.id) == [ids[2], ids[0], ids[1]])
        #expect(model.cards[1].superset?.number == 1 && model.cards[2].superset?.number == 2)
        model.moveExercises(fromOffsets: [2], toOffset: 0)       // a member dragged out
        #expect(model.cards.allSatisfy { $0.superset == nil })
        model.linkWithNext(ids[1])                               // E1 E2
        model.removeExercise(ids[2])                             // E1 left alone
        #expect(model.cards.allSatisfy { $0.superset == nil })
        #expect(model.cards.count == 2)
    }

    @Test func plainExercisesKeepTheirOwnRestsBesideASuperset() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(1, 180), (1, 60), (1, 90)])
        model.linkWithNext(ids[1])                               // E1 E2 grouped
        model.complete(ref(model, ids[0], 0))
        #expect(restSeconds(model) == 180)
        #expect(results(fx).first?.supersetGroupIdAtExecution == nil)
    }

    @Test func revokedOrFinishedWorkoutsTakeNoGroupingChanges() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(1, 30), (1, 60)])
        model.finish()
        model.linkWithNext(ids[0])
        let steps = (try? fx.context.fetch(FetchDescriptor<Step>())) ?? []
        #expect(steps.allSatisfy { $0.supersetGroupId == nil })
    }

    @Test func draftsOfAGroupedWorkoutComeBackOnTheirRowsAfterAReopen() throws {
        let fx = try fixture()
        let (model, ids) = try workout(fx, [(2, 30), (2, 60)])
        model.linkWithNext(ids[0])
        model.setWeight(42.5, for: ref(model, ids[1], 1))
        model.complete(ref(model, ids[0], 0))
        let reopened = FreeWorkoutViewModel(session: model.session, context: fx.context, drafts: fx.drafts, restTimers: fx.store)
        #expect(rows(reopened, ids[1])[1].weightKg == 42.5)
        #expect(reopened.cards[0].superset?.letter == "A")
        #expect(reopened.activeRest == nil, "reopening starts no rest")
    }
}

// MARK: - Free Workout new-set values (device feedback)

@MainActor
struct FreeWorkoutNewSetValueTests {
    private func fixture() throws -> (FreeWorkoutLauncher, ModelContext, FreeWorkoutDraftStore) {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let clock = RestClock(), expiry = RestExpiryQueue()
        let store = RestTimerStore(notifications: RestNotificationSpy(), notificationsEnabled: { true }, now: { clock.now },
                                   lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                                   scheduleExpiry: { expiry.schedule($0, $1) })
        let drafts = FreeWorkoutDraftStore()
        let launcher = FreeWorkoutLauncher(drafts: drafts, restTimers: store)
        launcher.configure(context: context, scope: .guest, authority: nil)
        return (launcher, context, drafts)
    }

    private func rows(_ model: FreeWorkoutViewModel, _ id: UUID) -> [FreeWorkoutViewModel.SetRow] {
        model.cards.first { $0.id == id }?.rows ?? []
    }

    /// A finished bench workout at 7.5 kg × 10: the last performance.
    private func seedPrevious(_ launcher: FreeWorkoutLauncher) throws {
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "machine_chest_press", title: "チェストプレス")
        let id = try #require(model.cards.first?.id)
        model.setWeight(7.5, for: rows(model, id)[0].ref)
        model.complete(rows(model, id)[0].ref)
        model.finish()
        launcher.presented = nil
    }

    @Test func aNewWorkingSetStartsFromTheLastWorkingSetOnScreenNotTheLastWorkout() throws {
        let (launcher, _, _) = try fixture()
        try seedPrevious(launcher)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "machine_chest_press", title: "チェストプレス")
        let id = try #require(model.cards.first?.id)
        #expect(rows(model, id)[0].weightKg == 7.5)              // the last performance
        model.setWeight(10, for: rows(model, id)[0].ref)         // open, not logged
        model.addSet(to: id)
        #expect(rows(model, id)[1].weightKg == 10)
        model.addSet(to: id)
        #expect(rows(model, id)[2].weightKg == 10)
        model.setWeight(12.5, for: rows(model, id)[2].ref)
        model.addSet(to: id)
        #expect(rows(model, id)[3].weightKg == 12.5)
        // Rows already there keep their values.
        #expect(rows(model, id).map(\.weightKg) == [10, 10, 12.5, 12.5])
        model.setWeight(20, for: rows(model, id)[0].ref)
        #expect(rows(model, id)[1].weightKg == 10, "a later edit above never changes an added row")
    }

    @Test func repsAndZeroKgCarryAndRIRAndStateDoNot() throws {
        let (launcher, _, _) = try fixture()
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let id = try #require(model.cards.first?.id)
        model.setWeight(0, for: rows(model, id)[0].ref)
        model.setReps(6, for: rows(model, id)[0].ref)
        model.complete(rows(model, id)[0].ref)
        model.setRepsInReserve(2, for: rows(model, id)[0].ref)
        model.addSet(to: id)
        let added = rows(model, id)[1]
        #expect(added.weightKg == 0 && added.reps == 6)
        #expect(added.state == .draft && added.repsInReserve == nil)
    }

    @Test func warmupsDropsSkipsAndOtherExercisesNeverSeedAWorkingSet() throws {
        let (launcher, _, _) = try fixture()
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        model.addExercise(exerciseId: "pec_deck_fly", title: "ペックフライ")
        let a = try #require(model.cards.first?.id), b = try #require(model.cards.last?.id)
        model.setWeight(60, for: rows(model, a)[0].ref)
        model.addDrop(to: a)
        model.setWeight(40, for: rows(model, a)[1].ref)          // the drop
        model.addSet(to: a)
        #expect(rows(model, a)[2].weightKg == 60, "from the working set, not its drop")
        let warm = rows(model, b)[0]
        model.setSetType(.warmup, for: warm.identity, at: warm.key)
        model.setWeight(5, for: rows(model, b)[0].ref)
        model.addSet(to: b)
        #expect(rows(model, b)[1].weightKg != 5, "never from a warm-up")
        #expect(rows(model, b)[1].weightKg != 60, "never from another exercise")
        // A drop added now still starts from the set above it.
        model.setWeight(55, for: rows(model, a)[2].ref)
        model.addDrop(to: a)
        #expect(rows(model, a)[3].weightKg == 55)
    }

    @Test func anAddedSetsValueSurvivesAReopen() throws {
        let (launcher, context, drafts) = try fixture()
        try seedPrevious(launcher)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "machine_chest_press", title: "チェストプレス")
        let id = try #require(model.cards.first?.id)
        model.setWeight(10, for: rows(model, id)[0].ref)
        model.addSet(to: id)
        let reopened = FreeWorkoutViewModel(session: model.session, context: context, drafts: drafts)
        #expect(rows(reopened, id).map(\.weightKg) == [10, 10])
    }

    /// A finished chest press: 15 kg × 10, then 7.5 kg × 12.
    private func seedFifteenThenSevenAndAHalf(_ launcher: FreeWorkoutLauncher) throws {
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "machine_chest_press", title: "チェストプレス")
        let id = try #require(model.cards.first?.id)
        model.setWeight(15, for: rows(model, id)[0].ref)
        model.setReps(10, for: rows(model, id)[0].ref)
        model.complete(rows(model, id)[0].ref)
        model.addSet(to: id)
        model.setWeight(7.5, for: rows(model, id)[1].ref)
        model.setReps(12, for: rows(model, id)[1].ref)
        model.complete(rows(model, id)[1].ref)
        model.finish()
        launcher.presented = nil
    }

    /// Device QA: an untouched, open 15 kg row gave an added set 7.5 kg (the
    /// last workout's second set).
    @Test func anAddedSetTakesTheUntouchedOpenRowAboveNotTheLastWorkoutsNextSet() throws {
        let (launcher, context, drafts) = try fixture()
        try seedFifteenThenSevenAndAHalf(launcher)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "machine_chest_press", title: "チェストプレス")
        let id = try #require(model.cards.first?.id)
        #expect(rows(model, id)[0].weightKg == 15 && rows(model, id)[0].reps == 10)   // first row: the last performance
        model.addSet(to: id)
        #expect(rows(model, id)[1].weightKg == 15 && rows(model, id)[1].reps == 10)
        model.addSet(to: id)
        #expect(rows(model, id)[2].weightKg == 15)
        model.setWeight(20, for: rows(model, id)[2].ref)
        model.addSet(to: id)
        #expect(rows(model, id)[3].weightKg == 20)
        model.addSet(to: id)
        #expect(rows(model, id).map(\.weightKg) == [15, 15, 20, 20, 20])
        #expect(rows(model, id).allSatisfy { $0.state == .draft })
        // Reopened: the carried values stay.
        let reopened = FreeWorkoutViewModel(session: model.session, context: context, drafts: drafts)
        #expect(rows(reopened, id).map(\.weightKg) == [15, 15, 20, 20, 20])
        reopened.addSet(to: id)
        #expect(rows(reopened, id)[5].weightKg == 20)
    }

    @Test func aCarriedRowTurnedWarmupDropsItsWorkingValuesAndGetsThemBack() throws {
        let (launcher, _, _) = try fixture()
        try seedFifteenThenSevenAndAHalf(launcher)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "machine_chest_press", title: "チェストプレス")
        let id = try #require(model.cards.first?.id)
        model.addSet(to: id)
        let added = rows(model, id)[1]
        model.setSetType(.warmup, for: added.identity, at: added.key)
        #expect(rows(model, id)[1].weightKg == nil && rows(model, id)[1].reps == FreeWorkoutSession.defaultRepsTarget)
        let warm = rows(model, id)[1]
        model.setSetType(.working, for: warm.identity, at: warm.key)
        #expect(rows(model, id)[1].weightKg == 15)
    }

    @Test func carriedValuesSurviveARelaunch() throws {
        let storage = MemoryRestSnapshotStorage()
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let drafts = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() })
        let launcher = FreeWorkoutLauncher(drafts: drafts)
        launcher.configure(context: context, scope: .guest, authority: nil)
        try seedFifteenThenSevenAndAHalf(launcher)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "machine_chest_press", title: "チェストプレス")
        let id = try #require(model.cards.first?.id)
        model.addSet(to: id)
        model.addSet(to: id)
        let relaunched = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() })
        let after = FreeWorkoutViewModel(session: model.session, context: context, drafts: relaunched)
        #expect(rows(after, id).map(\.weightKg) == [15, 15, 15])
    }

    @Test func aTimedExerciseCarriesItsDuration() throws {
        let (launcher, _, _) = try fixture()
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "treadmill_warmup", title: "トレッドミル")
        let id = try #require(model.cards.first?.id)
        model.setDuration(DurationEntry(totalSeconds: 300), for: rows(model, id)[0].ref)
        model.addSet(to: id)
        #expect(rows(model, id)[1].duration.totalSeconds == 300)
    }
}

/// A superset round rests once, across a relaunch too (#295): its mark is
/// kept with the drafts and follows the round's logged sets.
@MainActor
struct FreeWorkoutSupersetRestPersistenceTests {
    private struct Fixture {
        let context: ModelContext
        let launcher: FreeWorkoutLauncher
        let storage: MemoryRestSnapshotStorage
        let store: RestTimerStore
    }

    private func fixture(storage: MemoryRestSnapshotStorage = MemoryRestSnapshotStorage(),
                         flushes: Bool = true) throws -> Fixture {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let store = restTimers()
        let drafts = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { work in if flushes { work() } })
        let launcher = FreeWorkoutLauncher(drafts: drafts, restTimers: store)
        launcher.configure(context: context, scope: .guest, authority: nil)
        return Fixture(context: context, launcher: launcher, storage: storage, store: store)
    }

    private func restTimers() -> RestTimerStore {
        let clock = RestClock(), expiry = RestExpiryQueue()
        return RestTimerStore(notifications: RestNotificationSpy(), notificationsEnabled: { true }, now: { clock.now },
                              lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                              scheduleExpiry: { expiry.schedule($0, $1) })
    }

    /// Linked exercises with these set counts, rest 180.
    private func superset(_ fx: Fixture, _ sets: [Int]) throws -> (FreeWorkoutViewModel, [UUID]) {
        fx.launcher.start()
        let model = try #require(fx.launcher.presented)
        var ids: [UUID] = []
        for (index, count) in sets.enumerated() {
            model.addExercise(exerciseId: "bench_press", title: "E\(index)")
            let id = try #require(model.cards.last?.id)
            for _ in 1..<count { model.addSet(to: id) }
            model.setRestSeconds(180, for: id)
            ids.append(id)
        }
        for id in ids.dropLast() { model.linkWithNext(id) }
        return (model, ids)
    }

    private func rows(_ model: FreeWorkoutViewModel, _ id: UUID) -> [FreeWorkoutViewModel.SetRow] {
        model.cards.first { $0.id == id }?.rows ?? []
    }

    private func complete(_ model: FreeWorkoutViewModel, _ id: UUID, _ index: Int) {
        model.complete(rows(model, id)[index].ref)
    }

    private func endRest(_ model: FreeWorkoutViewModel) throws {
        model.finishRest(token: try #require(model.activeRest?.token))
    }

    /// A new process: a new draft store and rest timer over the same files
    /// and records.
    private func relaunch(_ fx: Fixture, _ model: FreeWorkoutViewModel) -> FreeWorkoutViewModel {
        let drafts = FreeWorkoutDraftStore(storage: fx.storage, scheduleFlush: { $0() })
        return FreeWorkoutViewModel(session: model.session, context: fx.context, drafts: drafts, restTimers: restTimers())
    }

    /// A rested round with one member short: round 2 is A2 alone.
    private func restedShortRound(_ fx: Fixture) throws -> (FreeWorkoutViewModel, [UUID]) {
        let (model, ids) = try superset(fx, [2, 1])
        complete(model, ids[0], 0)
        complete(model, ids[1], 0)
        try endRest(model)
        complete(model, ids[0], 1)                                       // round 2 ends: A2 only
        #expect(model.activeRest != nil)
        try endRest(model)
        return (model, ids)
    }

    @Test func aRestedRoundStaysRestedAfterARelaunch() throws {
        let fx = try fixture()
        let (model, ids) = try restedShortRound(fx)
        let after = relaunch(fx, model)
        #expect(after.activeRest == nil, "nothing starts on relaunch")
        after.addSet(to: ids[1])                                         // B2 joins round 2
        #expect(after.activeRest == nil)
        complete(after, ids[1], 1)
        #expect(after.activeRest == nil, "round 2 has rested")
        // A new round still rests.
        after.addSet(to: ids[0])
        complete(after, ids[0], 2)
        #expect(after.activeRest != nil)
    }

    @Test func aLostMarkFallsBackToTheLoggedSets() throws {
        let storage = MemoryRestSnapshotStorage()
        let fx = try fixture(storage: storage)
        let (model, ids) = try restedShortRound(fx)
        storage.data = nil                                               // a failed save removes the file
        let after = relaunch(fx, model)
        after.addSet(to: ids[1])
        complete(after, ids[1], 1)
        #expect(after.activeRest == nil, "an ended round never rests again")
    }

    @Test func theMarkIsOnDiskBeforeTheRestStarts() throws {
        // No coalesced write ever runs: the process ends right after the rest starts.
        let fx = try fixture(flushes: false)
        let (model, ids) = try superset(fx, [2, 1])
        complete(model, ids[0], 0)
        complete(model, ids[1], 0)
        try endRest(model)
        complete(model, ids[0], 1)                                       // round 2 (A2 alone) rests
        #expect(model.activeRest != nil)
        let saved = try JSONDecoder().decode(FreeWorkoutDraftSnapshot.self, from: try #require(fx.storage.data))
        #expect(saved.sessions.first?.rested?.count == 3)
        model.addSet(to: ids[1])                                         // B2 reopens round 2; never written
        let after = relaunch(fx, model)
        complete(after, ids[1], 1)
        #expect(after.activeRest == nil, "the saved mark, not the fallback, keeps round 2 rested")
    }

    @Test func removingASetNeverMovesTheMarkToAnotherRound() throws {
        let fx = try fixture()
        let (model, ids) = try superset(fx, [2, 2])
        complete(model, ids[0], 0)
        complete(model, ids[1], 0)
        try endRest(model)
        model.removeSet(rows(model, ids[0])[0].ref)                      // A2 moves into round 1
        complete(model, ids[1], 1)                                       // B2 alone in round 2
        #expect(model.activeRest != nil, "round 2 was never rested")
    }

    @Test func aNewGroupRestsAgainAndAnUngroupedExerciseRestsAsUsual() throws {
        let fx = try fixture()
        let (model, ids) = try superset(fx, [2, 1])
        complete(model, ids[0], 0)
        complete(model, ids[1], 0)
        try endRest(model)
        model.ungroup(ids[0])
        model.addSet(to: ids[1])
        complete(model, ids[1], 1)
        #expect(model.activeRest != nil, "a plain exercise rests after its set")
        try endRest(model)
        model.linkWithNext(ids[0])                                       // a new group, new rounds
        #expect(model.cards[0].superset != nil)
        complete(model, ids[0], 1)                                       // round 2 of the new group: A2 + B2
        #expect(model.activeRest != nil, "a regrouped round is not held back by the old group's mark")
    }

    @Test func aDropReopensTheRoundAndItsRestStaysOnceAcrossARelaunch() throws {
        let fx = try fixture()
        let (model, ids) = try superset(fx, [1, 1])
        complete(model, ids[0], 0)
        complete(model, ids[1], 0)
        let first = try #require(model.activeRest)
        model.addDrop(to: ids[1])                                        // held
        #expect(model.activeRest == nil)
        model.removeSet(rows(model, ids[1])[1].ref)                      // back to the same deadline
        let resumed = try #require(model.activeRest)
        #expect(resumed.countdown.deadline == first.countdown.deadline)
        model.addDrop(to: ids[1])
        complete(model, ids[1], 1)                                       // the drop ends the round again
        let second = try #require(model.activeRest)
        #expect(second.token != resumed.token)
        model.finishRest(token: resumed.token)                           // a stale rest changes nothing
        #expect(model.activeRest?.token == second.token)
        try endRest(model)
        let after = relaunch(fx, model)
        after.addDrop(to: ids[0])
        #expect(after.activeRest == nil)
        complete(after, ids[0], 1)
        #expect(after.activeRest != nil, "a drop completed later rests: the round was reopened")
    }

    @Test func anAllSkippedRoundDoesNotRestAndASkippedSetDoneLaterDoes() throws {
        let fx = try fixture()
        let (model, ids) = try superset(fx, [1, 1])
        model.skip(rows(model, ids[0])[0].ref)
        model.skip(rows(model, ids[1])[0].ref)
        #expect(model.activeRest == nil)
        let after = relaunch(fx, model)
        complete(after, ids[0], 0)
        #expect(after.activeRest != nil)
    }

    /// End to end: what a Free Workout records is what History shows, after
    /// the group is undone and the exercises moved.
    @Test func historyShowsTheRecordedSupersetAfterUngroupingAndMoving() throws {
        let fx = try fixture()
        let (model, pair) = try superset(fx, [1, 1])
        model.addExercise(exerciseId: "bench_press", title: "C")         // C is plain
        let ids = pair + [try #require(model.cards.last?.id)]
        complete(model, ids[0], 0)
        model.addDrop(to: ids[0])
        complete(model, ids[0], 1)
        model.skip(rows(model, ids[1])[0].ref)
        complete(model, ids[2], 0)
        model.ungroup(ids[0])
        model.moveBlock(of: ids[2], by: -2)
        let all = (try? fx.context.fetch(FetchDescriptor<StepResult>())) ?? []
        let groups = SessionHistoryPresentation.groupedResults(results: all.filter { $0.sessionId == model.id },
                                                               steps: model.session.steps)
        let laid = SessionHistoryPresentation.supersets(groups)
        #expect(laid.tags[ids[0]]?.badge == "A1" && laid.tags[ids[1]]?.badge == "A2" && laid.tags[ids[2]] == nil)
        let a = laid.order.firstIndex { $0.id == ids[0] }!, b = laid.order.firstIndex { $0.id == ids[1] }!
        #expect(b == a + 1)
        let drop = all.first { $0.setType == .drop }
        #expect(drop?.supersetGroupIdAtExecution == laid.tags[ids[0]]?.groupId && drop?.supersetPositionAtExecution == 0)
    }

    @Test func restedMarksAreKeptOnlyForTheOwnerAndLoggedSets() throws {
        let storage = MemoryRestSnapshotStorage()
        let owner = UUID(), session = UUID(), group = UUID(), kept = UUID(), gone = UUID()
        let store = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() })
        store.setRested([.init(groupId: group, resultId: kept), .init(groupId: group, resultId: gone)],
                        for: session, ownerAccountID: owner)
        let reread = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() })
        reread.claim(session, ownerAccountID: owner, stepSets: [:], resultIds: [kept]) { _ in true }
        #expect(reread.rested(for: session) == [.init(groupId: group, resultId: kept)])
        let other = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() })
        other.claim(session, ownerAccountID: UUID(), stepSets: [:], resultIds: [kept]) { _ in true }
        #expect(other.rested(for: session).isEmpty)
        other.clear(session)
        #expect(storage.data == nil)
    }

    @Test func aVersion1FileWithoutMarksStillLoadsAndAnUnknownVersionIsLeftAlone() throws {
        let storage = MemoryRestSnapshotStorage()
        let session = UUID(), step = UUID()
        let old = """
        {"version":1,"sessions":[{"sessionId":"\(session)","rows":[{"stepId":"\(step)","setIndex":0,"rowId":"\(UUID())",\
        "weightKg":10,"reps":8,"edited":true,"weightEdited":true,"repsEdited":true,"durationMinutes":"","durationSeconds":"",\
        "setType":"working","stepSets":1}]}]}
        """
        storage.data = Data(old.utf8)
        let store = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() })
        store.claim(session, ownerAccountID: nil, stepSets: [step: 1]) { _ in true }
        #expect(store.drafts(for: session).values.first?.weightKg == 10)
        #expect(store.rested(for: session).isEmpty)

        let future = Data(#"{"version":2,"sessions":[]}"#.utf8)
        storage.data = future
        let suspended = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() })
        suspended.setRested([.init(groupId: UUID(), resultId: UUID())], for: session, ownerAccountID: nil)
        #expect(storage.data == future)
        storage.data = Data(old.utf8)
        storage.failReads = true
        let unread = FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() })
        storage.failReads = false
        _ = unread
        #expect(storage.data == Data(old.utf8), "an unreadable file is not written over")
    }

    @Test func eachMembersNewSetCarriesItsOwnValues() throws {
        let fx = try fixture()
        let (model, ids) = try superset(fx, [1, 1])
        model.setWeight(10, for: rows(model, ids[0])[0].ref)
        model.setWeight(30, for: rows(model, ids[1])[0].ref)
        model.addSet(to: ids[0])
        model.addSet(to: ids[1])
        #expect(rows(model, ids[0])[1].weightKg == 10 && rows(model, ids[1])[1].weightKg == 30)
        // Reps untouched: still the default, not copied.
        let after = relaunch(fx, model)
        after.addSet(to: ids[0])
        #expect(rows(after, ids[0]).map(\.weightKg) == [10, 10, 10], "kept across a relaunch")
    }
}

/// The plate calculator's "apply" in Free Workout: only the open row it was
/// opened for, as an ordinary weight edit — never a completion, never a
/// logged set.
@MainActor
struct FreeWorkoutPlateWeightTests {
    private struct Fixture {
        let context: ModelContext
        let launcher: FreeWorkoutLauncher
        let notifications: RestNotificationSpy
    }

    private func fixture() throws -> Fixture {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let clock = RestClock(), expiry = RestExpiryQueue(), spy = RestNotificationSpy()
        let store = RestTimerStore(notifications: spy, notificationsEnabled: { true }, now: { clock.now },
                                   lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                                   scheduleExpiry: { expiry.schedule($0, $1) })
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore(), restTimers: store)
        launcher.configure(context: context, scope: .guest, authority: nil)
        return Fixture(context: context, launcher: launcher, notifications: spy)
    }

    private func bench(_ fx: Fixture, sets: Int = 1) throws -> (FreeWorkoutViewModel, UUID) {
        fx.launcher.start()
        let model = try #require(fx.launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let stepId = try #require(model.cards.first?.id)
        for _ in 1..<sets { model.addSet(to: stepId) }
        return (model, stepId)
    }

    private func rows(_ model: FreeWorkoutViewModel, _ stepId: UUID) -> [FreeWorkoutViewModel.SetRow] {
        model.cards.first { $0.id == stepId }?.rows ?? []
    }

    private func results(_ context: ModelContext) -> [StepResult] {
        (try? context.fetch(FetchDescriptor<StepResult>())) ?? []
    }

    @Test func applyChangesOnlyThatOpenRowAndRecordsNothing() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx, sets: 2)
        model.setWeight(60, for: rows(model, bench)[0].ref)
        let ref = rows(model, bench)[0].ref
        #expect(model.applyPlateWeight(102.5, for: ref))
        #expect(rows(model, bench)[0].weightKg == 102.5)
        #expect(rows(model, bench)[0].state == .draft)
        #expect(results(fx.context).isEmpty)
        #expect(model.activeRest == nil)
    }

    @Test func aLoggedSetIsNeverOverwritten() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        model.setWeight(60, for: rows(model, bench)[0].ref)
        model.complete(rows(model, bench)[0].ref)
        let done = rows(model, bench)[0]
        #expect(done.state == .done)
        #expect(!model.applyPlateWeight(100, for: done.ref))
        #expect(results(fx.context).first?.weightKg == 60)
    }

    @Test func aStaleRefIsRefused() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx, sets: 2)
        let stale = rows(model, bench)[0].ref
        model.removeSet(stale)
        // The row that moved into its place is another row.
        #expect(!model.applyPlateWeight(80, for: stale))
        #expect(rows(model, bench).allSatisfy { $0.weightKg != 80 })
    }

    @Test func aFinishedWorkoutIsRefused() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx, sets: 2)
        model.setWeight(50, for: rows(model, bench)[0].ref)
        model.complete(rows(model, bench)[0].ref)
        let open = rows(model, bench)[1].ref
        model.finish()
        #expect(!model.applyPlateWeight(80, for: open))
    }

    @Test func invalidWeightsAreRefused() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        let ref = rows(model, bench)[0].ref
        for kg in [-1, .nan, .infinity, SetWeight.maximumKg + 1] {
            #expect(!model.applyPlateWeight(kg, for: ref))
        }
        #expect(rows(model, bench)[0].weightKg == nil)
    }

    @Test func aSetAddedAfterApplyStartsFromTheAppliedWeight() throws {
        let fx = try fixture()
        let (model, bench) = try bench(fx)
        #expect(model.applyPlateWeight(92.5, for: rows(model, bench)[0].ref))
        model.addSet(to: bench)
        #expect(rows(model, bench).count == 2)
        #expect(rows(model, bench)[1].weightKg == 92.5)
    }

    @Test func anAppliedWeightSurvivesARelaunchAsADraft() throws {
        let storage = MemoryRestSnapshotStorage()
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let clock = RestClock(), expiry = RestExpiryQueue()
        let timers = { RestTimerStore(notifications: RestNotificationSpy(), notificationsEnabled: { true }, now: { clock.now },
                                      lifecycle: expiry.lifecycle, initiallyActive: true, expiryFeedback: { expiry.feedback() },
                                      scheduleExpiry: { expiry.schedule($0, $1) }) }
        let launcher = FreeWorkoutLauncher(drafts: FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() }), restTimers: timers())
        launcher.configure(context: context, scope: .guest, authority: nil)
        launcher.start()
        let model = try #require(launcher.presented)
        model.addExercise(exerciseId: "bench_press", title: "ベンチプレス")
        let bench = try #require(model.cards.first?.id)
        #expect(model.applyPlateWeight(77.5, for: rows(model, bench)[0].ref))

        // A new process over the same draft file and records.
        let after = FreeWorkoutViewModel(session: model.session, context: context,
                                         drafts: FreeWorkoutDraftStore(storage: storage, scheduleFlush: { $0() }), restTimers: timers())
        let row = try #require(rows(after, bench).first)
        #expect(row.weightKg == 77.5 && row.state == .draft)
        #expect(results(context).isEmpty)
        #expect(after.activeRest == nil)
    }
}

/// Finishing a workout left running: which end times are allowed, what is
/// suggested, and that the saved duration and calories follow the choice.
struct WorkoutEndTimePolicyTests {
    private let start = Date(timeIntervalSince1970: 2_000_000)
    private func policy(last: TimeInterval?, now: TimeInterval) -> WorkoutEndTimePolicy {
        WorkoutEndTimePolicy(startedAt: start, lastActivityAt: last.map { start.addingTimeInterval($0) }, now: start.addingTimeInterval(now))
    }

    @Test func asksOnlyFromSixHours() {
        #expect(!policy(last: nil, now: 6 * 3600 - 1).needsConfirmation)
        #expect(policy(last: nil, now: 6 * 3600).needsConfirmation)
    }

    @Test func suggestsTheLastSetOnlyWhenItIsInsideTheWorkout() {
        #expect(policy(last: 3000, now: 30_000).suggestedEnd == start.addingTimeInterval(3000))
        #expect(policy(last: nil, now: 30_000).suggestedEnd == nil)
        #expect(policy(last: -60, now: 30_000).suggestedEnd == nil)        // before the start
        #expect(policy(last: 40_000, now: 30_000).suggestedEnd == nil)     // clock moved back
        #expect(policy(last: nil, now: 30_000).earliestEnd == start)
    }

    @Test func refusesAnEndBeforeTheStartBeforeTheLastSetOrInTheFuture() {
        let p = policy(last: 3000, now: 30_000)
        #expect(p.issue(for: start.addingTimeInterval(-1)) == .beforeStart)
        #expect(p.issue(for: start.addingTimeInterval(2000)) == .beforeLastActivity)
        #expect(p.issue(for: start.addingTimeInterval(30_001)) == .inFuture)
        #expect(p.issue(for: start.addingTimeInterval(3000)) == nil)
        #expect(p.issue(for: start.addingTimeInterval(30_000)) == nil)
        #expect(policy(last: nil, now: 30_000).issue(for: start.addingTimeInterval(10)) == nil)
    }

    @Test func aPickInTheLastSetsMinuteMeansTheLastSet() {
        let p = policy(last: 3030, now: 30_000)                             // 50:30
        #expect(p.resolved(start.addingTimeInterval(3000)) == start.addingTimeInterval(3030))   // picked 50:00
        #expect(p.resolved(start.addingTimeInterval(2900)) == nil)
        #expect(p.resolved(start.addingTimeInterval(31_000)) == nil)
    }

    @Test func caloriesFollowTheConfirmedDuration() {
        let long = WorkoutCalorieEstimator.estimatedCalories(bodyWeightKg: 70, duration: 136 * 3600)
        let fixed = WorkoutCalorieEstimator.estimatedCalories(bodyWeightKg: 70, duration: 3600)
        #expect(fixed == 257)
        #expect(long == 34_986)
    }
}

@MainActor
struct LongFreeWorkoutFinishTests {
    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self])
        return ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
    }

    @Test func aCompletedSetIsRememberedAndASkipIsNot() throws {
        let context = try makeContext()
        let free = try #require(FreeWorkoutSession.start(in: context, scope: .guest, now: Date()).session)
        defer { WorkoutActivityLog.clear(free.session.id) }
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 3))
        free.skipSet(at: 0, of: bench)
        #expect(WorkoutActivityLog.lastSet(of: free.session.id) == nil)
        let before = Date()
        free.completeSet(at: 1, of: bench, reps: 10, weightKg: 60)
        let recorded = try #require(WorkoutActivityLog.lastSet(of: free.session.id))
        #expect(recorded >= before && recorded <= Date())
    }

    @Test func finishingAtAConfirmedEndSavesThatDurationAndForgetsTheTime() throws {
        let context = try makeContext()
        let start = Date().addingTimeInterval(-8 * 3600)
        let free = try #require(FreeWorkoutSession.start(in: context, scope: .guest, now: start).session)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 1))
        free.completeSet(at: 0, of: bench, reps: 10, weightKg: 60)
        let end = start.addingTimeInterval(3600)
        #expect(free.finish(now: Date(), endedAt: end) == .saved)
        #expect(free.session.endedAt == end)
        #expect(free.session.totalSeconds == 3600)
        #expect(WorkoutActivityLog.lastSet(of: free.session.id) == nil)
    }

    @Test func finishingWithoutAConfirmedEndStillEndsNow() throws {
        let context = try makeContext()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let free = try #require(FreeWorkoutSession.start(in: context, scope: .guest, now: start).session)
        defer { WorkoutActivityLog.clear(free.session.id) }
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 1))
        free.completeSet(at: 0, of: bench, reps: 10, weightKg: 60)
        #expect(free.finish(now: start.addingTimeInterval(7 * 3600)) == .saved)
        #expect(free.session.totalSeconds == 7 * 3600)       // a long workout is never shortened by itself
    }

    @Test func aWorkoutWithNothingPerformedHasNoDurationToConfirm() throws {
        let context = try makeContext()
        let free = try #require(FreeWorkoutSession.start(in: context, scope: .guest, now: Date()).session)
        defer { WorkoutActivityLog.clear(free.session.id) }
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 2))
        #expect(!free.wouldSaveOnFinish)
        free.skipSet(at: 0, of: bench)
        #expect(!free.wouldSaveOnFinish)                     // a skip alone is discarded on finish
        free.completeSet(at: 1, of: bench, reps: 8, weightKg: 50)
        #expect(free.wouldSaveOnFinish)
    }

    @Test func timesAreKeptPerWorkoutAndStaleOnesArePruned() throws {
        let defaults = try #require(UserDefaults(suiteName: "test.activity.\(UUID().uuidString)"))
        let a = UUID(), b = UUID()
        let t1 = Date(timeIntervalSince1970: 1_000), t2 = Date(timeIntervalSince1970: 2_000)
        WorkoutActivityLog.recordSet(of: a, at: t1, defaults: defaults)
        WorkoutActivityLog.recordSet(of: b, at: t2, defaults: defaults)
        #expect(WorkoutActivityLog.lastSet(of: a, defaults: defaults) == t1)
        #expect(WorkoutActivityLog.lastSet(of: b, defaults: defaults) == t2)
        #expect(WorkoutActivityLog.lastSet(of: UUID(), defaults: defaults) == nil)
        defaults.set(1.0, forKey: "workoutActivity.lastSetAt.not-a-uuid")
        defaults.set(true, forKey: "unrelated")

        WorkoutActivityLog.prune(keepingInProgress: [b], defaults: defaults)
        #expect(WorkoutActivityLog.lastSet(of: a, defaults: defaults) == nil)
        #expect(WorkoutActivityLog.lastSet(of: b, defaults: defaults) == t2)
        #expect(defaults.object(forKey: "workoutActivity.lastSetAt.not-a-uuid") == nil)
        #expect(defaults.bool(forKey: "unrelated"))
    }

    @Test func discardingForgetsTheTime() throws {
        let context = try makeContext()
        let free = try #require(FreeWorkoutSession.start(in: context, scope: .guest, now: Date()).session)
        let bench = try #require(free.addExercise(exerciseId: "bench_press", title: "ベンチプレス", initialSets: 1))
        free.completeSet(at: 0, of: bench, reps: 10, weightKg: 60)
        #expect(free.discard())
        #expect(WorkoutActivityLog.lastSet(of: free.session.id) == nil)
    }
}
