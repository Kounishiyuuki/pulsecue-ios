//
//  RunnerStateMachineTests.swift
//  Pulse CueTests
//
//  Drives RunnerViewModel through its public action API and asserts on
//  the observable state machine.  No refactor of RunnerViewModel was
//  required: tests use an in-memory ModelContainer and an isolated
//  UserDefaults suite, and rely on Complete-during-rest /
//  Skip-during-rest to advance deterministically without waiting for
//  the rest timer to fire.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

@MainActor
struct RunnerStateMachineTests {

    // MARK: - Fixture

    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let context: ModelContext
        let defaults: UserDefaults
    }

    private static func makeFixture(
        restSeconds: Int = 0,
        stepCount: Int = 3,
        setsPerStep: Int = 2
    ) throws -> Fixture {
        // RunnerPersistence reads/writes UserDefaults.standard; make sure no
        // earlier test left state behind.
        RunnerPersistence.clear()

        let schema = Schema([
            Routine.self,
            Step.self,
            Session.self,
            StepResult.self,
            DayLog.self
        ])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)

        let routine = Routine(name: "Test Routine")
        context.insert(routine)
        for index in 0..<stepCount {
            let step = Step(
                routineId: routine.id,
                order: index,
                title: "Step \(index)",
                sets: setsPerStep,
                repsTarget: 10,
                restSeconds: restSeconds
            )
            context.insert(step)
        }
        try context.save()

        // Isolated UserDefaults so Settings flags don't leak across tests.
        let suiteName = "test.runner.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = SettingsStore(defaults: defaults)
        // Keep notifications off so scheduleRestNotification is a no-op.
        settings.notificationsEnabled = false

        // A clock that does not move, set to the real now so rows a test
        // dates relative to `Date()` keep their order. On a loaded CI runner
        // the real clock let a 60 s rest end mid-test (`restDeadline` nil).
        let clock = TestClock()
        clock.now = Date()
        let viewModel = RunnerViewModel(settings: settings, now: { clock.now })
        viewModel.configure(modelContext: context)

        return Fixture(viewModel: viewModel, routine: routine, context: context, defaults: defaults)
    }

    private static func complete(_ viewModel: RunnerViewModel) throws {
        let context = try #require(viewModel.completeContext)
        viewModel.handle(action: .complete, context: context)
    }

    // MARK: - Tests

    @Test
    func startPutsRunnerIntoExerciseAtFirstStep() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.isRunning)
        #expect(fx.viewModel.sessionId != nil)
    }

    @Test
    func completeFromExerciseEntersRest() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        try Self.complete(fx.viewModel)

        #expect(fx.viewModel.phase == .rest)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.restDeadline != nil)
    }

    @Test
    func contextFreeCompleteIsIgnored() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        fx.viewModel.handle(action: .complete)

        #expect(try fx.context.fetch(FetchDescriptor<StepResult>()).isEmpty)
        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.restDeadline == nil)
    }

    @Test
    func synchronousDoubleCompleteForSameContextIsIdempotent() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.adjustCurrentReps(by: -2)
        let context = try #require(fx.viewModel.completeContext)

        fx.viewModel.handle(action: .complete, context: context)
        let firstDeadline = try #require(fx.viewModel.restDeadline)
        let firstReps = fx.viewModel.currentReps
        let firstStepIndex = fx.viewModel.currentStepIndex
        let firstSetIndex = fx.viewModel.currentSetIndex
        let firstResults = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(firstResults.count == 1)

        fx.viewModel.handle(action: .complete, context: context)
        let secondResults = try fx.context.fetch(FetchDescriptor<StepResult>())

        #expect(secondResults.count == 1)
        #expect(secondResults.first?.id == firstResults.first?.id)
        #expect(secondResults.first?.actualReps == 8)
        #expect(fx.viewModel.phase == .rest)
        #expect(fx.viewModel.currentStepIndex == firstStepIndex)
        #expect(fx.viewModel.currentSetIndex == firstSetIndex)
        #expect(fx.viewModel.currentReps == firstReps)
        #expect(fx.viewModel.restDeadline == firstDeadline)
    }

    @Test
    func nearConcurrentDoubleCompleteForSameContextIsIdempotent() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        let context = try #require(fx.viewModel.completeContext)

        let first = Task { @MainActor in
            fx.viewModel.handle(action: .complete, context: context)
        }
        let second = Task { @MainActor in
            fx.viewModel.handle(action: .complete, context: context)
        }
        await first.value
        await second.value

        let deadline = try #require(fx.viewModel.restDeadline)
        let results = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(results.count == 1)
        #expect(results.first?.actualReps == 10)
        #expect(fx.viewModel.phase == .rest)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.currentReps == 10)

        fx.viewModel.handle(action: .complete, context: context)
        #expect(try fx.context.fetch(FetchDescriptor<StepResult>()).count == 1)
        #expect(fx.viewModel.phase == .rest)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.currentReps == 10)
        #expect(fx.viewModel.restDeadline == deadline)
    }

    @Test
    func zeroRestSynchronousDoubleCompleteDoesNotCompleteTheNextSet() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        let context = try #require(fx.viewModel.completeContext)

        fx.viewModel.handle(action: .complete, context: context)
        fx.viewModel.handle(action: .complete, context: context)

        let results = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(results.count == 1)
        #expect(results.first?.setIndex == 0)
        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 1)
    }

    @Test
    func zeroRestNearConcurrentDoubleCompleteDoesNotCompleteTheNextSet() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        let context = try #require(fx.viewModel.completeContext)

        let first = Task { @MainActor in
            fx.viewModel.handle(action: .complete, context: context)
        }
        let second = Task { @MainActor in
            fx.viewModel.handle(action: .complete, context: context)
        }
        await first.value
        await second.value

        let results = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(results.count == 1)
        #expect(results.first?.setIndex == 0)
        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 1)
    }

    @Test
    func skipThenBackRejectsTheStaleCompleteContext() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 1)
        fx.viewModel.start(routine: fx.routine)
        let staleContext = try #require(fx.viewModel.completeContext)

        fx.viewModel.handle(action: .skip)
        fx.viewModel.handle(action: .back)
        let resultsBeforeStaleComplete = try fx.context.fetch(FetchDescriptor<StepResult>())
        let skippedResult = try #require(resultsBeforeStaleComplete.first)
        #expect(resultsBeforeStaleComplete.count == 1)
        #expect(skippedResult.done == false)
        #expect(skippedResult.actualReps == nil)

        fx.viewModel.handle(action: .complete, context: staleContext)

        let resultsAfterStaleComplete = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(resultsAfterStaleComplete.count == 1)
        #expect(resultsAfterStaleComplete.first?.id == skippedResult.id)
        #expect(resultsAfterStaleComplete.first?.done == false)
        #expect(resultsAfterStaleComplete.first?.actualReps == nil)
        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)

        try Self.complete(fx.viewModel)
        #expect(try fx.context.fetch(FetchDescriptor<StepResult>()).count == 1)
        #expect(fx.viewModel.phase == .rest)
    }

    @Test
    func adjustedRepsAreRecordedWhenSetCompletes() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 1)
        fx.viewModel.start(routine: fx.routine)

        fx.viewModel.adjustCurrentReps(by: -2)
        fx.viewModel.adjustCurrentReps(by: 1)
        #expect(fx.viewModel.currentReps == 9)

        try Self.complete(fx.viewModel)

        let results = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(results.count == 1)
        #expect(results.first?.done == true)
        #expect(results.first?.actualReps == 9)
    }

    @Test
    func completingAgainAfterBackUpdatesTheSameSetResult() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 1)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.adjustCurrentReps(by: -2)
        try Self.complete(fx.viewModel)

        fx.viewModel.handle(action: .back)
        fx.viewModel.adjustCurrentReps(by: 3)
        try Self.complete(fx.viewModel)

        let results = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(results.count == 1)
        #expect(results.first?.done == true)
        #expect(results.first?.actualReps == 11)
    }

    @Test
    func repsAdjustmentStopsAtZeroAndResetsForNextSet() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        fx.viewModel.adjustCurrentReps(by: -20)
        #expect(fx.viewModel.currentReps == 0)
        try Self.complete(fx.viewModel)

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentSetIndex == 1)
        #expect(fx.viewModel.currentReps == 10)
    }

    @Test
    func restCompletionAdvancesToNextSet() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 3)
        fx.viewModel.start(routine: fx.routine)

        try Self.complete(fx.viewModel) // exercise → rest
        try Self.complete(fx.viewModel) // finish rest → next set

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 1)
    }

    @Test
    func restCompletionAdvancesToNextStepAfterFinalSet() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        // step 0 / set 0 → rest → set 1
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        // step 0 / set 1 (last set of step 0) → rest → step 1 / set 0
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 1)
        #expect(fx.viewModel.currentSetIndex == 0)
    }

    @Test
    func lastSetOfLastStepFinishesSession() async throws {
        // 1 step × 1 set: Complete → rest → Complete (finish rest) → done
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 1)
        fx.viewModel.start(routine: fx.routine)

        try Self.complete(fx.viewModel) // exercise → rest
        #expect(fx.viewModel.phase == .rest)

        try Self.complete(fx.viewModel) // finish rest → done

        #expect(fx.viewModel.phase == .done)
        #expect(fx.viewModel.sessionId == nil)
        #expect(!fx.viewModel.isRunning)
    }

    @Test
    func nilExerciseIdStepCompletesAndRemainsQueryableInHistoryData() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 1)
        let step = try #require(try fx.context.fetch(FetchDescriptor<Step>()).first)
        #expect(step.exerciseId == nil)

        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)

        #expect(fx.viewModel.phase == .done)
        let sessions = try fx.context.fetch(FetchDescriptor<Session>())
        let results = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(sessions.count == 1)
        #expect(sessions.first?.routineId == fx.routine.id)
        #expect(sessions.first?.status == .completed)
        #expect(results.count == 1)
        #expect(results.first?.stepId == step.id)
        #expect(results.first?.done == true)
        #expect(step.title == "Step 0")
        #expect(step.exerciseId == nil)
    }

    @Test
    func skipFromExerciseSkipsCurrentStepEvenWithRemainingSets() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 3, setsPerStep: 5)
        fx.viewModel.start(routine: fx.routine)

        fx.viewModel.handle(action: .skip)

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 1)
        #expect(fx.viewModel.currentSetIndex == 0)
    }

    @Test
    func skipDuringRestSkipsToNextStep() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 4)
        fx.viewModel.start(routine: fx.routine)

        try Self.complete(fx.viewModel) // step 0 / set 0 → rest
        #expect(fx.viewModel.phase == .rest)

        fx.viewModel.handle(action: .skip)

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 1)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.restDeadline == nil)
    }

    @Test
    func backMovesToPreviousSetWithinSameStep() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 3)
        fx.viewModel.start(routine: fx.routine)

        // restSeconds=0 → Complete short-circuits past rest and moves to next set.
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.currentSetIndex == 1)

        fx.viewModel.handle(action: .back)

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
    }

    @Test
    func backCrossesStepBoundary() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        // step 0 / set 0 → set 1 → step 1 / set 0
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.currentStepIndex == 1)
        #expect(fx.viewModel.currentSetIndex == 0)

        fx.viewModel.handle(action: .back)

        // Should land on the last set of the previous step.
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 1)
    }

    @Test
    func backAtFirstSetIsANoOpAndKeepsAdjustedReps() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.adjustCurrentReps(by: -3)
        let contextBeforeBack = try #require(fx.viewModel.completeContext)

        fx.viewModel.handle(action: .back)

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.currentReps == 7)
        #expect(fx.viewModel.completeContext == contextBeforeBack)

        fx.viewModel.handle(action: .complete, context: contextBeforeBack)
        #expect(fx.viewModel.currentSetIndex == 1)
    }

    @Test
    func backToPreviousSetRestoresItsRecordedActualReps() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.adjustCurrentReps(by: -3)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.currentSetIndex == 1)
        #expect(fx.viewModel.currentReps == 10)

        fx.viewModel.handle(action: .back)

        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.currentReps == 7)
    }

    @Test
    func backAcrossExerciseBoundaryRestoresPreviousExercisesLastRecordedReps() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 2, setsPerStep: 1)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.adjustCurrentReps(by: -4)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.currentStepIndex == 1)
        #expect(fx.viewModel.currentSetIndex == 0)

        fx.viewModel.handle(action: .back)

        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.currentReps == 6)
    }

    @Test
    func plus15HasNoEffectDuringExercise() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        let deadlineBefore = fx.viewModel.restDeadline

        fx.viewModel.handle(action: .extend)

        #expect(fx.viewModel.restDeadline == deadlineBefore) // both nil
        #expect(fx.viewModel.phase == .exercise)
    }

    @Test
    func plus15ExtendsDeadlineDuringRest() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel) // → rest

        let before = try #require(fx.viewModel.restDeadline)
        fx.viewModel.handle(action: .extend)
        let after = try #require(fx.viewModel.restDeadline)

        let delta = after.timeIntervalSince(before)
        #expect(abs(delta - 15.0) < 0.05)
        #expect(fx.viewModel.phase == .rest)
    }

    @Test
    func minus15ShortensDeadlineWithoutGoingNegative() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)

        let before = try #require(fx.viewModel.restDeadline)
        fx.viewModel.shortenRest()
        let after = try #require(fx.viewModel.restDeadline)

        #expect(abs(after.timeIntervalSince(before) + 15.0) < 0.1)
        #expect(fx.viewModel.phase == .rest)
        #expect(fx.viewModel.remainingSeconds >= 0)
    }

    @Test
    func minus15AtEndOfShortRestUsesNormalCompletionTransition() async throws {
        let fx = try Self.makeFixture(restSeconds: 5, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)

        fx.viewModel.shortenRest()

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentSetIndex == 1)
        #expect(fx.viewModel.restDeadline == nil)
        #expect(fx.viewModel.remainingSeconds == 0)
    }

    @Test
    func recoveryRestoresInProgressSession() async throws {
        // Build fixture and run it forward by one set, then drop the VM.
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel) // step 0 set 0 → set 1 (rest=0)
        #expect(fx.viewModel.currentSetIndex == 1)
        fx.viewModel.adjustCurrentReps(by: -3)
        #expect(fx.viewModel.currentReps == 7)

        let savedSessionId = try #require(fx.viewModel.sessionId)

        // Simulate the app being backgrounded (saves persistent state).
        fx.viewModel.appDidEnterBackground()

        // Build a fresh VM against the same context + same UserDefaults.
        let settings = SettingsStore(defaults: fx.defaults)
        let recovered = RunnerViewModel(settings: settings)
        recovered.configure(modelContext: fx.context)

        #expect(recovered.sessionId == savedSessionId)
        #expect(recovered.currentStepIndex == 0)
        #expect(recovered.currentSetIndex == 1)
        #expect(recovered.currentReps == 7)
        #expect(recovered.phase == .exercise)
        #expect(recovered.isRunning)
    }

    @Test
    func recoveryClearsWhenSessionIsNoLongerInProgress() async throws {
        // Run the routine to completion, then verify a fresh VM starts idle.
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 1)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel) // 1×1 with rest=0 → done

        #expect(fx.viewModel.phase == .done)

        let recovered = RunnerViewModel(settings: SettingsStore(defaults: fx.defaults))
        recovered.configure(modelContext: fx.context)

        #expect(recovered.phase == .done)
        #expect(recovered.sessionId == nil)
        #expect(!recovered.isRunning)
    }

    // MARK: - Cancellation
    //
    //  `endSessionEarly` had no coverage at all: stubbing it out left every
    //  Runner test green. It is the one path that ends a workout the user did
    //  not finish, and what it must *not* do is as important as what it does —
    //  a cancelled session that stayed `.inProgress` would be restored on the
    //  next launch, putting the user back into a workout they walked away from.

    @Test
    func cancellingEndsTheRunAndStopsTheWorkout() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        #expect(fx.viewModel.isRunning)

        fx.viewModel.endSessionEarly()

        #expect(fx.viewModel.isRunning == false)
        #expect(fx.viewModel.restDeadline == nil)
    }

    @Test
    func cancellingRecordsTheSessionAsAbandoned() async throws {
        // It is saved as an interruption, not deleted: the alert says
        // 「このセッションは中断として保存されます」 and History is where that
        // promise is kept. The status is named exactly, because "not
        // completed" would also be satisfied by leaving it `.inProgress` —
        // which is the failure that puts the user back into an abandoned
        // workout on the next launch.
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        fx.viewModel.endSessionEarly()

        let sessions = try fx.context.fetch(FetchDescriptor<Session>())
        #expect(sessions.count == 1)
        let session = try #require(sessions.first)
        #expect(session.status == .abandoned)
    }

    @Test
    func aLongRunAsksForTheEndTimeAndEndsAtTheConfirmedOne() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>()).first)
        defer { WorkoutActivityLog.clear(session.id) }
        #expect(fx.viewModel.endTimePolicy() == nil)                 // a fresh run is not asked

        try Self.complete(fx.viewModel)                              // one set recorded
        let lastSet = try #require(WorkoutActivityLog.lastSet(of: session.id))
        session.startedAt = lastSet.addingTimeInterval(-3600)
        let policy = try #require(fx.viewModel.endTimePolicy(now: lastSet.addingTimeInterval(8 * 3600)))
        #expect(policy.suggestedEnd == lastSet)

        fx.viewModel.endSessionEarly(endedAt: lastSet)
        #expect(session.status == .abandoned)
        #expect(session.endedAt == lastSet)
        #expect(session.totalSeconds == 3600)
        #expect(WorkoutActivityLog.lastSet(of: session.id) == nil)
    }

    @Test
    func aLongRunsLastSetHoldsTheFinishUntilItsEndTimeIsConfirmed() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>()).first)
        defer { WorkoutActivityLog.clear(session.id) }
        session.startedAt = Date().addingTimeInterval(-8 * 3600)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)                              // the last set

        // Held: nothing finalized, nothing more to complete, no summary yet.
        #expect(fx.viewModel.pendingFinish != nil)
        #expect(session.status == .inProgress)
        #expect(fx.viewModel.completion == nil)
        #expect(fx.viewModel.completeContext == nil)

        let end = session.startedAt.addingTimeInterval(5400)
        fx.viewModel.confirmPendingFinish(endedAt: end)
        #expect(session.status == .completed)
        #expect(session.endedAt == end)
        #expect(session.totalSeconds == 5400)
        #expect(fx.viewModel.completion?.duration == 5400)
        #expect(fx.viewModel.pendingFinish == nil)

        // A second confirmation (a double tap) writes nothing more.
        fx.viewModel.confirmPendingFinish(endedAt: nil)
        #expect(session.endedAt == end)
        let results = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(results.count == 2)
    }

    @Test
    func aShortRunsLastSetFinishesWithoutAsking() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 1)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.pendingFinish == nil)
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>()).first)
        #expect(session.status == .completed)
    }

    @Test
    func aHeldFinishSurvivesARelaunchWithoutDuplicatingTheLastSet() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 1, setsPerStep: 1)
        fx.viewModel.start(routine: fx.routine)
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>()).first)
        defer { WorkoutActivityLog.clear(session.id) }
        session.startedAt = Date().addingTimeInterval(-8 * 3600)
        try fx.context.save()
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.pendingFinish != nil)
        let lastSet = try #require(WorkoutActivityLog.lastSet(of: session.id))

        // The process ends with the sheet open.
        let relaunched = RunnerViewModel(settings: SettingsStore(defaults: fx.defaults))
        relaunched.configure(modelContext: fx.context)
        #expect(relaunched.sessionId == session.id)
        #expect(relaunched.isRunning)
        #expect(WorkoutActivityLog.lastSet(of: session.id) == lastSet)
        #expect(relaunched.endTimePolicy()?.suggestedEnd == lastSet)

        try Self.complete(relaunched)                                // the same set again
        #expect(relaunched.pendingFinish != nil)
        relaunched.confirmPendingFinish(endedAt: nil)
        #expect(session.status == .completed)
        let results = try fx.context.fetch(FetchDescriptor<StepResult>())
        #expect(results.count == 1)
        #expect(WorkoutActivityLog.lastSet(of: session.id) == nil)
    }

    @Test
    func askingForTheEndTimeChangesNothing() async throws {
        // The sheet's キャンセル only closes it: reading the policy must not
        // end, hold or alter the workout.
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>()).first)
        defer { WorkoutActivityLog.clear(session.id) }
        session.startedAt = Date().addingTimeInterval(-8 * 3600)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.endTimePolicy() != nil)
        #expect(session.status == .inProgress)
        #expect(fx.viewModel.isRunning)
        #expect(fx.viewModel.pendingFinish == nil)
        #expect(fx.viewModel.completeContext != nil)
    }

    @Test
    func endingEarlyWithoutAConfirmedEndStillEndsNow() async throws {
        let fx = try Self.makeFixture(restSeconds: 0, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>()).first)
        session.startedAt = Date().addingTimeInterval(-7 * 3600)
        fx.viewModel.endSessionEarly()
        #expect(session.totalSeconds >= 7 * 3600)                     // never shortened by itself
    }

    @Test
    func cancellingClosesTheSessionsTimeRange() async throws {
        // `endedAt` is what makes the row finished rather than open, and
        // `totalSeconds` is derived from it. Asserted as the relationship
        // rather than a literal: the elapsed value depends on how long the
        // test took, but that it equals the range it came from does not.
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        fx.viewModel.endSessionEarly()

        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>()).first)
        let endedAt = try #require(session.endedAt)
        #expect(endedAt >= session.startedAt)
        #expect(session.totalSeconds == Int(endedAt.timeIntervalSince(session.startedAt)))
        #expect(session.totalSeconds >= 0)
    }

    @Test
    func aCancelledSessionIsNotRestoredOnRelaunch() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.endSessionEarly()

        // A fresh view model over the same store is what a relaunch looks like.
        let fresh = RunnerViewModel(settings: SettingsStore())
        fresh.configure(modelContext: fx.context)

        #expect(fresh.isRunning == false)
    }

    @Test
    func cancellingDoesNotShowTheCompletionSummary() async throws {
        // The completion screen celebrates a finished workout. Showing it for
        // one the user abandoned would be both wrong and slightly insulting.
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        fx.viewModel.endSessionEarly()

        #expect(fx.viewModel.completion == nil)
        #expect(fx.viewModel.shouldPresentRunner == false)
    }

    @Test
    func cancellingTwiceCreatesNoSecondSession() async throws {
        let fx = try Self.makeFixture(restSeconds: 60, stepCount: 2, setsPerStep: 2)
        fx.viewModel.start(routine: fx.routine)

        fx.viewModel.endSessionEarly()
        fx.viewModel.endSessionEarly()

        #expect(try fx.context.fetch(FetchDescriptor<Session>()).count == 1)
    }
}

// MARK: - Per-set weight

@MainActor
struct RunnerSetWeightTests {

    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let steps: [Step]
        let context: ModelContext
    }

    private static func makeFixture(exerciseIds: [String?] = ["bench_press", "bench_press"], sets: Int = 2, restSeconds: Int = 0) throws -> Fixture {
        RunnerPersistence.clear()
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let routine = Routine(name: "Weights")
        context.insert(routine)
        var steps: [Step] = []
        for (index, id) in exerciseIds.enumerated() {
            let step = Step(routineId: routine.id, order: index, title: "Step \(index)", sets: sets, repsTarget: 10, restSeconds: restSeconds, exerciseId: id)
            context.insert(step)
            steps.append(step)
        }
        try context.save()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.weight.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let viewModel = RunnerViewModel(settings: settings)
        viewModel.configure(modelContext: context)
        return Fixture(viewModel: viewModel, routine: routine, steps: steps, context: context)
    }

    private static func complete(_ vm: RunnerViewModel) throws {
        vm.handle(action: .complete, context: try #require(vm.completeContext))
    }

    private static func results(_ fx: Fixture) throws -> [StepResult] {
        let order = Dictionary(uniqueKeysWithValues: fx.steps.enumerated().map { ($1.id, $0) })
        return try fx.context.fetch(FetchDescriptor<StepResult>()).sorted {
            let l = order[$0.stepId] ?? 0, r = order[$1.stepId] ?? 0
            return l != r ? l < r : $0.setIndex < $1.setIndex
        }
    }

    @Test
    func completeRecordsRepsAndWeightOnTheSameResult() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(60)
        try Self.complete(fx.viewModel)
        let r = try #require(try Self.results(fx).first)
        #expect(r.done)
        #expect(r.actualReps == 10)
        #expect(r.weightKg == 60)
    }

    @Test
    func decimalWeightIsStoredExactly() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(62.5)
        try Self.complete(fx.viewModel)
        #expect(try Self.results(fx).first?.weightKg == 62.5)
    }

    @Test
    func blankWeightStaysNilNotZero() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        #expect(try Self.results(fx).first?.weightKg == nil)
    }

    @Test
    func invalidWeightsAreRejected() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(50)
        for bad in [-1, .nan, .infinity, SetWeight.maximumKg + 1] {
            fx.viewModel.setCurrentWeight(bad)
            #expect(fx.viewModel.currentWeightKg == 50)
        }
        fx.viewModel.setCurrentWeight(0)
        #expect(fx.viewModel.currentWeightKg == 0)
        fx.viewModel.adjustCurrentWeight(by: -2.5)
        #expect(fx.viewModel.currentWeightKg == 0)
    }

    @Test
    func skipLeavesNoWeight() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(60)
        fx.viewModel.handle(action: .skip)
        let r = try #require(try Self.results(fx).first)
        #expect(!r.done)
        #expect(r.actualReps == nil)
        #expect(r.weightKg == nil)
    }

    @Test
    func nextSetStartsFromPreviousWeightAndCanChange() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(60)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.currentSetIndex == 1)
        #expect(fx.viewModel.currentWeightKg == 60)
        // Not recorded for set 2 until it is completed.
        #expect(try Self.results(fx).count == 1)
        fx.viewModel.adjustCurrentWeight(by: 2.5)
        try Self.complete(fx.viewModel)
        let rs = try Self.results(fx)
        #expect(rs.map(\.weightKg) == [60, 62.5])
        #expect(rs.map(\.actualReps) == [10, 10])
    }

    @Test
    func newExerciseStartsWithoutWeight() throws {
        let fx = try Self.makeFixture(sets: 1)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(80)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.currentStepIndex == 1)
        #expect(fx.viewModel.currentWeightKg == nil)
    }

    @Test
    func backRestoresTheRecordedWeightAndRecompleteOverwrites() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(60)
        try Self.complete(fx.viewModel)
        fx.viewModel.setCurrentWeight(70)
        fx.viewModel.handle(action: .back)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.currentWeightKg == 60)
        fx.viewModel.setCurrentWeight(57.5)
        try Self.complete(fx.viewModel)
        let rs = try Self.results(fx)
        #expect(rs.count == 1)
        #expect(rs.first?.weightKg == 57.5)
        #expect(fx.viewModel.currentWeightKg == 57.5)
    }

    private static func relaunch(_ fx: Fixture) -> RunnerViewModel {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.weight.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let resumed = RunnerViewModel(settings: settings)
        resumed.configure(modelContext: fx.context)
        return resumed
    }

    @Test
    func resumeRestoresTheUncommittedDuration() throws {
        let fx = try Self.makeFixture(exerciseIds: ["treadmill_warmup", "bench_press"], sets: 2)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentDuration(DurationEntry(minutes: "5"))
        try Self.complete(fx.viewModel)                       // set 1 recorded: 300
        fx.viewModel.setCurrentDuration(DurationEntry(minutes: "12", seconds: "30"))

        let resumed = Self.relaunch(fx)
        #expect(resumed.currentStepIndex == 0 && resumed.currentSetIndex == 1)
        #expect(resumed.currentDuration == DurationEntry(minutes: "12", seconds: "30"))
        try Self.complete(resumed)
        #expect(try Self.results(fx).compactMap(\.actualDurationSeconds) == [300, 750])
        #expect(try Self.results(fx).allSatisfy { $0.actualReps == nil })
        // The next exercise starts with nothing carried over.
        #expect(resumed.currentStepIndex == 1 && resumed.currentDuration == DurationEntry())
        RunnerPersistence.clear()
    }

    @Test
    func resumeRestoresAnInvalidDurationAsTyped() throws {
        let fx = try Self.makeFixture(exerciseIds: ["treadmill_warmup"], sets: 1)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentDuration(DurationEntry(minutes: "12", seconds: "90"))

        let resumed = Self.relaunch(fx)
        #expect(resumed.currentDuration == DurationEntry(minutes: "12", seconds: "90"))   // not 59, not 13:30
        #expect(resumed.currentDurationIssue == .invalidSeconds)
        #expect(resumed.completeContext == nil)
        #expect(try Self.results(fx).isEmpty)
        RunnerPersistence.clear()
    }

    @Test
    func aSavedDurationIsNotAppliedToAnotherStep() throws {
        let fx = try Self.makeFixture(exerciseIds: ["treadmill_warmup"], sets: 1)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentDuration(DurationEntry(minutes: "12", seconds: "30"))
        // The saved state now points at a step that is no longer the one at its index.
        var state = try #require(RunnerPersistence.load())
        state.durationStepId = UUID()
        RunnerPersistence.save(state)

        let resumed = Self.relaunch(fx)
        #expect(resumed.currentStepIndex == 0)
        #expect(resumed.currentDuration == DurationEntry())
        RunnerPersistence.clear()
    }

    @Test
    func resumeOfARepExerciseIsUnchangedByDurations() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(80)
        fx.viewModel.adjustCurrentReps(by: 2)
        fx.viewModel.setCurrentDuration(DurationEntry(minutes: "5"))   // ignored
        let state = try #require(RunnerPersistence.load())
        #expect(state.durationStepId == nil && state.durationMinutes == nil && state.durationSeconds == nil)

        let resumed = Self.relaunch(fx)
        #expect(resumed.currentWeightKg == 80 && resumed.currentReps == 12)
        #expect(resumed.currentDuration == DurationEntry())
        try Self.complete(resumed)
        let result = try #require(try Self.results(fx).first)
        #expect(result.weightKg == 80 && result.actualReps == 12 && result.actualDurationSeconds == nil)
        RunnerPersistence.clear()
    }

    @Test
    func resumeRestoresTheUncommittedWeight() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(60)
        try Self.complete(fx.viewModel)
        fx.viewModel.adjustCurrentWeight(by: 2.5)

        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.weight.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let resumed = RunnerViewModel(settings: settings)
        resumed.configure(modelContext: fx.context)
        #expect(resumed.currentSetIndex == 1)
        #expect(resumed.currentWeightKg == 62.5)
        try Self.complete(resumed)
        #expect(try Self.results(fx).map(\.weightKg) == [60, 62.5])
        RunnerPersistence.clear()
    }

    @Test
    func legacyPersistedStateDecodesWithoutWeight() throws {
        let json = #"{"sessionId":"\#(UUID().uuidString)","routineId":"\#(UUID().uuidString)","phase":"exercise","stepIndex":0,"setIndex":0,"currentReps":8,"lastUpdatedAt":0}"#
        let state = try JSONDecoder().decode(RunnerPersistentState.self, from: Data(json.utf8))
        #expect(state.currentWeightKg == nil)
        #expect(state.currentReps == 8)
    }

    @Test
    func timedOrCardioExerciseHidesWeightAndRecordsNone() throws {
        let fx = try Self.makeFixture(exerciseIds: ["treadmill_warmup", nil], sets: 1)
        fx.viewModel.start(routine: fx.routine)
        #expect(!fx.viewModel.currentStepAcceptsWeight)
        fx.viewModel.setCurrentWeight(20)
        #expect(fx.viewModel.currentWeightKg == nil)
        fx.viewModel.setCurrentDuration(DurationEntry(minutes: "5"))
        try Self.complete(fx.viewModel)
        #expect(try Self.results(fx).first?.weightKg == nil)
        #expect(fx.viewModel.currentDuration == DurationEntry())   // the next set starts empty
        // Custom / unresolved exercise accepts a weight.
        #expect(fx.viewModel.currentStepAcceptsWeight)
    }

    @Test
    func previousPerformanceStillWorksAndCarriesWeights() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(60)
        try Self.complete(fx.viewModel)
        fx.viewModel.adjustCurrentWeight(by: 2.5)
        try Self.complete(fx.viewModel)
        try fx.context.save()

        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.refreshExerciseInsight()
        let previous = try #require(fx.viewModel.previousPerformance)
        #expect(previous.setReps == [10, 10])
        #expect(previous.setWeightsKg == [60, 62.5])
        #expect(fx.viewModel.progression != nil)
    }

    // MARK: Reps in reserve (the last completed set, any phase — #258)

    /// Sets RIR on the target the screen shows, as the chip does.
    private static func setRIR(_ vm: RunnerViewModel, _ value: Int?) throws {
        let last = try #require(vm.lastCompletedSet)
        vm.recordRepsInReserve(value, stepId: last.stepId, setIndex: last.setIndex)
    }

    @Test
    func theLastCompletedSetTakesRIRAndEditsOnlyIt() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 60)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        #expect(vm.lastCompletedSet == nil)                    // nothing done yet
        vm.setCurrentWeight(80)
        try Self.complete(vm)
        #expect(vm.phase == .rest)
        let last = try #require(vm.lastCompletedSet)
        #expect(last.stepId == fx.steps[0].id && last.setIndex == 0 && last.repsInReserve == nil)
        #expect(last.title == "Step 0" && last.valueText == "80 kg × 10 回")
        #expect(last.accessibilityLabel == "直前のセット、Step 0、セット 1、完了、80キログラム、10回")

        try Self.setRIR(vm, 2)                                 // nil → 2
        #expect(vm.lastCompletedSet?.repsInReserve == 2)
        #expect(vm.lastCompletedSet?.accessibilityLabel == "直前のセット、Step 0、セット 1、完了、80キログラム、10回、RIR 2")
        #expect(try Self.results(fx).map(\.repsInReserve) == [2])
        try Self.setRIR(vm, 1)                                 // 2 → 1
        #expect(try Self.results(fx).map(\.repsInReserve) == [1])
        try Self.setRIR(vm, 5)                                 // refused, not clamped; the copy keeps what is stored
        #expect(try Self.results(fx).map(\.repsInReserve) == [1])
        #expect(vm.lastCompletedSet?.repsInReserve == 1)
        try Self.setRIR(vm, nil)                               // 1 → nil
        let result = try #require(try Self.results(fx).first)
        #expect(result.repsInReserve == nil && vm.lastCompletedSet?.repsInReserve == nil)
        #expect(result.done && result.weightKg == 80 && result.actualReps == 10 && result.actualDurationSeconds == nil)
        #expect(vm.phase == .rest && vm.currentSetIndex == 0)  // the rest itself is untouched
    }

    @Test
    func zeroRestLeavesThePreviousSetEditable() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        #expect(vm.phase == .exercise && vm.currentSetIndex == 1)  // no rest: straight on
        #expect(vm.lastCompletedSet?.setIndex == 0)
        try Self.setRIR(vm, 2)
        #expect(try Self.results(fx).map(\.repsInReserve) == [2])   // set 1 only; set 2 has no result yet
        #expect(try Self.results(fx).map(\.setIndex) == [0])
    }

    @Test
    func aRestCutShortLeavesThePreviousSetEditable() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 60)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        try Self.complete(vm)                                  // Complete during rest: finishRest
        #expect(vm.phase == .exercise && vm.currentSetIndex == 1)
        try Self.setRIR(vm, 2)
        try Self.complete(vm)
        #expect(try Self.results(fx).map(\.repsInReserve) == [2, nil])
    }

    @Test
    func aSkippedRestLeavesThePreviousSetEditableOnTheNextStep() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press", "pull_up"], sets: 2, restSeconds: 60)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        vm.handle(action: .skip)                               // skip during rest: on to the next step
        #expect(vm.phase == .exercise && vm.currentStepIndex == 1)
        #expect(vm.lastCompletedSet?.stepId == fx.steps[0].id && vm.lastCompletedSet?.setIndex == 0)
        try Self.setRIR(vm, 2)
        let results = try Self.results(fx)
        #expect(results.map(\.stepId) == [fx.steps[0].id] && results.map(\.repsInReserve) == [2])
    }

    @Test
    func theNextCompletedSetBecomesTheTarget() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        #expect(vm.lastCompletedSet?.setIndex == 0)
        try Self.complete(vm)                                  // set 2; the workout finishes
        // The final set's target ends with the Runner (PR-2 covers it).
        #expect(vm.phase == .done && vm.lastCompletedSet == nil)

        let three = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 3, restSeconds: 0)
        three.viewModel.start(routine: three.routine)
        try Self.complete(three.viewModel)
        try Self.complete(three.viewModel)
        #expect(three.viewModel.lastCompletedSet?.setIndex == 1)
        try Self.setRIR(three.viewModel, 1)
        #expect(try Self.results(three).map(\.repsInReserve) == [nil, 1])
    }

    @Test
    func aLateChoiceGoesToTheSetItWasMadeForNeverTheNextOne() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 3, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        let shown = try #require(vm.lastCompletedSet)          // the chip shows set 1
        try Self.complete(vm)                                  // set 2 completes before the choice lands
        #expect(vm.lastCompletedSet?.setIndex == 1)
        vm.recordRepsInReserve(2, stepId: shown.stepId, setIndex: shown.setIndex)
        #expect(try Self.results(fx).map(\.repsInReserve) == [2, nil])
        #expect(vm.lastCompletedSet?.repsInReserve == nil)     // the set-2 copy is untouched
    }

    @Test
    func aTimedSetClearsTheTarget() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press", "treadmill_warmup"], sets: 1, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        #expect(vm.lastCompletedSet?.stepId == fx.steps[0].id)
        vm.setCurrentDuration(DurationEntry(minutes: "12", seconds: "30"))
        try Self.complete(vm)                                  // timed; the workout finishes
        #expect(vm.lastCompletedSet == nil)

        let fx2 = try Self.makeFixture(exerciseIds: ["bench_press", "treadmill_warmup", "bench_press"], sets: 1, restSeconds: 60)
        fx2.viewModel.start(routine: fx2.routine)
        try Self.complete(fx2.viewModel)
        try Self.complete(fx2.viewModel)                       // ends the rest
        fx2.viewModel.setCurrentDuration(DurationEntry(minutes: "10", seconds: "0"))
        try Self.complete(fx2.viewModel)
        #expect(fx2.viewModel.phase == .rest && fx2.viewModel.lastCompletedSet == nil)
        // The domain refuses a timed set even when asked directly.
        fx2.viewModel.recordRepsInReserve(2, stepId: fx2.steps[1].id, setIndex: 0)
        #expect(try Self.results(fx2).map(\.repsInReserve) == [nil, nil])
    }

    @Test
    func aSkippedSetKeepsTheTargetAndTakesNoRIR() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press", "bench_press"], sets: 2, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)                                  // step 0 set 1
        vm.handle(action: .skip)                               // step 0 set 2 skipped → step 1
        #expect(vm.currentStepIndex == 1)
        #expect(vm.lastCompletedSet?.stepId == fx.steps[0].id && vm.lastCompletedSet?.setIndex == 0)
        vm.recordRepsInReserve(2, stepId: fx.steps[0].id, setIndex: 1)   // the skipped set
        let skipped = try #require(try Self.results(fx).first { $0.setIndex == 1 })
        #expect(!skipped.done && skipped.repsInReserve == nil)
    }

    @Test
    func bodyweightAndAssistedSetsTakeRIR() throws {
        let fx = try Self.makeFixture(exerciseIds: ["pull_up", "assisted_pull_up"], sets: 1, restSeconds: 60)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        #expect(vm.lastCompletedSet?.valueText == "10 回")
        try Self.setRIR(vm, 2)
        try Self.complete(vm)                                  // ends the rest
        vm.setCurrentWeight(20)
        try Self.complete(vm)
        #expect(vm.lastCompletedSet?.stepId == fx.steps[1].id)
        try Self.setRIR(vm, 3)
        #expect(try Self.results(fx).map(\.repsInReserve) == [2, 3])
    }

    @Test
    func aWorkoutFinishesWithoutAnyRIR() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        #expect(vm.lastCompletedSet != nil)
        try Self.complete(vm)                                  // nothing waits on RIR
        #expect(vm.phase == .done)
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>()).first)
        #expect(session.status == .completed)
        #expect(try Self.results(fx).map(\.repsInReserve) == [nil, nil])
    }

    @Test
    func goingBackClearsTheTargetUntilTheSetIsCompletedAgain() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 3, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        try Self.complete(vm)
        #expect(vm.lastCompletedSet?.setIndex == 1)
        vm.handle(action: .back)                               // back onto set 2 to re-record it
        #expect(vm.currentSetIndex == 1 && vm.lastCompletedSet == nil)
        try Self.complete(vm)
        #expect(vm.lastCompletedSet?.setIndex == 1)

        let rest = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 60)
        rest.viewModel.start(routine: rest.routine)
        try Self.complete(rest.viewModel)
        rest.viewModel.handle(action: .back)                   // back out of the rest
        #expect(rest.viewModel.phase == .exercise && rest.viewModel.lastCompletedSet == nil)
    }

    @Test
    func theTargetAndItsRIRComeBackAfterARelaunch() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 3, restSeconds: 0)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(80)
        try Self.complete(fx.viewModel)
        try Self.setRIR(fx.viewModel, 2)
        let state = try #require(RunnerPersistence.load())
        #expect(state.phase == .exercise && state.lastCompletedStepId == fx.steps[0].id && state.lastCompletedSetIndex == 0)

        let resumed = Self.relaunch(fx)                        // restores in configure
        #expect(resumed.currentSetIndex == 1)
        #expect(resumed.lastCompletedSet?.stepId == fx.steps[0].id && resumed.lastCompletedSet?.setIndex == 0)
        #expect(resumed.lastCompletedSet?.repsInReserve == 2)
        resumed.recordRepsInReserve(1, stepId: fx.steps[0].id, setIndex: 0)
        let result = try #require(try Self.results(fx).first)
        #expect(result.repsInReserve == 1 && result.weightKg == 80 && result.actualReps == 10)
        RunnerPersistence.clear()
    }

    @Test
    func stateSavedBeforeTheTargetExistedStillDecodes() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 0)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        let current = try #require(RunnerPersistence.load())
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        #expect(json["lastCompletedStepId"] != nil)
        json.removeValue(forKey: "lastCompletedStepId")
        json.removeValue(forKey: "lastCompletedSetIndex")
        let old = try JSONDecoder().decode(RunnerPersistentState.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.lastCompletedStepId == nil && old.lastCompletedSetIndex == nil)
        #expect(old.sessionId == current.sessionId && old.stepIndex == current.stepIndex && old.setIndex == current.setIndex)

        RunnerPersistence.save(old)                            // resumes with no target, nothing else lost
        let resumed = Self.relaunch(fx)
        #expect(resumed.isRunning && resumed.currentSetIndex == 1 && resumed.lastCompletedSet == nil)
        RunnerPersistence.clear()
    }

    @Test
    func aStoredTargetThatNoLongerNamesADoneRepSetIsDropped() throws {
        func resume(_ fx: Fixture, stepId: UUID, setIndex: Int) throws -> RunnerViewModel {
            var state = try #require(RunnerPersistence.load())
            state.lastCompletedStepId = stepId
            state.lastCompletedSetIndex = setIndex
            RunnerPersistence.save(state)
            return Self.relaunch(fx)
        }
        let fx = try Self.makeFixture(exerciseIds: ["bench_press", "treadmill_warmup", "bench_press"], sets: 2, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)                                  // bench set 1 done
        vm.handle(action: .skip)                               // bench set 2 skipped
        vm.setCurrentDuration(DurationEntry(minutes: "5", seconds: "0"))
        try Self.complete(vm)                                  // treadmill set 1 done (timed)

        #expect(try resume(fx, stepId: fx.steps[0].id, setIndex: 0).lastCompletedSet?.setIndex == 0)   // valid
        #expect(try resume(fx, stepId: fx.steps[0].id, setIndex: 1).lastCompletedSet == nil)            // skipped
        #expect(try resume(fx, stepId: fx.steps[1].id, setIndex: 0).lastCompletedSet == nil)            // timed
        #expect(try resume(fx, stepId: fx.steps[2].id, setIndex: 0).lastCompletedSet == nil)            // not done
        #expect(try resume(fx, stepId: UUID(), setIndex: 0).lastCompletedSet == nil)                    // missing
        RunnerPersistence.clear()
    }

    // MARK: Reps in reserve (the final set, on the Completion screen — #258 Case C)

    @Test
    func aZeroRestFinalSetTakesRIRFromTheCompletionScreen() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 3, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.setCurrentWeight(80)
        try Self.complete(vm)
        try Self.complete(vm)
        vm.adjustCurrentReps(by: -2)
        try Self.complete(vm)                                  // set 3, 80 kg × 8: the workout ends
        #expect(vm.phase == .done && vm.completion != nil && vm.lastCompletedSet == nil)
        let final = try #require(vm.completionFinalSet)
        #expect(final.stepId == fx.steps[0].id && final.setIndex == 2 && final.repsInReserve == nil)
        #expect(final.valueText == "80 kg × 8 回")
        #expect(final.accessibilityLabel == "最後のセット、Step 0、セット 3、完了、80キログラム、8回")

        vm.recordCompletionRepsInReserve(2, for: try #require(vm.completionFinalSet)) // nil → 2
        #expect(vm.completionFinalSet?.repsInReserve == 2)
        #expect(try Self.results(fx).map(\.repsInReserve) == [nil, nil, 2])
        vm.recordCompletionRepsInReserve(1, for: try #require(vm.completionFinalSet)) // 2 → 1
        vm.recordCompletionRepsInReserve(5, for: try #require(vm.completionFinalSet)) // refused; both the copy and the result keep 1
        #expect(vm.completionFinalSet?.repsInReserve == 1)
        #expect(try Self.results(fx).map(\.repsInReserve) == [nil, nil, 1])
        vm.recordCompletionRepsInReserve(nil, for: try #require(vm.completionFinalSet)) // 1 → nil
        let last = try #require(try Self.results(fx).last)
        #expect(last.repsInReserve == nil && last.weightKg == 80 && last.actualReps == 8 && last.done)
    }

    @Test
    func theFinishedSessionAndItsNumbersStayAsTheyWere() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.setCurrentWeight(60)
        try Self.complete(vm)
        try Self.complete(vm)
        let summary = try #require(vm.completion)
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>()).first)
        let before = (session.status, session.endedAt, session.totalSeconds)
        vm.recordCompletionRepsInReserve(3, for: try #require(vm.completionFinalSet))
        #expect(session.status == .completed && session.endedAt == before.1 && session.totalSeconds == before.2)
        #expect(vm.completion == summary)                      // the screen's numbers are not recomputed
        let recomputed = WorkoutCompletionSummary.make(sessionId: session.id, duration: summary.duration,
                                                       results: try Self.results(fx), steps: fx.steps)
        #expect(recomputed.completedSetCount == summary.completedSetCount && recomputed.totalReps == summary.totalReps
                && recomputed.totalVolumeKg == summary.totalVolumeKg && recomputed.completedExerciseCount == summary.completedExerciseCount)
    }

    @Test
    func aRIRSetDuringTheFinalRestShowsOnTheCompletionScreen() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 1, restSeconds: 60)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        #expect(vm.phase == .rest)                             // the final set still rests
        try Self.setRIR(vm, 2)
        try Self.complete(vm)                                  // the rest ends: the workout finishes
        #expect(vm.completionFinalSet?.repsInReserve == 2)
        vm.recordCompletionRepsInReserve(4, for: try #require(vm.completionFinalSet))
        #expect(try Self.results(fx).map(\.repsInReserve) == [4])

        // Skipping the final rest still ends on that completed set.
        let skipped = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 1, restSeconds: 60)
        skipped.viewModel.start(routine: skipped.routine)
        try Self.complete(skipped.viewModel)
        skipped.viewModel.handle(action: .skip)
        #expect(skipped.viewModel.completion != nil && skipped.viewModel.completionFinalSet?.setIndex == 0)
    }

    @Test
    func aTimedFinalSetOffersNothingAndNeverAnEarlierStrengthSet() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press", "treadmill_warmup"], sets: 1, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)                                  // bench
        vm.setCurrentDuration(DurationEntry(minutes: "10", seconds: "0"))
        try Self.complete(vm)                                  // timed final
        #expect(vm.completion != nil && vm.completionFinalSet == nil)
        #expect(try Self.results(fx).allSatisfy { $0.repsInReserve == nil })
    }

    @Test
    func aWorkoutEndingOnASkippedSetOffersNothing() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)                                  // set 1 done
        vm.handle(action: .skip)                               // set 2 skipped: the workout ends
        #expect(vm.completion != nil && vm.completionFinalSet == nil)
        #expect(try Self.results(fx).allSatisfy { $0.repsInReserve == nil })
    }

    @Test
    func theCompletionTargetNeverFollowsANewWorkout() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 1, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        let shownA = try #require(vm.completionFinalSet)
        vm.dismissCompletion()                                 // closing without RIR is fine
        #expect(vm.completion == nil && vm.completionFinalSet == nil)
        vm.recordCompletionRepsInReserve(2, for: shownA)       // nothing to write to any more
        #expect(try Self.results(fx).map(\.repsInReserve) == [nil])

        vm.start(routine: fx.routine)                          // a second workout
        try Self.complete(vm)
        let shownB = try #require(vm.completionFinalSet)
        vm.recordCompletionRepsInReserve(3, for: shownB)       // its own final set only
        #expect(try fx.context.fetch(FetchDescriptor<Session>()).count == 2)
        let all = try Self.results(fx)
        #expect(all.first { $0.sessionId == shownA.sessionId }?.repsInReserve == nil)   // the first workout untouched
        #expect(all.first { $0.sessionId == shownB.sessionId }?.repsInReserve == 3)
        #expect(vm.completionFinalSet?.repsInReserve == 3)
    }

    /// The same routine run twice: step and set match, only the session
    /// differs — so an action kept from A must not land on B's final set.
    @Test
    func aStaleCompletionActionNeverReachesTheNextWorkout() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 1, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        let shownA = try #require(vm.completionFinalSet)
        vm.dismissCompletion()
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        let shownB = try #require(vm.completionFinalSet)
        #expect(shownA.stepId == shownB.stepId && shownA.setIndex == shownB.setIndex)
        #expect(shownA.sessionId != shownB.sessionId)

        vm.recordCompletionRepsInReserve(2, for: shownA)       // A's old action while B is shown
        #expect(try Self.results(fx).map(\.repsInReserve) == [nil, nil])
        #expect(vm.completionFinalSet == shownB)
    }

    @Test
    func aCompletionWriteForAnyOtherSetIsRefused() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 2, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        try Self.complete(vm)
        let shown = try #require(vm.completionFinalSet)
        vm.recordCompletionRepsInReserve(1, for: shown)
        let current = try #require(vm.completionFinalSet)
        func moved(sessionId: UUID? = nil, stepId: UUID? = nil, setIndex: Int? = nil) -> RunnerViewModel.LastCompletedSet {
            .init(sessionId: sessionId ?? current.sessionId, stepId: stepId ?? current.stepId,
                  setIndex: setIndex ?? current.setIndex, title: current.title, valueText: current.valueText,
                  accessibilityLabel: current.accessibilityLabel, repsInReserve: current.repsInReserve)
        }
        for other in [moved(sessionId: UUID()), moved(stepId: UUID()), moved(setIndex: 0)] {
            vm.recordCompletionRepsInReserve(3, for: other)
        }
        #expect(try Self.results(fx).map(\.repsInReserve) == [nil, 1])
        #expect(vm.completionFinalSet == current)
    }

    @Test
    func anAccountSwitchRefusesTheShownFinalSet() throws {
        let fx = try Self.makeFixture(exerciseIds: ["bench_press"], sets: 1, restSeconds: 0)
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        let shown = try #require(vm.completionFinalSet)
        vm.applyScope(.account(UUID()))                        // the guest's workout is no longer in scope
        vm.recordCompletionRepsInReserve(2, for: shown)
        #expect(try Self.results(fx).map(\.repsInReserve) == [nil])
    }

    @Test
    func bodyweightAndAssistedFinalSetsTakeRIR() throws {
        let pull = try Self.makeFixture(exerciseIds: ["pull_up"], sets: 1, restSeconds: 0)
        pull.viewModel.start(routine: pull.routine)
        try Self.complete(pull.viewModel)
        #expect(pull.viewModel.completionFinalSet?.valueText == "10 回")
        pull.viewModel.recordCompletionRepsInReserve(2, for: try #require(pull.viewModel.completionFinalSet))
        #expect(try Self.results(pull).map(\.repsInReserve) == [2])

        let assisted = try Self.makeFixture(exerciseIds: ["assisted_pull_up"], sets: 1, restSeconds: 0)
        assisted.viewModel.start(routine: assisted.routine)
        assisted.viewModel.setCurrentWeight(20)
        try Self.complete(assisted.viewModel)
        assisted.viewModel.recordCompletionRepsInReserve(3, for: try #require(assisted.viewModel.completionFinalSet))
        #expect(try Self.results(assisted).map(\.repsInReserve) == [3])
    }
}

/// Weighted "目安を適用": transient only, recorded on Complete, re-derived after
/// a replacement, and never mixing another account's history.
@MainActor
struct RunnerWeightedProgressionTests {

    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let step: Step
        let context: ModelContext
    }

    private static func makeFixture(scope: WorkoutDataScope = .guest) throws -> Fixture {
        RunnerPersistence.clear()
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let routine = Routine(name: "Progression")
        context.insert(routine)
        let step = Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 10, restSeconds: 0, exerciseId: "bench_press")
        context.insert(step)
        try context.save()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.wprog.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let viewModel = RunnerViewModel(settings: settings)
        viewModel.configure(modelContext: context, scope: scope)
        return Fixture(viewModel: viewModel, routine: routine, step: step, context: context)
    }

    /// One past completed session of `stepId` with the given sets.
    private static func seedHistory(_ fx: Fixture, stepId: UUID, weights: [Double?], reps: [Int] = [10, 10, 10], owner: UUID? = nil) throws {
        let past = Session(routineId: fx.routine.id, dayDate: .now, startedAt: Date().addingTimeInterval(-86_400), status: .completed)
        past.ownerAccountID = owner
        fx.context.insert(past)
        for (index, (r, w)) in zip(reps, weights).enumerated() {
            fx.context.insert(StepResult(sessionId: past.id, stepId: stepId, setIndex: index, done: true, actualReps: r, ownerAccountID: owner, weightKg: w))
        }
        try fx.context.save()
    }

    private static func resultCount(_ fx: Fixture) throws -> Int {
        try fx.context.fetch(FetchDescriptor<StepResult>()).count
    }

    @Test
    func applyingAWeightSuggestionSetsWeightAndRepsOnly() throws {
        let fx = try Self.makeFixture()
        try Self.seedHistory(fx, stepId: fx.step.id, weights: [60, 60, 60])
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.refreshExerciseInsight()
        let before = try Self.resultCount(fx)
        // Shown, not applied: the set starts with no weight.
        #expect(fx.viewModel.progression?.kind == .increaseWeight)
        #expect(fx.viewModel.currentWeightKg == nil)

        fx.viewModel.applyProgressionSuggestion()
        #expect(fx.viewModel.currentWeightKg == 62.5)
        #expect(fx.viewModel.currentReps == 10)
        #expect(try Self.resultCount(fx) == before)
        #expect(fx.step.repsTarget == 10)
        #expect(fx.step.sets == 3)

        fx.viewModel.handle(action: .complete, context: try #require(fx.viewModel.completeContext))
        let sessionId = try #require(fx.viewModel.sessionId)
        let recorded = try fx.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sessionId }
        #expect(recorded.count == 1)
        #expect(recorded.first?.weightKg == 62.5)
        #expect(recorded.first?.actualReps == 10)
        RunnerPersistence.clear()
    }

    @Test
    func userCanEnterAnyWeightWithoutApplying() throws {
        let fx = try Self.makeFixture()
        try Self.seedHistory(fx, stepId: fx.step.id, weights: [60, 60, 60])
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.refreshExerciseInsight()
        fx.viewModel.setCurrentWeight(55)
        fx.viewModel.handle(action: .complete, context: try #require(fx.viewModel.completeContext))
        let sessionId = try #require(fx.viewModel.sessionId)
        let recorded = try fx.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sessionId }
        #expect(recorded.first?.weightKg == 55)
        RunnerPersistence.clear()
    }

    @Test
    func replacementRecomputesFromTheNewExercise() throws {
        let fx = try Self.makeFixture()
        try Self.seedHistory(fx, stepId: fx.step.id, weights: [60, 60, 60])
        // History for the replacement target lives on another routine's step.
        let other = Step(routineId: UUID(), order: 0, title: "チェストプレス", sets: 3, repsTarget: 10, restSeconds: 0, exerciseId: "machine_chest_press")
        fx.context.insert(other)
        try Self.seedHistory(fx, stepId: other.id, weights: [40, 40, 40])
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.refreshExerciseInsight()
        #expect(fx.viewModel.progression?.suggestedWeightKg == 62.5)

        let candidate = GeneratedExercise(machineId: "chest_press", exerciseName: "チェストプレス", sets: 3, reps: 10, restSeconds: 0, cue: "", exerciseId: "machine_chest_press")
        #expect(fx.viewModel.replaceExercise(fx.step, with: candidate))
        #expect(fx.viewModel.progression?.suggestedWeightKg == 42.5)
        #expect(fx.viewModel.previousPerformance?.setWeightsKg == [40, 40, 40])
        RunnerPersistence.clear()
    }

    @Test
    func anotherAccountsWeightsAreNeverUsed() throws {
        let me = UUID()
        let fx = try Self.makeFixture(scope: .account(me))
        try Self.seedHistory(fx, stepId: fx.step.id, weights: [100, 100, 100], owner: UUID())
        try Self.seedHistory(fx, stepId: fx.step.id, weights: [100, 100, 100], owner: nil)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.refreshExerciseInsight()
        #expect(fx.viewModel.previousPerformance == nil)
        #expect(fx.viewModel.progression == nil)

        try Self.seedHistory(fx, stepId: fx.step.id, weights: [60, 60, 60], owner: me)
        fx.viewModel.refreshExerciseInsight()
        #expect(fx.viewModel.progression?.suggestedWeightKg == 62.5)
        RunnerPersistence.clear()
    }

    @Test
    func endingEarlyAfterOneSetKeepsTheOlderFullRecordAsLastTime() throws {
        let fx = try Self.makeFixture()
        try Self.seedHistory(fx, stepId: fx.step.id, weights: [60, 60, 60])
        // Today: one set at 62.5, then "中断して終了".
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.setCurrentWeight(62.5)
        fx.viewModel.handle(action: .complete, context: try #require(fx.viewModel.completeContext))
        fx.viewModel.endSessionEarly()
        try fx.context.save()

        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.refreshExerciseInsight()
        #expect(fx.viewModel.previousPerformance?.setWeightsKg == [60, 60, 60])
        #expect(fx.viewModel.progression?.kind == .increaseWeight)
        #expect(fx.viewModel.progression?.suggestedWeightKg == 62.5)
        RunnerPersistence.clear()
    }

    @Test
    func duplicatedStepUsesOnlyItsOwnHistory() throws {
        let fx = try Self.makeFixture()
        // A second bench step in the same routine (e.g. via 複製).
        let backOff = Step(routineId: fx.routine.id, order: 1, title: "ベンチプレス", sets: 3, repsTarget: 10, restSeconds: 0, exerciseId: "bench_press")
        fx.context.insert(backOff)
        let past = Session(routineId: fx.routine.id, dayDate: .now, startedAt: Date().addingTimeInterval(-86_400), status: .completed)
        fx.context.insert(past)
        for i in 0..<3 { fx.context.insert(StepResult(sessionId: past.id, stepId: fx.step.id, setIndex: i, done: true, actualReps: 10, weightKg: 60)) }
        fx.context.insert(StepResult(sessionId: past.id, stepId: backOff.id, setIndex: 0, done: true, actualReps: 10, weightKg: 40))
        try fx.context.save()

        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.refreshExerciseInsight()
        #expect(fx.viewModel.previousPerformance?.setWeightsKg == [60, 60, 60])
        #expect(fx.viewModel.progression?.suggestedWeightKg == 62.5)
        RunnerPersistence.clear()
    }

    @Test
    func repOnlySuggestionLeavesTheWeightAlone() throws {
        let fx = try Self.makeFixture()
        try Self.seedHistory(fx, stepId: fx.step.id, weights: [nil, nil, nil])
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.refreshExerciseInsight()
        fx.viewModel.setCurrentWeight(50)
        fx.viewModel.applyProgressionSuggestion()
        #expect(fx.viewModel.currentReps == 11)
        #expect(fx.viewModel.currentWeightKg == 50)
        RunnerPersistence.clear()
    }
}


/// `StepResult.plannedSetsAtExecution`: the first result of a
/// (session, step) snapshots `step.sets`, every later one — including after a
/// resume or a Back overwrite — keeps that value.
@MainActor
struct RunnerPlannedSetsSnapshotTests {

    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let steps: [Step]
        let context: ModelContext
        let defaults: UserDefaults
    }

    private static func makeFixture(sets: [Int], exerciseId: String? = "bench_press", restSeconds: Int = 0) throws -> Fixture {
        RunnerPersistence.clear()
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let routine = Routine(name: "Planned")
        context.insert(routine)
        let steps = sets.enumerated().map { index, count in
            Step(routineId: routine.id, order: index, title: "Step \(index)", sets: count, repsTarget: 10, restSeconds: restSeconds, exerciseId: exerciseId)
        }
        steps.forEach(context.insert)
        try context.save()
        let defaults = UserDefaults(suiteName: "test.planned.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: defaults)
        settings.notificationsEnabled = false
        let viewModel = RunnerViewModel(settings: settings)
        viewModel.configure(modelContext: context)
        return Fixture(viewModel: viewModel, routine: routine, steps: steps, context: context, defaults: defaults)
    }

    private static func complete(_ vm: RunnerViewModel) throws {
        vm.handle(action: .complete, context: try #require(vm.completeContext))
    }

    /// Results of `step`, in set order.
    private static func results(_ fx: Fixture, _ step: Step) throws -> [StepResult] {
        let stepId = step.id
        return try fx.context.fetch(FetchDescriptor<StepResult>(predicate: #Predicate { $0.stepId == stepId }))
            .sorted { $0.setIndex < $1.setIndex }
    }

    @Test
    func everyCompletedSetCarriesThePlannedCount() throws {
        let fx = try Self.makeFixture(sets: [3])
        fx.viewModel.start(routine: fx.routine)
        for _ in 0..<3 { try Self.complete(fx.viewModel) }
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.map(\.setIndex) == [0, 1, 2])
        #expect(results.map(\.plannedSetsAtExecution) == [3, 3, 3])
        RunnerPersistence.clear()
    }

    @Test
    func aSkippedSetCarriesThePlannedCount() throws {
        let fx = try Self.makeFixture(sets: [3, 3])
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.handle(action: .skip)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.count == 1)
        #expect(results.first?.done == false)
        #expect(results.first?.plannedSetsAtExecution == 3)
        RunnerPersistence.clear()
    }

    @Test
    func skippingTheRestFromRestLeavesOneOfThree() throws {
        let fx = try Self.makeFixture(sets: [3, 3], restSeconds: 60)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.phase == .rest)
        fx.viewModel.handle(action: .skip) // rest-phase skip: no results for sets 1–2
        #expect(fx.viewModel.currentStepIndex == 1)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.filter(\.done).count == 1)
        #expect(results.map(\.plannedSetsAtExecution) == [3])
        RunnerPersistence.clear()
    }

    @Test
    func endingEarlyKeepsThePlannedCountOnTheDoneSets() throws {
        let fx = try Self.makeFixture(sets: [4, 3])
        fx.viewModel.start(routine: fx.routine)
        let sessionId = try #require(fx.viewModel.sessionId)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        fx.viewModel.endSessionEarly()
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>(predicate: #Predicate { $0.id == sessionId })).first)
        #expect(session.status == .abandoned)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.map(\.done) == [true, true])
        #expect(results.map(\.plannedSetsAtExecution) == [4, 4])
        RunnerPersistence.clear()
    }

    @Test
    func resumeKeepsTheFirstSnapshotEvenIfTheStepChanged() throws {
        let fx = try Self.makeFixture(sets: [4])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        fx.viewModel.appDidEnterBackground()
        // The routine is edited while the workout is suspended.
        fx.steps[0].sets = 5
        try fx.context.save()

        let resumed = RunnerViewModel(settings: SettingsStore(defaults: fx.defaults))
        resumed.configure(modelContext: fx.context)
        #expect(resumed.currentSetIndex == 2)
        try Self.complete(resumed)
        try Self.complete(resumed)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.map(\.setIndex) == [0, 1, 2, 3])
        #expect(results.map(\.plannedSetsAtExecution) == [4, 4, 4, 4])
        RunnerPersistence.clear()
    }

    @Test
    func resumingALegacySessionKeepsItsUnknownSnapshot() throws {
        let fx = try Self.makeFixture(sets: [4])
        fx.viewModel.start(routine: fx.routine)
        let sessionId = try #require(fx.viewModel.sessionId)
        try Self.complete(fx.viewModel)
        // Stand-in for a V12 result migrated to V13: same session and step,
        // recorded before the snapshot existed, so it is unknown (nil).
        let legacy = try #require(try Self.results(fx, fx.steps[0]).first)
        legacy.plannedSetsAtExecution = nil
        try fx.context.save()
        fx.viewModel.appDidEnterBackground()

        let resumed = RunnerViewModel(settings: SettingsStore(defaults: fx.defaults))
        resumed.configure(modelContext: fx.context)
        #expect(resumed.sessionId == sessionId)
        #expect(resumed.currentSetIndex == 1)
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>(predicate: #Predicate { $0.id == sessionId })).first)
        #expect(session.status == .inProgress)
        try Self.complete(resumed)

        let results = try Self.results(fx, fx.steps[0])
        #expect(results.count == 2)
        #expect(results.map(\.sessionId) == [sessionId, sessionId])
        #expect(results.map(\.stepId) == [fx.steps[0].id, fx.steps[0].id])
        #expect(results.map(\.setIndex) == [0, 1])
        #expect(results.map(\.done) == [true, true])
        #expect(results.map(\.actualReps) == [10, 10])
        // Never filled in from the live `step.sets` (4), never mixed.
        #expect(results.map(\.plannedSetsAtExecution) == [nil, nil])
        #expect(results.map(\.plannedSetsAtExecution) != [nil, 4])
        RunnerPersistence.clear()
    }

    @Test
    func changingStepSetsAfterTheFirstResultNeverSplitsTheSnapshot() throws {
        let fx = try Self.makeFixture(sets: [4])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        fx.steps[0].sets = 2
        try Self.complete(fx.viewModel)
        #expect(try Self.results(fx, fx.steps[0]).map(\.plannedSetsAtExecution) == [4, 4])
        RunnerPersistence.clear()
    }

    @Test
    func overwritingASetViaBackKeepsItsSnapshot() throws {
        let fx = try Self.makeFixture(sets: [3])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        fx.steps[0].sets = 5
        fx.viewModel.handle(action: .back)
        #expect(fx.viewModel.currentSetIndex == 0)
        fx.viewModel.adjustCurrentReps(by: -2)
        try Self.complete(fx.viewModel)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.count == 1)
        #expect(results.first?.actualReps == 8)
        #expect(results.first?.plannedSetsAtExecution == 3)
        RunnerPersistence.clear()
    }

    @Test
    func duplicatedStepsOfOneExerciseKeepTheirOwnPlannedCounts() throws {
        let fx = try Self.makeFixture(sets: [3, 4])
        fx.viewModel.start(routine: fx.routine)
        for _ in 0..<7 { try Self.complete(fx.viewModel) }
        #expect(fx.steps.map(\.exerciseId) == ["bench_press", "bench_press"])
        #expect(try Self.results(fx, fx.steps[0]).map(\.plannedSetsAtExecution) == [3, 3, 3])
        #expect(try Self.results(fx, fx.steps[1]).map(\.plannedSetsAtExecution) == [4, 4, 4, 4])
        RunnerPersistence.clear()
    }

    @Test
    func aReplacedExerciseSnapshotsAtItsFirstResult() throws {
        let fx = try Self.makeFixture(sets: [3])
        fx.viewModel.start(routine: fx.routine)
        let candidate = GeneratedExercise(machineId: "chest_press", exerciseName: "チェストプレス", sets: 5, reps: 10, restSeconds: 0, cue: "", exerciseId: "machine_chest_press")
        #expect(fx.viewModel.replaceExercise(fx.steps[0], with: candidate))
        try Self.complete(fx.viewModel)
        // The replacement keeps the step's own sets (3), not the candidate's.
        #expect(fx.steps[0].exerciseId == "machine_chest_press")
        #expect(try Self.results(fx, fx.steps[0]).map(\.plannedSetsAtExecution) == [3])
        RunnerPersistence.clear()
    }

    @Test
    func guestAdoptionKeepsThePlannedCount() throws {
        let fx = try Self.makeFixture(sets: [2])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        try fx.context.save()
        let account = UUID()
        let summary = try AccountScopedSyncStore().adoptGuestWorkoutData(for: account, in: fx.context)
        #expect(summary.adoptedStepResults == 2)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.map(\.ownerAccountID) == [account, account])
        #expect(results.map(\.plannedSetsAtExecution) == [2, 2])
        RunnerPersistence.clear()
    }
}

/// `StepResult.exerciseIdAtExecution` / `exerciseTitleAtExecution`: the first
/// result of a (session, step) snapshots the step's exercise, every later one —
/// after a resume, a Back overwrite, or a live edit of the step — keeps it.
@MainActor
struct RunnerExerciseSnapshotTests {

    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let steps: [Step]
        let context: ModelContext
        let defaults: UserDefaults
    }

    private static func makeFixture(sets: [Int], exerciseIds: [String?]? = nil, restSeconds: Int = 0) throws -> Fixture {
        RunnerPersistence.clear()
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let routine = Routine(name: "Exercise")
        context.insert(routine)
        let ids = exerciseIds ?? Array(repeating: "bench_press", count: sets.count)
        let steps = sets.enumerated().map { index, count in
            Step(routineId: routine.id, order: index, title: "ベンチプレス", sets: count, repsTarget: 10, restSeconds: restSeconds, exerciseId: ids[index])
        }
        steps.forEach(context.insert)
        try context.save()
        let defaults = UserDefaults(suiteName: "test.exercise.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: defaults)
        settings.notificationsEnabled = false
        let viewModel = RunnerViewModel(settings: settings)
        viewModel.configure(modelContext: context)
        return Fixture(viewModel: viewModel, routine: routine, steps: steps, context: context, defaults: defaults)
    }

    private static func complete(_ vm: RunnerViewModel) throws {
        vm.handle(action: .complete, context: try #require(vm.completeContext))
    }

    private static func results(_ fx: Fixture, _ step: Step) throws -> [StepResult] {
        let stepId = step.id
        return try fx.context.fetch(FetchDescriptor<StepResult>(predicate: #Predicate { $0.stepId == stepId }))
            .sorted { $0.setIndex < $1.setIndex }
    }

    private static func ids(_ results: [StepResult]) -> [String?] { results.map(\.exerciseIdAtExecution) }
    private static func titles(_ results: [StepResult]) -> [String?] { results.map(\.exerciseTitleAtExecution) }

    private static let chestPress = GeneratedExercise(machineId: "chest_press", exerciseName: "チェストプレス", sets: 3, reps: 10, restSeconds: 0, cue: "", exerciseId: "machine_chest_press")

    @Test
    func everyCompletedSetCarriesTheExercise() throws {
        let fx = try Self.makeFixture(sets: [3])
        fx.viewModel.start(routine: fx.routine)
        for _ in 0..<3 { try Self.complete(fx.viewModel) }
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.map(\.setIndex) == [0, 1, 2])
        #expect(Self.ids(results) == ["bench_press", "bench_press", "bench_press"])
        #expect(Self.titles(results) == ["ベンチプレス", "ベンチプレス", "ベンチプレス"])
        RunnerPersistence.clear()
    }

    @Test
    func aSkippedSetCarriesTheExercise() throws {
        let fx = try Self.makeFixture(sets: [3, 3])
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.handle(action: .skip)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.map(\.done) == [false])
        #expect(Self.ids(results) == ["bench_press"])
        #expect(Self.titles(results) == ["ベンチプレス"])
        RunnerPersistence.clear()
    }

    @Test
    func skippingTheRestLeavesTheExerciseOnTheRecordedSet() throws {
        let fx = try Self.makeFixture(sets: [3, 3], restSeconds: 60)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.phase == .rest)
        fx.viewModel.handle(action: .skip) // rest-phase skip: no results for sets 1–2
        #expect(fx.viewModel.currentStepIndex == 1)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.count == 1)
        #expect(Self.ids(results) == ["bench_press"])
        #expect(Self.titles(results) == ["ベンチプレス"])
        RunnerPersistence.clear()
    }

    @Test
    func endingEarlyKeepsTheExerciseOnTheDoneSets() throws {
        let fx = try Self.makeFixture(sets: [4, 3])
        fx.viewModel.start(routine: fx.routine)
        let sessionId = try #require(fx.viewModel.sessionId)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        fx.viewModel.endSessionEarly()
        let session = try #require(try fx.context.fetch(FetchDescriptor<Session>(predicate: #Predicate { $0.id == sessionId })).first)
        #expect(session.status == .abandoned)
        let results = try Self.results(fx, fx.steps[0])
        #expect(Self.ids(results) == ["bench_press", "bench_press"])
        #expect(Self.titles(results) == ["ベンチプレス", "ベンチプレス"])
        RunnerPersistence.clear()
    }

    @Test
    func resumeKeepsTheFirstSnapshotEvenIfTheStepChanged() throws {
        let fx = try Self.makeFixture(sets: [4])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        fx.viewModel.appDidEnterBackground()
        fx.steps[0].exerciseId = "incline_bench_press"
        fx.steps[0].title = "インクラインベンチ"
        try fx.context.save()

        let resumed = RunnerViewModel(settings: SettingsStore(defaults: fx.defaults))
        resumed.configure(modelContext: fx.context)
        #expect(resumed.currentSetIndex == 2)
        try Self.complete(resumed)
        try Self.complete(resumed)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.map(\.setIndex) == [0, 1, 2, 3])
        #expect(Self.ids(results) == Array(repeating: "bench_press", count: 4))
        #expect(Self.titles(results) == Array(repeating: "ベンチプレス", count: 4))
        RunnerPersistence.clear()
    }

    @Test
    func resumingALegacySessionKeepsItsUnknownExercise() throws {
        let fx = try Self.makeFixture(sets: [4])
        fx.viewModel.start(routine: fx.routine)
        let sessionId = try #require(fx.viewModel.sessionId)
        try Self.complete(fx.viewModel)
        // Stand-in for a V13 result migrated to V14: no exercise snapshot.
        let legacy = try #require(try Self.results(fx, fx.steps[0]).first)
        legacy.exerciseIdAtExecution = nil
        legacy.exerciseTitleAtExecution = nil
        try fx.context.save()
        fx.viewModel.appDidEnterBackground()

        let resumed = RunnerViewModel(settings: SettingsStore(defaults: fx.defaults))
        resumed.configure(modelContext: fx.context)
        #expect(resumed.sessionId == sessionId)
        #expect(resumed.currentSetIndex == 1)
        try Self.complete(resumed)

        let results = try Self.results(fx, fx.steps[0])
        #expect(results.map(\.setIndex) == [0, 1])
        #expect(results.map(\.done) == [true, true])
        // Never filled in from the live step, never mixed.
        #expect(Self.ids(results) == [nil, nil])
        #expect(Self.titles(results) == [nil, nil])
        // The planned-sets snapshot is untouched by the legacy exercise nil.
        #expect(results.map(\.plannedSetsAtExecution) == [4, 4])
        RunnerPersistence.clear()
    }

    @Test
    func changingTheStepAfterTheFirstResultNeverSplitsTheSnapshot() throws {
        let fx = try Self.makeFixture(sets: [3])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        fx.steps[0].exerciseId = "machine_chest_press"
        fx.steps[0].title = "チェストプレス"
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        let results = try Self.results(fx, fx.steps[0])
        #expect(Self.ids(results) == ["bench_press", "bench_press", "bench_press"])
        #expect(Self.titles(results) == ["ベンチプレス", "ベンチプレス", "ベンチプレス"])
        RunnerPersistence.clear()
    }

    @Test
    func overwritingASetViaBackKeepsItsSnapshots() throws {
        let fx = try Self.makeFixture(sets: [3])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        fx.steps[0].exerciseId = "machine_chest_press"
        fx.steps[0].title = "チェストプレス"
        fx.steps[0].sets = 5
        fx.viewModel.handle(action: .back)
        #expect(fx.viewModel.currentSetIndex == 0)
        fx.viewModel.adjustCurrentReps(by: -2)
        try Self.complete(fx.viewModel)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.count == 1)
        #expect(results.first?.actualReps == 8)
        #expect(Self.ids(results) == ["bench_press"])
        #expect(Self.titles(results) == ["ベンチプレス"])
        #expect(results.first?.plannedSetsAtExecution == 3)
        RunnerPersistence.clear()
    }

    @Test
    func duplicatedStepsKeepTheirOwnSnapshots() throws {
        let fx = try Self.makeFixture(sets: [2, 2])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        // Only the second step changes before it starts.
        fx.steps[1].exerciseId = "incline_bench_press"
        fx.steps[1].title = "インクラインベンチ"
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        #expect(Self.ids(try Self.results(fx, fx.steps[0])) == ["bench_press", "bench_press"])
        #expect(Self.ids(try Self.results(fx, fx.steps[1])) == ["incline_bench_press", "incline_bench_press"])
        #expect(Self.titles(try Self.results(fx, fx.steps[1])) == ["インクラインベンチ", "インクラインベンチ"])
        RunnerPersistence.clear()
    }

    @Test
    func aReplacedUnstartedStepSnapshotsTheReplacement() throws {
        let fx = try Self.makeFixture(sets: [3, 3])
        fx.viewModel.start(routine: fx.routine)
        #expect(fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        #expect(fx.viewModel.replaceExercise(fx.steps[1], with: Self.chestPress))
        try Self.complete(fx.viewModel)
        let results = try Self.results(fx, fx.steps[0])
        #expect(Self.ids(results) == ["machine_chest_press"])
        #expect(Self.titles(results) == ["チェストプレス"])
        #expect(results.map(\.plannedSetsAtExecution) == [3])
        RunnerPersistence.clear()
    }

    @Test
    func aStepWithARecordedSetCannotBeReplacedMidSet() throws {
        let fx = try Self.makeFixture(sets: [3, 3], restSeconds: 60)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.phase == .rest)
        #expect(!fx.viewModel.canReplaceCurrentExercise)
        #expect(!fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        fx.viewModel.handle(action: .skip)
        #expect(fx.viewModel.currentStepIndex == 1)
        // A step already behind the cursor is never rewritten.
        #expect(!fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        #expect(fx.steps[0].exerciseId == "bench_press")
        #expect(Self.ids(try Self.results(fx, fx.steps[0])) == ["bench_press"])
        RunnerPersistence.clear()
    }

    @Test
    func editingTheRoutineAfterTheSessionLeavesTheSnapshot() throws {
        let fx = try Self.makeFixture(sets: [2])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.phase == .done)
        fx.steps[0].exerciseId = "machine_chest_press"
        fx.steps[0].title = "チェストプレス"
        try fx.context.save()
        let results = try Self.results(fx, fx.steps[0])
        #expect(Self.ids(results) == ["bench_press", "bench_press"])
        #expect(Self.titles(results) == ["ベンチプレス", "ベンチプレス"])
        RunnerPersistence.clear()
    }

    @Test
    func aStepWithoutAnExerciseIdStillSnapshotsItsTitle() throws {
        let fx = try Self.makeFixture(sets: [1], exerciseIds: [nil])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        let results = try Self.results(fx, fx.steps[0])
        #expect(Self.ids(results) == [nil])
        #expect(Self.titles(results) == ["ベンチプレス"])
        RunnerPersistence.clear()
    }

    @Test
    func guestAdoptionKeepsTheExercise() throws {
        let fx = try Self.makeFixture(sets: [2])
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        try fx.context.save()
        let account = UUID()
        let summary = try AccountScopedSyncStore().adoptGuestWorkoutData(for: account, in: fx.context)
        #expect(summary.adoptedStepResults == 2)
        let results = try Self.results(fx, fx.steps[0])
        #expect(results.map(\.ownerAccountID) == [account, account])
        #expect(Self.ids(results) == ["bench_press", "bench_press"])
        #expect(Self.titles(results) == ["ベンチプレス", "ベンチプレス"])
        #expect(results.map(\.plannedSetsAtExecution) == [2, 2])
        RunnerPersistence.clear()
    }
}

/// Exercise replacement is refused for any step that already has a result in
/// the current session — Back to set 0 does not make a started step unstarted.
@MainActor
struct RunnerReplacementGuardTests {

    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let steps: [Step]
        let context: ModelContext
    }

    private static func makeFixture(sets: Int = 3, restSeconds: Int = 0) throws -> Fixture {
        RunnerPersistence.clear()
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let routine = Routine(name: "Guard")
        context.insert(routine)
        let steps = (0..<3).map { index in
            Step(routineId: routine.id, order: index, title: "ベンチプレス", sets: sets, repsTarget: 10, restSeconds: restSeconds, exerciseId: "bench_press")
        }
        steps.forEach(context.insert)
        try context.save()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.replace.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let viewModel = RunnerViewModel(settings: settings)
        viewModel.configure(modelContext: context)
        return Fixture(viewModel: viewModel, routine: routine, steps: steps, context: context)
    }

    private static func complete(_ vm: RunnerViewModel) throws {
        vm.handle(action: .complete, context: try #require(vm.completeContext))
    }

    private static let chestPress = GeneratedExercise(machineId: "chest_press", exerciseName: "チェストプレス", sets: 3, reps: 10, restSeconds: 0, cue: "", exerciseId: "machine_chest_press")

    private static func expectUnchanged(_ step: Step) {
        #expect(step.exerciseId == "bench_press")
        #expect(step.title == "ベンチプレス")
    }

    @Test
    func aFreshCurrentStepCanBeReplaced() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        #expect(fx.viewModel.canReplaceCurrentExercise)
        #expect(fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        #expect(fx.steps[0].exerciseId == "machine_chest_press")
        RunnerPersistence.clear()
    }

    @Test
    func aCompletedSetBlocksReplacement() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.currentSetIndex == 1)
        #expect(!fx.viewModel.canReplaceCurrentExercise)
        #expect(!fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        Self.expectUnchanged(fx.steps[0])
        RunnerPersistence.clear()
    }

    @Test
    func backToSetZeroAfterACompleteStillBlocksReplacement() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        fx.viewModel.handle(action: .back)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.phase == .exercise)
        #expect(!fx.viewModel.canReplaceCurrentExercise)
        #expect(!fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        Self.expectUnchanged(fx.steps[0])
        RunnerPersistence.clear()
    }

    @Test
    func backToSetZeroAfterASkipStillBlocksReplacement() throws {
        // Skip jumps to the next step; Back lands on the skipped step's last
        // set, which is set 0 for a one-set step.
        let fx = try Self.makeFixture(sets: 1)
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.handle(action: .skip)
        #expect(fx.viewModel.currentStepIndex == 1)
        let stepId = fx.steps[0].id
        let results = try fx.context.fetch(FetchDescriptor<StepResult>(predicate: #Predicate { $0.stepId == stepId }))
        #expect(results.map(\.done) == [false])
        fx.viewModel.handle(action: .back)
        #expect(fx.viewModel.currentStepIndex == 0)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.viewModel.phase == .exercise)
        #expect(!fx.viewModel.canReplaceCurrentExercise)
        #expect(!fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        Self.expectUnchanged(fx.steps[0])
        RunnerPersistence.clear()
    }

    @Test
    func anUnstartedLaterStepCanBeReplaced() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.canReplaceNextExercise)
        #expect(fx.viewModel.replaceExercise(fx.steps[1], with: Self.chestPress))
        #expect(fx.viewModel.replaceExercise(fx.steps[2], with: Self.chestPress))
        #expect(fx.steps[1].exerciseId == "machine_chest_press")
        RunnerPersistence.clear()
    }

    @Test
    func aLaterStepWithAResultInThisSessionIsRefused() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        let sessionId = try #require(fx.viewModel.sessionId)
        fx.context.insert(StepResult(sessionId: sessionId, stepId: fx.steps[1].id, setIndex: 0, done: true, actualReps: 10))
        try fx.context.save()
        #expect(!fx.viewModel.canReplaceNextExercise)
        #expect(!fx.viewModel.replaceExercise(fx.steps[1], with: Self.chestPress))
        Self.expectUnchanged(fx.steps[1])
        // Its untouched sibling is still replaceable.
        #expect(fx.viewModel.replaceExercise(fx.steps[2], with: Self.chestPress))
        RunnerPersistence.clear()
    }

    @Test
    func restingBlocksReplacingTheCurrentStep() throws {
        let fx = try Self.makeFixture(restSeconds: 60)
        fx.viewModel.start(routine: fx.routine)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.phase == .rest)
        #expect(!fx.viewModel.canReplaceCurrentExercise)
        #expect(!fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        Self.expectUnchanged(fx.steps[0])
        RunnerPersistence.clear()
    }

    @Test
    func anotherSessionsResultsNeverBlockReplacement() throws {
        let fx = try Self.makeFixture()
        let past = Session(routineId: fx.routine.id, dayDate: Date().addingTimeInterval(-86_400))
        past.status = .completed
        fx.context.insert(past)
        for step in fx.steps.prefix(2) {
            fx.context.insert(StepResult(sessionId: past.id, stepId: step.id, setIndex: 0, done: true, actualReps: 10))
        }
        try fx.context.save()
        fx.viewModel.start(routine: fx.routine)
        #expect(fx.viewModel.sessionId != past.id)
        #expect(fx.viewModel.canReplaceCurrentExercise)
        #expect(fx.viewModel.canReplaceNextExercise)
        #expect(fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        #expect(fx.viewModel.replaceExercise(fx.steps[1], with: Self.chestPress))
        RunnerPersistence.clear()
    }

    @Test
    func withoutAModelContextOrSessionReplacementIsRefused() throws {
        let fx = try Self.makeFixture()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.replace.\(UUID().uuidString)")!)
        let unconfigured = RunnerViewModel(settings: settings)
        #expect(!unconfigured.canReplaceCurrentExercise)
        #expect(!unconfigured.canReplaceNextExercise)
        #expect(!unconfigured.replaceExercise(fx.steps[0], with: Self.chestPress))
        Self.expectUnchanged(fx.steps[0])
        RunnerPersistence.clear()
    }

    @Test
    func replaceExerciseAfterTheSessionEndedIsRefused() throws {
        let fx = try Self.makeFixture()
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.endSessionEarly()
        try fx.context.save()
        #expect(!fx.viewModel.isRunning)
        #expect(!fx.viewModel.replaceExercise(fx.steps[0], with: Self.chestPress))
        #expect(!fx.viewModel.replaceExercise(fx.steps[1], with: Self.chestPress))
        Self.expectUnchanged(fx.steps[0])
        Self.expectUnchanged(fx.steps[1])
        #expect(!fx.context.hasChanges)
        RunnerPersistence.clear()
    }
}

/// The original replacement bug end to end: a bench session is recorded, the
/// step is replaced in the next workout, and every reader keeps the bench sets
/// on bench — the replacement gets no bench-derived target.
@MainActor
struct RunnerReplacementHistoryTests {

    @Test
    func replacingAStepNeverMovesItsHistoryToTheReplacement() throws {
        RunnerPersistence.clear()
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let routine = Routine(name: "Push")
        context.insert(routine)
        let step = Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 10, restSeconds: 0, exerciseId: "bench_press")
        context.insert(step)
        try context.save()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.replhist.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false

        // Session 1: bench 60 kg × 10 × 3, finished.
        let first = RunnerViewModel(settings: settings)
        first.configure(modelContext: context)
        first.start(routine: routine)
        let firstSession = try #require(first.sessionId)
        for _ in 0..<3 {
            first.setCurrentWeight(60)
            first.handle(action: .complete, context: try #require(first.completeContext))
        }
        #expect(first.phase == .done)
        try context.save()

        // Session 2: the unstarted step is replaced with a chest press.
        let second = RunnerViewModel(settings: settings)
        second.configure(modelContext: context)
        second.start(routine: routine)
        second.refreshExerciseInsight() // the view does this on appear
        #expect(second.previousPerformance?.setReps == [10, 10, 10]) // bench, before the swap
        #expect(second.progression?.kind == .increaseWeight)
        let chest = GeneratedExercise(machineId: "chest_press", exerciseName: "チェストプレス", sets: 3, reps: 10, restSeconds: 0, cue: "", exerciseId: "machine_chest_press")
        #expect(second.replaceExercise(step, with: chest))
        #expect(step.exerciseId == "machine_chest_press")
        // No bench history, and so no bench-derived 62.5 kg target.
        #expect(second.previousPerformance == nil)
        #expect(second.progression?.suggestedWeightKg == nil)
        #expect(second.progression?.isProgression != true)
        second.endSessionEarly()

        let steps = try context.fetch(FetchDescriptor<Step>())
        let sessions = try context.fetch(FetchDescriptor<Session>())
        let results = try context.fetch(FetchDescriptor<StepResult>())
        let bench = PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
                                                    steps: steps, sessions: sessions, results: results)
        #expect(bench?.setReps == [10, 10, 10])
        #expect(bench?.sets.map(\.weightKg) == [60, 60, 60])
        #expect(PreviousPerformanceQuery.latest(exerciseId: "machine_chest_press", excludingSessionId: nil, expectedSets: 3,
                                                steps: steps, sessions: sessions, results: results) == nil)
        #expect(WorkoutProgressQuery.exerciseInsights(steps: steps, sessions: sessions, results: results).map(\.exerciseId) == ["bench_press"])
        let firstResults = results.filter { $0.sessionId == firstSession }
        #expect(SessionHistoryPresentation.groupedResults(results: firstResults, steps: steps).map(\.title) == ["ベンチプレス"])
        RunnerPersistence.clear()
    }
}

/// 案F through the Runner: last time's planned-sets snapshot decides the
/// suggestion after the routine's set count changed.
@MainActor
struct RunnerPlannedSetsProgressionTests {

    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let step: Step
        let context: ModelContext
    }

    private static func makeFixture(sets: Int) throws -> Fixture {
        RunnerPersistence.clear()
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let routine = Routine(name: "PlannedSets")
        context.insert(routine)
        let step = Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: sets, repsTarget: 10, restSeconds: 0, exerciseId: "bench_press")
        context.insert(step)
        try context.save()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.pprog.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let viewModel = RunnerViewModel(settings: settings)
        viewModel.configure(modelContext: context, scope: .guest)
        return Fixture(viewModel: viewModel, routine: routine, step: step, context: context)
    }

    private static func seed(_ fx: Fixture, reps: [Int], planned: Int?) throws {
        let past = Session(routineId: fx.routine.id, dayDate: .now, startedAt: Date().addingTimeInterval(-86_400), status: .completed)
        fx.context.insert(past)
        for (index, r) in reps.enumerated() {
            fx.context.insert(StepResult(sessionId: past.id, stepId: fx.step.id, setIndex: index, done: true, actualReps: r, weightKg: 60, plannedSetsAtExecution: planned))
        }
        try fx.context.save()
    }

    private static func run(_ fx: Fixture) {
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.refreshExerciseInsight()
    }

    @Test
    func fourPlannedToThreeSuggestsHeavier() throws {
        let fx = try Self.makeFixture(sets: 3)
        try Self.seed(fx, reps: [10, 10, 10, 10], planned: 4)
        Self.run(fx)
        #expect(fx.viewModel.previousPerformance?.plannedSetCount == 4)
        #expect(fx.viewModel.progression?.kind == .increaseWeight)
        fx.viewModel.applyProgressionSuggestion()
        #expect(fx.viewModel.currentWeightKg == 62.5)
        #expect(fx.viewModel.currentReps == 10)
        #expect(fx.step.sets == 3)
        RunnerPersistence.clear()
    }

    @Test
    func threePlannedToFourHoldsTheWeight() throws {
        let fx = try Self.makeFixture(sets: 4)
        try Self.seed(fx, reps: [10, 10, 10], planned: 3)
        Self.run(fx)
        #expect(fx.viewModel.progression?.kind == .holdWeight)
        #expect(fx.viewModel.progression?.suggestedWeightKg == 60)
        fx.viewModel.applyProgressionSuggestion()
        #expect(fx.viewModel.currentWeightKg == 60)
        RunnerPersistence.clear()
    }

    @Test
    func legacyHistoryKeepsTheOldBehavior() throws {
        let fx = try Self.makeFixture(sets: 3)
        try Self.seed(fx, reps: [10, 10, 10, 10], planned: nil)
        Self.run(fx)
        #expect(fx.viewModel.previousPerformance?.plannedSetCount == nil)
        #expect(fx.viewModel.progression?.kind == .holdReps)
        #expect(fx.viewModel.progression?.suggestedWeightKg == nil)
        RunnerPersistence.clear()

        let same = try Self.makeFixture(sets: 3)
        try Self.seed(same, reps: [10, 10, 10], planned: nil)
        Self.run(same)
        #expect(same.viewModel.progression?.kind == .increaseWeight)
        RunnerPersistence.clear()
    }

    @Test
    func partialSnapshotNeverProgresses() throws {
        let fx = try Self.makeFixture(sets: 2)
        try Self.seed(fx, reps: [10, 10], planned: 4)
        Self.run(fx)
        #expect(fx.viewModel.progression?.kind == .holdWeight)
        #expect(fx.viewModel.progression?.suggestedWeightKg == 60)
        RunnerPersistence.clear()
    }
}

// MARK: - Runner drop sets

@MainActor
struct RunnerDropSetTests {

    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let steps: [Step]
        let context: ModelContext
        let clock: TestClock
        let scope: WorkoutDataScope
    }

    /// Each test has its own account slot, so saved Runner state never
    /// crosses tests.
    private static func makeFixture(sets: [Int] = [3, 1], restSeconds: Int = 90) throws -> Fixture {
        let scope = WorkoutDataScope.account(UUID())
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let routine = Routine(name: "Drops")
        context.insert(routine)
        var steps: [Step] = []
        for (index, count) in sets.enumerated() {
            let step = Step(routineId: routine.id, order: index, title: "Step \(index)", sets: count, repsTarget: 10,
                            restSeconds: restSeconds, exerciseId: "bench_press")
            context.insert(step)
            steps.append(step)
        }
        try context.save()
        let clock = TestClock()
        let viewModel = Self.runner(context: context, clock: clock, scope: scope)
        return Fixture(viewModel: viewModel, routine: routine, steps: steps, context: context, clock: clock, scope: scope)
    }

    private static func runner(context: ModelContext, clock: TestClock, scope: WorkoutDataScope) -> RunnerViewModel {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.runner.drop.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let viewModel = RunnerViewModel(settings: settings, now: { clock.now }, lifecycle: NotificationCenter(), initiallyActive: true)
        viewModel.configure(modelContext: context, scope: scope)
        return viewModel
    }

    private static func relaunch(_ fx: Fixture) -> RunnerViewModel {
        fx.viewModel.appDidEnterBackground()
        return runner(context: fx.context, clock: fx.clock, scope: fx.scope)
    }

    private static func complete(_ vm: RunnerViewModel) throws {
        vm.handle(action: .complete, context: try #require(vm.completeContext))
    }

    private static func results(_ fx: Fixture, step: Int = 0) throws -> [StepResult] {
        let stepId = fx.steps[step].id
        return try fx.context.fetch(FetchDescriptor<StepResult>()).filter { $0.stepId == stepId }.sorted { $0.setIndex < $1.setIndex }
    }

    private static func drops(_ fx: Fixture, step: Int = 0) throws -> [StepResult] {
        try results(fx, step: step).filter { $0.setType == .drop }
    }

    private static func finish(_ fx: Fixture) {
        RunnerPersistence.clear(scope: fx.scope)
    }

    // MARK: Adding and the planned sets

    @Test func dropsAddedBeforeTheSetFollowItWithoutARestAndLeaveThePlanAlone() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.setCurrentWeight(100)
        vm.addDrop()
        vm.addDrop()
        #expect(vm.queuedDropCount == 2 && vm.drop == nil)
        try Self.complete(vm)
        #expect(vm.phase == .exercise && vm.restDeadline == nil, "a rest started with drops left")
        #expect(vm.drop?.number == 1 && vm.drop?.setNumber == 1 && vm.queuedDropCount == 1)
        #expect(vm.currentSetIndex == 0)
        #expect(vm.currentWeightKg == 100)                 // starts from the set above
        vm.setCurrentWeight(80)
        vm.adjustCurrentReps(by: -4)
        try Self.complete(vm)
        #expect(vm.phase == .exercise && vm.drop?.number == 2)
        vm.setCurrentWeight(60)
        try Self.complete(vm)
        #expect(vm.phase == .rest && vm.drop == nil, "no rest after the last drop")

        let rs = try Self.results(fx)
        #expect(rs.map(\.setIndex) == [0, 3, 4])            // after the planned range
        #expect(rs[1].dropParentResultId == rs[0].id && rs[2].dropParentResultId == rs[0].id)
        #expect(rs[1].weightKg == 80 && rs[1].actualReps == 6 && rs[2].weightKg == 60)
        #expect(fx.steps[0].sets == 3 && rs.allSatisfy { $0.plannedSetsAtExecution == 3 })

        try Self.complete(vm)                               // end the rest
        #expect(vm.phase == .exercise && vm.currentSetIndex == 1 && vm.drop == nil)
    }

    @Test func eachSetsDropsAreStoredAfterEverythingAndNeverReuseALiveIndex() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)                               // set 1
        try Self.complete(vm)                               // its drop -> rest
        try Self.complete(vm)                               // end rest
        vm.addDrop()
        try Self.complete(vm)                               // set 2
        try Self.complete(vm)                               // its drop
        let rs = try Self.results(fx)
        #expect(rs.map(\.setIndex) == [0, 1, 3, 4])
        let set1 = rs.first { $0.setIndex == 0 }!, set2 = rs.first { $0.setIndex == 1 }!
        #expect(rs.first { $0.setIndex == 3 }?.dropParentResultId == set1.id)
        #expect(rs.first { $0.setIndex == 4 }?.dropParentResultId == set2.id)
        #expect(Set(rs.map(\.setIndex)).count == rs.count)
    }

    // MARK: Rest

    @Test func aDropAddedDuringTheRestEndsItAndRemovingItBringsTheSameDeadlineBackUnderANewIdentity() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        let rest = try #require(vm.liveActivityRest)
        fx.clock.now = fx.clock.now.addingTimeInterval(20)
        vm.addDrop()
        #expect(vm.phase == .exercise && vm.restDeadline == nil && vm.drop?.number == 1)
        #expect(!vm.performLiveActivityCommand(.end, sessionId: rest.sessionId, restId: rest.restId))
        vm.removeDrop()
        let back = try #require(vm.liveActivityRest)
        #expect(vm.phase == .rest && back.deadline == rest.deadline && back.startedAt == rest.startedAt)
        #expect(back.restId != rest.restId)
        #expect(!vm.performLiveActivityCommand(.adjust(seconds: 15), sessionId: rest.sessionId, restId: rest.restId))
        #expect(vm.performLiveActivityCommand(.adjust(seconds: 15), sessionId: back.sessionId, restId: back.restId))
        #expect(vm.restDeadline == rest.deadline.addingTimeInterval(15))
        #expect(try Self.drops(fx).isEmpty)
    }

    @Test func removingTheDropAfterTheRestRanOutMovesOnWithoutARest() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        vm.addDrop()
        fx.clock.now = fx.clock.now.addingTimeInterval(200)
        vm.removeDrop()
        #expect(vm.phase == .exercise && vm.restDeadline == nil && vm.currentSetIndex == 1)
    }

    @Test func completingADropAddedDuringTheRestStartsOneFreshRest() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        let first = try #require(vm.liveActivityRest)
        fx.clock.now = fx.clock.now.addingTimeInterval(30)
        vm.addDrop()
        try Self.complete(vm)
        let rest = try #require(vm.liveActivityRest)
        #expect(rest.restId != first.restId && rest.deadline == fx.clock.now.addingTimeInterval(90))
        #expect(try Self.drops(fx).count == 1)
    }

    @Test func aSkippedDropEndsTheGroupWithItsRestWhenTheSetWasDone() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)
        vm.handle(action: .skip)
        #expect(vm.phase == .rest)
        let d = try #require(try Self.drops(fx).first)
        let parentId = try Self.results(fx).first?.id
        #expect(!d.done && d.actualReps == nil && d.weightKg == nil)
        #expect(d.dropParentResultId == parentId)
    }

    @Test func removingAQueuedDropBeforeTheSetLeavesAnOrdinarySet() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        vm.removeDrop()
        #expect(vm.queuedDropCount == 0 && !vm.canRemoveDrop)
        try Self.complete(vm)
        #expect(vm.phase == .rest && vm.drop == nil)
    }

    @Test func removingTheOpenDropAfterTheSetStartsTheSetsRestOnce() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)
        vm.removeDrop()
        #expect(vm.phase == .rest && vm.restDeadline == fx.clock.now.addingTimeInterval(90))
        #expect(try Self.drops(fx).isEmpty)
    }

    @Test func removingOneOfSeveralDropsKeepsTheGroupOpen() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        vm.addDrop()                                        // ends the rest, D1 open
        vm.addDrop()                                        // D2 queued
        vm.removeDrop()                                     // removes the queued one
        #expect(vm.phase == .exercise && vm.drop?.number == 1)
        vm.addDrop()
        vm.removeDrop()
        vm.removeDrop()                                     // the last open one
        #expect(vm.phase == .rest)
    }

    // MARK: Last set, last exercise, ending

    @Test func theLastSetsDropThenItsRestFinishesTheWorkoutWithDropsCounted() throws {
        let fx = try Self.makeFixture(sets: [1], restSeconds: 60)
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.setCurrentWeight(100)
        vm.addDrop()
        try Self.complete(vm)                               // 100 x 10
        vm.setCurrentWeight(50)
        try Self.complete(vm)                               // 50 x 10
        #expect(vm.phase == .rest)
        try Self.complete(vm)
        let summary = try #require(vm.completion)
        #expect(summary.completedSetCount == 2 && summary.totalReps == 20 && summary.totalVolumeKg == 1500)
        let rs = try Self.results(fx)
        #expect(WorkingSetSelection.performedWorkingSets(rs).map(\.weightKg) == [100])
    }

    @Test func endingTheWorkoutDuringADropKeepsWhatWasRecorded() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        vm.addDrop()
        try Self.complete(vm)
        try Self.complete(vm)                               // D1 recorded, D2 open
        vm.endSessionEarly()
        #expect(vm.phase == .done && vm.drop == nil && vm.queuedDropCount == 0)
        #expect(try Self.drops(fx).count == 1)
        #expect(RunnerPersistence.load(scope: fx.scope) == nil)
    }

    @Test func goingBackIsRefusedOnADrop() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)
        vm.handle(action: .back)
        #expect(vm.drop != nil && vm.currentSetIndex == 0)
    }

    // MARK: Writes that fail, repeat or come late

    private struct SaveFailed: Error {}

    @Test func aDropThatIsNotSavedStaysOnScreenAndIsWrittenOnceOnRetry() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)
        let entry = try #require(vm.drop)
        vm.saveContext = { _ in throw SaveFailed() }
        try Self.complete(vm)
        #expect(vm.drop == entry && vm.phase == .exercise)
        #expect(try Self.drops(fx).isEmpty)
        vm.saveContext = { try $0.save() }
        try Self.complete(vm)
        #expect(try Self.drops(fx).map(\.id) == [entry.resultId])
        #expect(vm.phase == .rest)
    }

    @Test func aSetThatIsNotSavedDoesNotOpenItsDrop() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        vm.saveContext = { _ in throw SaveFailed() }
        try Self.complete(vm)
        #expect(vm.drop == nil && vm.queuedDropCount == 1 && vm.phase == .exercise && vm.currentSetIndex == 0)
        vm.saveContext = { try $0.save() }
        try Self.complete(vm)                               // the same set again: overwritten, not doubled
        #expect(vm.drop != nil)
        #expect(try Self.results(fx).filter { $0.setIndex == 0 }.count == 1)
    }

    @Test func aRepeatedCompleteWritesTheDropOnce() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        vm.addDrop()
        try Self.complete(vm)
        let context = try #require(vm.completeContext)
        vm.handle(action: .complete, context: context)
        vm.handle(action: .complete, context: context)      // stale: refused
        #expect(try Self.drops(fx).count == 1 && vm.drop?.number == 2)
    }

    @Test func aSetsCompleteContextCannotCompleteItsDrop() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        let setContext = try #require(vm.completeContext)
        vm.handle(action: .complete, context: setContext)
        vm.handle(action: .complete, context: setContext)
        #expect(try Self.drops(fx).isEmpty && vm.drop != nil)
    }

    @Test func aRelaunchAfterTheDropWasWrittenButBeforeTheStateCaughtUpDoesNotWriteItAgain() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)
        let entry = try #require(vm.drop)
        let before = try #require(RunnerPersistence.load(scope: fx.scope))
        #expect(before.currentDropResultId == entry.resultId)
        try Self.complete(vm)                               // written and saved
        RunnerPersistence.save(before, scope: fx.scope)     // the state write never landed
        let resumed = Self.runner(context: fx.context, clock: fx.clock, scope: fx.scope)
        #expect(try Self.drops(fx).map(\.id) == [entry.resultId])
        #expect(resumed.drop == nil && resumed.phase == .rest)
    }

    @Test func aRelaunchBeforeTheDropWasWrittenBringsTheSameDropBack() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.setCurrentWeight(100)
        vm.addDrop()
        try Self.complete(vm)
        vm.setCurrentWeight(70)
        let entry = try #require(vm.drop)
        let resumed = Self.relaunch(fx)
        #expect(resumed.drop == entry && resumed.currentWeightKg == 70 && resumed.phase == .exercise)
        try Self.complete(resumed)
        #expect(try Self.drops(fx).map(\.id) == [entry.resultId])
        #expect(try Self.drops(fx).first?.weightKg == 70)
    }

    @Test func aRelaunchBetweenDropsResumesOnTheNextOne() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        vm.addDrop()
        try Self.complete(vm)
        try Self.complete(vm)
        let resumed = Self.relaunch(fx)
        #expect(resumed.drop?.number == 2 && resumed.queuedDropCount == 0)
        try Self.complete(resumed)
        let count = try Self.drops(fx).count
        #expect(resumed.phase == .rest && count == 2)
    }

    @Test func aRelaunchWithDropsQueuedBeforeTheSetKeepsThem() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        fx.viewModel.start(routine: fx.routine)
        fx.viewModel.addDrop()
        let resumed = Self.relaunch(fx)
        #expect(resumed.queuedDropCount == 1 && resumed.drop == nil)
    }

    @Test func aRelaunchDuringAHeldRestStillBringsItsDeadlineBack() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        let deadline = try #require(vm.restDeadline)
        vm.addDrop()
        let resumed = Self.relaunch(fx)
        #expect(resumed.phase == .exercise && resumed.restDeadline == nil && resumed.drop != nil)
        resumed.removeDrop()
        #expect(resumed.phase == .rest && resumed.restDeadline == deadline)
    }

    @Test func aRelaunchAfterTheLastDropOfTheLastSetFinishesNormally() throws {
        let fx = try Self.makeFixture(sets: [1], restSeconds: 0)
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)
        let before = try #require(RunnerPersistence.load(scope: fx.scope))
        try Self.complete(vm)                               // zero rest: workout complete
        #expect(vm.completion != nil)
        RunnerPersistence.save(before, scope: fx.scope)     // as if the clear never landed
        let resumed = Self.runner(context: fx.context, clock: fx.clock, scope: fx.scope)
        #expect(!resumed.isRunning)                         // the session is finished; nothing resumes
        #expect(try Self.drops(fx).count == 1)
    }

    @Test func halfADropOrAMissingSetIsNotRestoredAsADrop() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)
        var state = try #require(RunnerPersistence.load(scope: fx.scope))
        state.currentDropResultId = nil
        RunnerPersistence.save(state, scope: fx.scope)
        var resumed = Self.runner(context: fx.context, clock: fx.clock, scope: fx.scope)
        #expect(resumed.drop == nil && resumed.isRunning)

        state.currentDropResultId = UUID()
        state.currentDropParentResultId = UUID()            // no such set
        RunnerPersistence.save(state, scope: fx.scope)
        resumed = Self.runner(context: fx.context, clock: fx.clock, scope: fx.scope)
        #expect(resumed.drop == nil && resumed.queuedDropCount == 0)
        #expect(try Self.drops(fx).isEmpty)
    }

    @Test func stateSavedBeforeDropsExistedStillDecodes() throws {
        let json = #"{"sessionId":"\#(UUID().uuidString)","routineId":"\#(UUID().uuidString)","phase":"exercise","stepIndex":0,"setIndex":1,"lastUpdatedAt":0}"#
        let state = try JSONDecoder().decode(RunnerPersistentState.self, from: Data(json.utf8))
        #expect(state.currentDropParentResultId == nil && state.currentDropResultId == nil && state.queuedDropCount == nil)
    }

    // MARK: Scope

    @Test func anotherAccountsScopeLetsGoOfTheDropAndTheOwnerGetsItBack() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)
        let entry = try #require(vm.drop)
        vm.applyScope(.account(UUID()))
        #expect(vm.drop == nil && !vm.isRunning && !vm.canAddDrop)
        vm.applyScope(fx.scope)
        #expect(vm.drop == entry)
        try Self.complete(vm)
        #expect(try Self.drops(fx).count == 1)
    }

    // MARK: Writer

    @Test func theWriterIsInsertOnlyAndChecksTheParent() throws {
        let fx = try Self.makeFixture()
        defer { Self.finish(fx) }
        let owner = fx.scope.creationOwnerAccountID
        let session = UUID(), step = fx.steps[0]
        let parent = StepResult(sessionId: session, stepId: step.id, setIndex: 0, done: true, actualReps: 8, ownerAccountID: owner)
        let warmup = StepResult(sessionId: session, stepId: step.id, setIndex: 1, done: true, actualReps: 8, ownerAccountID: owner, setTypeRaw: "warmup")
        fx.context.insert(parent)
        fx.context.insert(warmup)
        func insert(id: UUID = UUID(), parent: UUID, owner: UUID? = owner, session: UUID = session) -> StepResultWriter.DropInsert {
            StepResultWriter.insertDrop(in: fx.context, id: id, sessionId: session, ownerAccountID: owner, step: step,
                                        parentResultId: parent, done: true, actualReps: 6, weightKg: 40)
        }
        if case .refused = insert(parent: warmup.id) {} else { Issue.record("a warm-up became a parent") }
        if case .refused = insert(parent: UUID()) {} else { Issue.record("a missing parent was accepted") }
        if case .refused = insert(parent: parent.id, owner: UUID()) {} else { Issue.record("another owner was accepted") }
        if case .refused = insert(parent: parent.id, session: UUID()) {} else { Issue.record("another session was accepted") }
        if case .refused = insert(id: warmup.id, parent: parent.id) {} else { Issue.record("an existing other result was overwritten") }

        let id = UUID()
        guard case let .inserted(first) = insert(id: id, parent: parent.id) else { Issue.record("not inserted"); return }
        #expect(first.setIndex == 3)                        // past the planned range (3 sets)
        guard case let .alreadyRecorded(again) = insert(id: id, parent: parent.id) else { Issue.record("written twice"); return }
        #expect(again.id == id)
        guard case let .inserted(second) = insert(parent: parent.id) else { Issue.record("second not inserted"); return }
        #expect(second.setIndex == 4)
        // After the last drop is deleted (History), its index may be taken
        // again — by a new id; the old id's operation never lands on it.
        fx.context.delete(second)
        guard case let .inserted(third) = insert(parent: parent.id) else { Issue.record("third not inserted"); return }
        #expect(third.setIndex == 4 && third.id != second.id)
        if case .refused = insert(id: third.id, parent: warmup.id) {} else { Issue.record("an id reused for another parent") }
        #expect(warmup.setTypeRaw == "warmup" && warmup.dropParentResultId == nil)
    }

    // MARK: History

    @Test func historyShowsRunnerDropsUnderTheirSetsNumberedFromThem() throws {
        let context = try ModelContext(ModelContainer(for: Schema(versionedSchema: PulseCueSchemaV20.self),
                                                      configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]))
        let session = UUID(), step = UUID()
        func add(_ index: Int, _ raw: String? = nil, parent: StepResult? = nil) -> StepResult {
            let r = StepResult(sessionId: session, stepId: step, setIndex: index, done: true, actualReps: 8,
                               exerciseIdAtExecution: "bench_press", setTypeRaw: raw, dropParentResultId: parent?.id)
            context.insert(r)
            return r
        }
        let s1 = add(0), s2 = add(1), s3 = add(2)
        let a = add(3, "drop", parent: s1), b = add(4, "drop", parent: s2), c = add(5, "drop", parent: s1)
        let stray = add(6, "drop")
        stray.dropParentResultId = UUID()                    // no longer valid
        let all = [s1, s2, s3, a, b, c, stray]
        let group = try #require(SessionHistoryPresentation.groupedResults(results: all, steps: []).first)
        let shown: [UUID] = group.results.map(\.id)
        let expected: [UUID] = [s1.id, a.id, c.id, s2.id, b.id, s3.id, stray.id]
        #expect(shown == expected)
        let labels = SessionHistoryPresentation.setLabels(group)
        let shortTexts: [String] = group.results.map { labels[$0.id]?.shortText ?? "?" }
        #expect(shortTexts == ["1", "D1", "D2", "2", "D1", "3", "D1"])
        #expect(labels[b.id]?.spokenText == "セット 2のドロップ1")
        #expect(labels[stray.id] == .drop(set: 0, number: 1))   // never moved to another set
        #expect(WorkingSetSelection.performedWorkingSets(all).map(\.id) == [s1.id, s2.id, s3.id])
    }
}

// MARK: - Runner supersets (#295)

@MainActor
struct RunnerSupersetTests {

    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let steps: [Step]
        let context: ModelContext
        let clock: TestClock
        let scope: WorkoutDataScope
    }

    /// `spec`: (sets, rest, group index or nil, exerciseId). Steps sharing a
    /// group index share a superset.
    private static func makeFixture(_ spec: [(Int, Int, Int?, String?)]) throws -> Fixture {
        let scope = WorkoutDataScope.account(UUID())
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let routine = Routine(name: "Supersets")
        context.insert(routine)
        let groups = (0..<4).map { _ in UUID() }
        var steps: [Step] = []
        for (index, entry) in spec.enumerated() {
            let step = Step(routineId: routine.id, order: index, title: "Step \(index)", sets: entry.0, repsTarget: 10,
                            restSeconds: entry.1, exerciseId: entry.3, supersetGroupId: entry.2.map { groups[$0] })
            context.insert(step)
            steps.append(step)
        }
        try context.save()
        let clock = TestClock()
        return Fixture(viewModel: runner(context: context, clock: clock, scope: scope), routine: routine, steps: steps,
                       context: context, clock: clock, scope: scope)
    }

    private static func runner(context: ModelContext, clock: TestClock, scope: WorkoutDataScope) -> RunnerViewModel {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.runner.superset.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let viewModel = RunnerViewModel(settings: settings, now: { clock.now }, lifecycle: NotificationCenter(), initiallyActive: true)
        viewModel.configure(modelContext: context, scope: scope)
        return viewModel
    }

    private static func relaunch(_ fx: Fixture) -> RunnerViewModel {
        fx.viewModel.appDidEnterBackground()
        return runner(context: fx.context, clock: fx.clock, scope: fx.scope)
    }

    private static func complete(_ vm: RunnerViewModel) throws {
        vm.handle(action: .complete, context: try #require(vm.completeContext))
    }

    private static func skip(_ vm: RunnerViewModel) throws {
        vm.handle(action: .skip)
    }

    private static func position(_ fx: Fixture, _ vm: RunnerViewModel) -> String {
        guard let step = vm.currentStep, let index = fx.steps.firstIndex(where: { $0.id == step.id }) else { return "-" }
        return "\(["A", "B", "C", "D", "E"][index])\(vm.currentSetIndex + 1)"
    }

    private static func results(_ fx: Fixture) throws -> [StepResult] {
        try fx.context.fetch(FetchDescriptor<StepResult>())
    }

    private static let bench = "bench_press"

    @Test func roundsRunAcrossMembersWithTheGroupRestOnlyAtEachRoundsEnd() throws {
        let fx = try Self.makeFixture([(3, 30, 0, Self.bench), (2, 45, 0, Self.bench), (1, 120, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        var trail: [String] = []
        var rests: [Int] = []
        while vm.phase != .done {
            if vm.phase == .rest {
                rests.append(Int(vm.restDeadline!.timeIntervalSince(fx.clock.now)))
                trail.append("rest")
            } else {
                trail.append(Self.position(fx, vm))
            }
            try Self.complete(vm)
        }
        #expect(trail == ["A1", "B1", "C1", "rest", "A2", "B2", "rest", "A3", "rest"])
        // The group's rest (C's) after every round, even when C has no set in it.
        #expect(rests == [120, 120, 120])
        #expect(fx.steps.map(\.sets) == [3, 2, 1])
        let rs = try Self.results(fx)
        #expect(rs.count == 6 && rs.allSatisfy(\.done))
        let group = fx.steps[0].supersetGroupId
        #expect(rs.allSatisfy { $0.supersetGroupIdAtExecution == group })
        let positions = Dictionary(grouping: rs, by: \.stepId).mapValues { Set($0.compactMap(\.supersetPositionAtExecution)) }
        #expect(positions[fx.steps[0].id] == [0] && positions[fx.steps[1].id] == [1] && positions[fx.steps[2].id] == [2])
    }

    @Test func plainExercisesAroundASupersetKeepTheirOwnRestsAndStayUnstamped() throws {
        let fx = try Self.makeFixture([(2, 60, nil, Self.bench), (1, 10, 0, Self.bench), (1, 90, 0, Self.bench), (1, 75, nil, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        var trail: [String] = []
        while vm.phase != .done {
            trail.append(vm.phase == .rest ? "rest\(Int(vm.restDeadline!.timeIntervalSince(fx.clock.now)))" : Self.position(fx, vm))
            try Self.complete(vm)
        }
        #expect(trail == ["A1", "rest60", "A2", "rest60", "B1", "C1", "rest90", "D1", "rest75"])
        let rs = try Self.results(fx)
        let plain = Set([fx.steps[0].id, fx.steps[3].id])
        #expect(rs.filter { plain.contains($0.stepId) }.allSatisfy { $0.supersetGroupIdAtExecution == nil && $0.supersetPositionAtExecution == nil })
        #expect(rs.filter { !plain.contains($0.stepId) }.allSatisfy { $0.supersetGroupIdAtExecution == fx.steps[1].supersetGroupId })
    }

    @Test func aRoundAllSkippedHasNoRestAndAPartlyDoneRoundRests() throws {
        let fx = try Self.makeFixture([(2, 30, 0, Self.bench), (2, 80, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.skip(vm)                                  // A1
        #expect(Self.position(fx, vm) == "B1" && vm.phase == .exercise)
        try Self.skip(vm)                                  // B1: nothing done this round
        #expect(Self.position(fx, vm) == "A2" && vm.phase == .exercise && vm.restDeadline == nil)
        try Self.complete(vm)                              // A2
        try Self.skip(vm)                                  // B2: A2 was done
        #expect(vm.phase == .rest)
        let rs = try Self.results(fx)
        #expect(rs.count == 4 && rs.filter(\.done).count == 1)
        #expect(fx.steps.map(\.sets) == [2, 2])
    }

    @Test func aDropBelongsToItsSetsRoundAndOnlyTheRoundsEndRests() throws {
        let fx = try Self.makeFixture([(2, 30, 0, Self.bench), (2, 80, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        vm.addDrop()
        try Self.complete(vm)                              // A1
        #expect(vm.drop?.number == 1)
        try Self.complete(vm)                              // A1-D1
        try Self.complete(vm)                              // A1-D2: B1 remains, no rest
        #expect(vm.phase == .exercise && vm.restDeadline == nil && Self.position(fx, vm) == "B1")
        vm.addDrop()
        try Self.complete(vm)                              // B1
        try Self.complete(vm)                              // B1-D1: the round's end
        #expect(vm.phase == .rest && Int(vm.restDeadline!.timeIntervalSince(fx.clock.now)) == 80)
        let rs = try Self.results(fx)
        let drops = rs.filter { $0.setType == .drop }
        #expect(drops.count == 3)
        // A drop carries its working set's place, past the planned range.
        for drop in drops {
            let parent = try #require(rs.first { $0.id == drop.dropParentResultId })
            #expect(drop.supersetGroupIdAtExecution == parent.supersetGroupIdAtExecution && drop.supersetGroupIdAtExecution != nil)
            #expect(drop.supersetPositionAtExecution == parent.supersetPositionAtExecution)
            #expect(drop.setIndex >= 2)
        }
        try Self.complete(vm)                              // end the rest
        #expect(Self.position(fx, vm) == "A2")
    }

    @Test func aRestartMidRoundKeepsTheFrozenGroupsWhateverTheRoutineBecame() throws {
        let fx = try Self.makeFixture([(2, 30, 0, Self.bench), (2, 80, 0, Self.bench), (1, 60, nil, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)                              // A1
        // The routine is edited mid-workout: B leaves the group, A gets 5 sets.
        let group = fx.steps[0].supersetGroupId
        fx.steps[1].supersetGroupId = nil
        fx.steps[0].sets = 5
        fx.steps[1].restSeconds = 5
        try fx.context.save()
        #expect(vm.supersetStatus?.round == 1)
        let resumed = Self.relaunch(fx)
        #expect(Self.position(fx, resumed) == "B1")
        #expect(resumed.supersetStatus?.letter == "A" && resumed.supersetStatus?.rounds == 2)
        try Self.complete(resumed)                         // B1: the frozen rest, 80
        #expect(resumed.phase == .rest && Int(resumed.restDeadline!.timeIntervalSince(fx.clock.now)) == 80)
        try Self.complete(resumed)
        #expect(Self.position(fx, resumed) == "A2")
        try Self.complete(resumed)
        try Self.complete(resumed)                         // B2
        try Self.complete(resumed)                         // rest
        #expect(Self.position(fx, resumed) == "C1", "A's frozen 2 sets, not the edited 5")
        let rs = try Self.results(fx)
        #expect(rs.filter { $0.stepId == fx.steps[1].id }.allSatisfy { $0.supersetGroupIdAtExecution == group && $0.supersetPositionAtExecution == 1 })
    }

    @Test func aRestartDuringADropComesBackToTheDropInItsRound() throws {
        let fx = try Self.makeFixture([(2, 30, 0, Self.bench), (2, 80, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)                              // A1, drop open
        #expect(vm.drop != nil)
        let resumed = Self.relaunch(fx)
        #expect(resumed.drop != nil && Self.position(fx, resumed) == "A1")
        try Self.complete(resumed)                         // the drop
        #expect(resumed.phase == .exercise && Self.position(fx, resumed) == "B1")
        #expect(try Self.results(fx).filter { $0.setType == .drop }.count == 1)
    }

    @Test func aDropWhoseSaveFailsStaysOnScreenAndTheRoundDoesNotMove() throws {
        let fx = try Self.makeFixture([(2, 30, 0, Self.bench), (2, 80, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        vm.addDrop()
        try Self.complete(vm)                              // A1
        struct Failure: Error {}
        vm.saveContext = { _ in throw Failure() }
        try Self.complete(vm)
        #expect(vm.drop != nil && Self.position(fx, vm) == "A1" && vm.phase == .exercise)
        #expect(try Self.results(fx).filter { $0.setType == .drop }.isEmpty)
        vm.saveContext = { try $0.save() }
        try Self.complete(vm)
        #expect(vm.drop == nil && Self.position(fx, vm) == "B1")
        #expect(try Self.results(fx).filter { $0.setType == .drop }.count == 1)
    }

    @Test func aStaleCompleteFromAnEarlierRoundPositionIsRefused() throws {
        let fx = try Self.makeFixture([(2, 30, 0, Self.bench), (2, 80, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        let stale = try #require(vm.completeContext)       // A1
        try Self.complete(vm)
        vm.handle(action: .complete, context: stale)       // a second tap on A1
        #expect(Self.position(fx, vm) == "B1")
        #expect(try Self.results(fx).count == 1)
    }

    @Test func backWalksTheRoundsInRunOrder() throws {
        let fx = try Self.makeFixture([(2, 0, 0, Self.bench), (2, 0, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        try Self.complete(vm)                              // rest 0: straight to A2
        #expect(Self.position(fx, vm) == "A2")
        vm.handle(action: .back)
        #expect(Self.position(fx, vm) == "B1")
        vm.handle(action: .back)
        #expect(Self.position(fx, vm) == "A1")
    }

    @Test func timedAndRepMembersMixAndATimedSetNeedsItsDuration() throws {
        let fx = try Self.makeFixture([(1, 30, 0, "treadmill_warmup"), (1, 50, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        #expect(!vm.currentStepTracksReps)
        #expect(vm.completeContext == nil)                 // no duration yet: nothing to complete
        #expect(Self.position(fx, vm) == "A1")
        vm.setCurrentDuration(DurationEntry(totalSeconds: 120))
        try Self.complete(vm)
        #expect(Self.position(fx, vm) == "B1" && vm.phase == .exercise)
        try Self.complete(vm)
        #expect(vm.phase == .rest)
        let rs = try Self.results(fx)
        #expect(rs.first { $0.stepId == fx.steps[0].id }?.actualDurationSeconds == 120)
    }

    @Test func aWorkoutEndsOnItsLastRoundsRestAsBefore() throws {
        let fx = try Self.makeFixture([(1, 30, 0, Self.bench), (1, 40, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)
        try Self.complete(vm)
        #expect(vm.phase == .rest)
        try Self.complete(vm)
        #expect(vm.phase == .done)
        #expect(vm.completion != nil)
        #expect(RunnerPersistence.load(scope: fx.scope) == nil)
    }

    @Test func savedStateCarriesTheFrozenGroupsAndOlderStateStillDecodes() throws {
        let fx = try Self.makeFixture([(1, 30, 0, Self.bench), (1, 40, 0, Self.bench), (1, 40, nil, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        fx.viewModel.start(routine: fx.routine)
        let saved = try #require(RunnerPersistence.load(scope: fx.scope))
        #expect(saved.supersetMembers?.map(\.stepId) == [fx.steps[0].id, fx.steps[1].id])
        #expect(saved.supersetMembers?.map(\.restSeconds) == [30, 40])
        // State written before supersets: no key at all.
        let old = #"{"sessionId":"\#(UUID().uuidString)","routineId":"\#(UUID().uuidString)","phase":"exercise","stepIndex":0,"setIndex":0,"lastUpdatedAt":0}"#
        let decoded = try JSONDecoder().decode(RunnerPersistentState.self, from: Data(old.utf8))
        #expect(decoded.supersetMembers == nil)
    }

    @Test func aRoutineWithoutSupersetsSavesNoGroupsAndRunsAsBefore() throws {
        let fx = try Self.makeFixture([(2, 30, nil, Self.bench), (1, 40, nil, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        #expect(RunnerPersistence.load(scope: fx.scope)?.supersetMembers == nil)
        #expect(vm.supersetStatus == nil)
        try Self.skip(vm)                                  // skips the rest of A, as before
        #expect(Self.position(fx, vm) == "B1")
    }

    @Test func theSetCountShownAndRecordedIsTheFrozenOneAfterAnEditAndARestart() throws {
        let fx = try Self.makeFixture([(2, 30, 0, Self.bench), (2, 80, 0, Self.bench), (3, 60, nil, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        #expect(vm.currentPlannedSets == 2)
        fx.steps[0].sets = 5                                // edited before the first set is written
        fx.steps[1].sets = 4
        try fx.context.save()
        #expect(vm.currentPlannedSets == 2)
        #expect(vm.nextStep.map(vm.plannedSets(for:)) == 2)
        try Self.complete(vm)                              // A1
        let resumed = Self.relaunch(fx)
        #expect(Self.position(fx, resumed) == "B1" && resumed.currentPlannedSets == 2)
        try Self.complete(resumed)
        let rs = try Self.results(fx)
        #expect(rs.allSatisfy { $0.plannedSetsAtExecution == 2 })
        // A plain exercise still shows the routine's count, as before.
        fx.steps[2].sets = 3
        #expect(resumed.plannedSets(for: fx.steps[2]) == 3)
    }

    @Test func aWarmupExerciseInAGroupRunsPlainAndNothingIsLost() throws {
        let fx = try Self.makeFixture([(1, 30, 0, Self.bench), (1, 40, 0, Self.bench), (1, 50, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        fx.steps[0].isWarmup = true                        // existing data: a warm-up at the group's edge
        try fx.context.save()
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        #expect(vm.supersetStatus == nil)                  // A runs plain…
        #expect(RunnerPersistence.load(scope: fx.scope)?.supersetMembers?.map(\.stepId) == [fx.steps[1].id, fx.steps[2].id])
        try Self.complete(vm)
        #expect(vm.phase == .rest)                         // …with its own rest
        try Self.complete(vm)
        #expect(Self.position(fx, vm) == "B1" && vm.supersetStatus?.memberCount == 2)
        #expect(fx.steps[0].supersetGroupId != nil, "the run does not rewrite the routine")
        try Self.complete(vm)
        #expect(vm.phase == .exercise && Self.position(fx, vm) == "C1")
    }

    @Test func aStepDeletedMidWorkoutLeavesTheRestOfItsGroupSafe() throws {
        let fx = try Self.makeFixture([(2, 30, 0, Self.bench), (2, 40, 0, Self.bench), (2, 80, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        try Self.complete(vm)                              // A1
        fx.context.delete(fx.steps[1])                     // B deleted from the routine
        try fx.context.save()
        let resumed = Self.relaunch(fx)
        var trail: [String] = []
        while resumed.phase != .done && trail.count < 12 {
            trail.append(resumed.phase == .rest ? "rest" : Self.position(fx, resumed))
            try Self.complete(resumed)
        }
        // B's sets are gone with it; A and C keep theirs, each once.
        #expect(trail == ["C1", "rest", "A2", "C2", "rest"])   // A1 was done before the restart
        let rs = try Self.results(fx)
        #expect(rs.count == 4)
        #expect(Set(rs.map { "\($0.stepId)-\($0.setIndex)" }).count == 4)
    }

    @Test func aLoneOrSplitGroupRunsPlain() throws {
        let fx = try Self.makeFixture([(2, 30, 0, Self.bench), (1, 40, nil, Self.bench), (1, 50, 0, Self.bench)])
        defer { RunnerPersistence.clear(scope: fx.scope) }
        let vm = fx.viewModel
        vm.start(routine: fx.routine)
        #expect(vm.supersetStatus == nil)
        #expect(RunnerPersistence.load(scope: fx.scope)?.supersetMembers == nil)
        try Self.complete(vm)
        #expect(vm.phase == .rest)
    }
}

// MARK: - Superset editing (#295)

@MainActor
struct SupersetEditingTests {
    private let routine = UUID()

    private func steps(_ count: Int) -> [Step] {
        (0..<count).map { Step(routineId: routine, order: $0, title: "S\($0)", sets: 3, repsTarget: 10, restSeconds: 60) }
    }

    private func groups(_ steps: [Step]) -> [String] {
        let letters = SupersetEditing.groupLetters(steps)
        return SupersetEditing.sorted(steps).map { $0.supersetGroupId.flatMap { letters[$0] } ?? "-" }
    }

    @Test func linkingMakesGroupsAndJoinsNeighbours() {
        let s = steps(5)
        #expect(SupersetEditing.linkWithNext(s[0], in: s))
        #expect(groups(s) == ["A", "A", "-", "-", "-"])
        SupersetEditing.linkWithNext(s[1], in: s)          // a third member
        #expect(groups(s) == ["A", "A", "A", "-", "-"])
        SupersetEditing.linkWithNext(s[3], in: s)          // a second group
        #expect(groups(s) == ["A", "A", "A", "B", "B"])
        SupersetEditing.linkWithNext(s[2], in: s)          // the two meet: one group
        #expect(groups(s) == ["A", "A", "A", "A", "A"])
        #expect(Set(s.compactMap(\.supersetGroupId)).count == 1)
        #expect(!SupersetEditing.linkWithNext(s[4], in: s), "the last step has nothing after it")
    }

    @Test func ungroupingAndDeletingDownToOneLeavePlainExercises() {
        let s = steps(4)
        SupersetEditing.linkWithNext(s[0], in: s)
        SupersetEditing.linkWithNext(s[2], in: s)
        SupersetEditing.ungroup(s[0].supersetGroupId!, in: s)
        #expect(groups(s) == ["-", "-", "A", "A"])
        // S3 deleted: S2 is alone.
        let remaining = Array(s.prefix(3))
        SupersetEditing.normalize(remaining)
        #expect(remaining[2].supersetGroupId == nil)
        #expect(remaining.map(\.order) == [0, 1, 2])
    }

    @Test func draggingAMemberOutNeverLeavesASplitGroup() {
        let s = steps(4)
        SupersetEditing.linkWithNext(s[0], in: s)
        SupersetEditing.linkWithNext(s[1], in: s)          // A = S0 S1 S2
        // S1 dragged to the end: S0 · S2 · S3 · S1.
        s[2].order = 1; s[3].order = 2; s[1].order = 3
        SupersetEditing.normalize(s)
        #expect(groups(s) == ["A", "A", "-", "-"])         // S0 S2 still a group, S1 left
        #expect(s[1].supersetGroupId == nil)
        // A member dragged between two members of another run is split off safely.
        let t = steps(4)
        SupersetEditing.linkWithNext(t[0], in: t)          // T0 T1
        t[3].supersetGroupId = t[0].supersetGroupId        // invalid: T3 far away
        SupersetEditing.normalize(t)
        #expect(t[3].supersetGroupId == nil)
        #expect(groups(t) == ["A", "A", "-", "-"])
    }

    @Test func aGroupMovesAsOneBlock() {
        let s = steps(4)
        SupersetEditing.linkWithNext(s[1], in: s)          // S1 S2 grouped
        #expect(SupersetEditing.moveBlock(of: s[2], by: -1, in: s))
        #expect(SupersetEditing.sorted(s).map(\.title) == ["S1", "S2", "S0", "S3"])
        #expect(SupersetEditing.moveBlock(of: s[1], by: 1, in: s))
        #expect(SupersetEditing.moveBlock(of: s[1], by: 1, in: s))
        #expect(SupersetEditing.sorted(s).map(\.title) == ["S0", "S3", "S1", "S2"])
        #expect(!SupersetEditing.moveBlock(of: s[2], by: 1, in: s))
        #expect(groups(s) == ["-", "-", "A", "A"])
    }

    @Test func aCopiedRoutineGetsItsOwnGroupIds() {
        let s = steps(4)
        SupersetEditing.linkWithNext(s[0], in: s)
        SupersetEditing.linkWithNext(s[2], in: s)
        let other = UUID()
        let copies = s.map { $0.duplicated(routineId: other, order: $0.order) }
        SupersetEditing.remapGroups(copies)
        #expect(groups(copies) == ["A", "A", "B", "B"])
        #expect(Set(copies.compactMap(\.supersetGroupId)).isDisjoint(with: Set(s.compactMap(\.supersetGroupId))))
        #expect(copies[0].supersetGroupId == copies[1].supersetGroupId)
    }

    @Test func aWarmupExerciseIsNeverGroupedAndLeavesAGroupWhenMarked() {
        let s = steps(4)
        s[1].isWarmup = true
        #expect(!SupersetEditing.canLinkWithNext(s[0], in: s))
        #expect(!SupersetEditing.linkWithNext(s[1], in: s))
        #expect(s.allSatisfy { $0.supersetGroupId == nil })
        s[1].isWarmup = false
        SupersetEditing.linkWithNext(s[0], in: s)
        SupersetEditing.linkWithNext(s[1], in: s)          // S0 S1 S2
        s[2].isWarmup = true                               // the last member becomes a warm-up
        SupersetEditing.normalize(s)
        #expect(groups(s) == ["A", "A", "-", "-"])
        s[0].isWarmup = true                               // now one member is left
        SupersetEditing.normalize(s)
        #expect(s.allSatisfy { $0.supersetGroupId == nil } && s.count == 4)
    }

    @Test func aPlanNeverGroupsAWarmupExercise() {
        let g = UUID(), r = UUID()
        let items = [
            SupersetPlan.Item(stepId: UUID(), routineId: r, order: 0, sets: 1, restSeconds: 10, groupId: g),
            SupersetPlan.Item(stepId: UUID(), routineId: r, order: 1, sets: 1, restSeconds: 20, groupId: g, isWarmup: true),
            SupersetPlan.Item(stepId: UUID(), routineId: r, order: 2, sets: 1, restSeconds: 30, groupId: g),
        ]
        let plan = SupersetPlan(routineId: r, items: items)
        // The warm-up in the middle splits the group: all three run plain, none lost.
        #expect(plan.slots.count == 3 && plan.slots.allSatisfy { $0.groupId == nil })
    }

    @Test func eachMemberKeepsItsOwnPrescription() {
        let s = steps(2)
        s[0].sets = 5; s[1].repsTarget = 15
        SupersetEditing.linkWithNext(s[0], in: s)
        #expect(s.map(\.sets) == [5, 3] && s.map(\.repsTarget) == [10, 15] && s.map(\.restSeconds) == [60, 60])
    }
}
