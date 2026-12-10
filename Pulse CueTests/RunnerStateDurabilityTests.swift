//
//  RunnerStateDurabilityTests.swift
//  Pulse CueTests
//
//  The Runner's state in a versioned file (#293): the move from UserDefaults,
//  what an unreadable or foreign file means, and faults injected between the
//  state and the SwiftData rows it names.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

@MainActor
struct RunnerStateDurabilityTests {
    private struct Fixture {
        let context: ModelContext
        let routine: Routine
        let steps: [Step]
        let clock: TestClock
        let scope: WorkoutDataScope
        let key: String
        let storage: MemoryRestSnapshotStorage
    }

    /// Its own account slot and an in-memory file, so nothing crosses tests.
    private func fixture(sets: [Int] = [2, 1], grouped: Bool = false) throws -> Fixture {
        let scope = WorkoutDataScope.account(UUID())
        let key = try #require(RunnerPersistence.key(for: scope))
        let storage = MemoryRestSnapshotStorage()
        RunnerPersistence.storageOverrides[key] = storage
        let schema = Schema(versionedSchema: PulseCueSchemaV19.self)
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let routine = Routine(name: "Durable")
        context.insert(routine)
        var steps: [Step] = []
        let group = UUID()
        for (index, count) in sets.enumerated() {
            let step = Step(routineId: routine.id, order: index, title: "Step \(index)", sets: count, repsTarget: 10,
                            restSeconds: 90, exerciseId: "bench_press", supersetGroupId: grouped ? group : nil)
            context.insert(step)
            steps.append(step)
        }
        try context.save()
        return Fixture(context: context, routine: routine, steps: steps, clock: TestClock(), scope: scope, key: key, storage: storage)
    }

    private func finish(_ fx: Fixture) {
        UserDefaults.standard.removeObject(forKey: fx.key)
        RunnerPersistence.storageOverrides[fx.key] = nil
    }

    private func runner(_ fx: Fixture) -> RunnerViewModel {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.runner.durable.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let vm = RunnerViewModel(settings: settings, now: { fx.clock.now }, lifecycle: NotificationCenter(), initiallyActive: true)
        vm.configure(modelContext: fx.context, scope: fx.scope)
        return vm
    }

    private func complete(_ vm: RunnerViewModel) throws {
        vm.handle(action: .complete, context: try #require(vm.completeContext))
    }

    private func results(_ fx: Fixture) throws -> [StepResult] {
        try fx.context.fetch(FetchDescriptor<StepResult>())
    }

    private func state(_ fx: Fixture) -> RunnerPersistentState {
        RunnerPersistentState(sessionId: UUID(), routineId: fx.routine.id, phase: .exercise, stepIndex: 0, setIndex: 1,
                              currentReps: 7, currentWeightKg: 60, restDeadline: nil, lastUpdatedAt: Date())
    }

    private func legacy(_ state: RunnerPersistentState, _ fx: Fixture) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(state), forKey: fx.key)
    }

    // MARK: The file

    @Test func aSaveIsAVersionedSnapshotAndLoadsBack() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let saved = state(fx)
        #expect(RunnerPersistence.save(saved, scope: fx.scope))
        let data = try #require(fx.storage.data)
        let snapshot = try JSONDecoder().decode(RunnerStateSnapshot.self, from: data)
        #expect(snapshot.version == RunnerStateSnapshot.currentVersion)
        let loaded = try #require(RunnerPersistence.load(scope: fx.scope))
        #expect(loaded.sessionId == saved.sessionId && loaded.setIndex == 1 && loaded.currentWeightKg == 60)
        #expect(UserDefaults.standard.object(forKey: fx.key) == nil)
    }

    @Test func aFailedWriteIsReportedNotTakenForASave() throws {
        let fx = try fixture()
        defer { finish(fx) }
        fx.storage.failWrites = true
        #expect(!RunnerPersistence.save(state(fx), scope: fx.scope))
        #expect(RunnerPersistence.load(scope: fx.scope) == nil)
    }

    @Test func theRealFileIsWrittenAtomicallyAndCleared() throws {
        let scope = WorkoutDataScope.account(UUID())
        defer { RunnerPersistence.clear(scope: scope) }
        let fx = try fixture()
        defer { finish(fx) }
        #expect(RunnerPersistence.save(state(fx), scope: scope))
        #expect(RunnerPersistence.hasState(scope: scope))
        #expect(RunnerPersistence.load(scope: scope)?.setIndex == 1)
        RunnerPersistence.clear(scope: scope)
        #expect(!RunnerPersistence.hasState(scope: scope))
        #expect(RunnerPersistence.load(scope: scope) == nil)
    }

    // MARK: From UserDefaults

    @Test func olderStateMovesIntoTheFileAndOnlyThenLeavesUserDefaults() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let old = state(fx)
        try legacy(old, fx)
        let loaded = try #require(RunnerPersistence.load(scope: fx.scope))
        #expect(loaded.sessionId == old.sessionId)
        #expect(fx.storage.data != nil)
        #expect(UserDefaults.standard.object(forKey: fx.key) == nil)
        #expect(RunnerPersistence.load(scope: fx.scope)?.sessionId == old.sessionId, "from the file now")
    }

    @Test func aMigrationThatCannotWriteKeepsTheOlderState() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let old = state(fx)
        try legacy(old, fx)
        fx.storage.failWrites = true
        #expect(RunnerPersistence.load(scope: fx.scope)?.sessionId == old.sessionId, "still resumable this launch")
        #expect(UserDefaults.standard.object(forKey: fx.key) != nil, "kept for the next launch")
        fx.storage.failWrites = false
        #expect(RunnerPersistence.load(scope: fx.scope)?.sessionId == old.sessionId)
        #expect(UserDefaults.standard.object(forKey: fx.key) == nil)
    }

    /// The process ended after the file was written but before UserDefaults
    /// was cleared: both exist, and the file is the newer one.
    @Test func aMigrationCutShortPrefersTheFile() throws {
        let fx = try fixture()
        defer { finish(fx) }
        var newer = state(fx)
        newer.setIndex = 2
        #expect(RunnerPersistence.save(newer, scope: fx.scope))
        try legacy(state(fx), fx)
        #expect(RunnerPersistence.load(scope: fx.scope)?.setIndex == 2)
    }

    @Test func aFileFromALaterBuildIsKeptAndNothingOlderIsUsed() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let foreign = Data(#"{"version":99,"state":{}}"#.utf8)
        fx.storage.data = foreign
        try legacy(state(fx), fx)
        #expect(RunnerPersistence.load(scope: fx.scope) == nil)
        #expect(fx.storage.data == foreign)
        #expect(UserDefaults.standard.object(forKey: fx.key) != nil, "not used, not removed")
    }

    @Test func aDamagedFileIsKeptAndNotReplacedByOlderState() throws {
        let fx = try fixture()
        defer { finish(fx) }
        fx.storage.data = Data("{not json".utf8)
        try legacy(state(fx), fx)
        #expect(RunnerPersistence.load(scope: fx.scope) == nil)
        #expect(fx.storage.data == Data("{not json".utf8))
    }

    @Test func anUnreadableFileIsKeptForALaterLaunch() throws {
        let fx = try fixture()
        defer { finish(fx) }
        #expect(RunnerPersistence.save(state(fx), scope: fx.scope))
        let kept = fx.storage.data
        fx.storage.failReads = true
        try legacy(state(fx), fx)
        #expect(RunnerPersistence.load(scope: fx.scope) == nil)
        #expect(RunnerPersistence.hasState(scope: fx.scope), "unreadable is not empty")
        fx.storage.failReads = false
        #expect(fx.storage.data == kept)
        #expect(RunnerPersistence.load(scope: fx.scope)?.setIndex == 1)
    }

    @Test func eachAccountKeepsItsOwnFile() throws {
        let a = try fixture(), b = try fixture()
        defer { finish(a); finish(b) }
        var sa = state(a); sa.setIndex = 1
        var sb = state(b); sb.setIndex = 2
        #expect(RunnerPersistence.save(sa, scope: a.scope) && RunnerPersistence.save(sb, scope: b.scope))
        #expect(RunnerPersistence.load(scope: a.scope)?.setIndex == 1)
        #expect(RunnerPersistence.load(scope: b.scope)?.setIndex == 2)
        RunnerPersistence.clear(scope: b.scope)
        #expect(RunnerPersistence.load(scope: a.scope)?.setIndex == 1, "A → B → A: A's file untouched")
    }

    // MARK: Faults between the state and the rows

    /// The drop's id cannot reach disk: the drop is not written, stays on
    /// screen, and nothing moves on as if it had been recorded.
    @Test func aDropIsNotWrittenWhenItsIdCannotBeSaved() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        vm.addDrop()
        try complete(vm)                                   // the set; its drop opens
        let open = try #require(vm.drop)
        fx.storage.failWrites = true
        try complete(vm)                                   // the drop
        #expect(try results(fx).filter { $0.setType == .drop }.isEmpty)
        #expect(vm.drop == open && vm.phase == .exercise && vm.restDeadline == nil)
        fx.storage.failWrites = false
        try complete(vm)
        #expect(try results(fx).filter { $0.setType == .drop }.map(\.id) == [open.resultId])
        vm.endSessionEarly()
    }

    /// B: the drop is written, then every later state is lost. The relaunch
    /// finds the row under the saved id and writes no second drop.
    @Test func aDropWrittenBeforeTheStateCaughtUpIsNotWrittenAgain() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        vm.addDrop()
        try complete(vm)
        let open = try #require(vm.drop)
        try complete(vm)                                   // written; state moves on to the rest
        // Every save after the pre-write one is lost: the state still has
        // the drop open under its id.
        var stale = try #require(RunnerPersistence.load(scope: fx.scope))
        stale.phase = .exercise
        stale.currentDropParentResultId = open.parentResultId
        stale.currentDropResultId = open.resultId
        stale.restDeadline = nil
        #expect(RunnerPersistence.save(stale, scope: fx.scope))

        let after = runner(fx)
        #expect(after.isRunning && after.drop == nil, "the written drop is not reopened")
        if after.completeContext != nil, after.phase == .exercise { try complete(after) }
        let drops = try results(fx).filter { $0.setType == .drop }
        #expect(drops.map(\.id) == [open.resultId])
        after.endSessionEarly()
    }

    /// A: the state names the drop, the process ends before the row: the
    /// relaunch reopens the same drop under the same id, and nothing was
    /// taken for recorded.
    @Test func aDropNotYetWrittenComesBackUnderTheSameId() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        vm.addDrop()
        try complete(vm)
        let open = try #require(vm.drop)
        vm.appDidEnterBackground()

        let after = runner(fx)
        #expect(after.drop?.resultId == open.resultId)
        #expect(try results(fx).filter { $0.setType == .drop }.isEmpty)
        try complete(after)
        #expect(try results(fx).filter { $0.setType == .drop }.map(\.id) == [open.resultId])
        after.endSessionEarly()
    }

    /// E: the workout ended but its state could not be removed. The leftover
    /// names a finished session: it is refused and cleared, never resumed.
    @Test func aLeftoverStateOfAFinishedWorkoutIsNotResumed() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        try complete(vm)
        let leftover = try #require(fx.storage.data)
        vm.endSessionEarly()
        fx.storage.data = leftover                         // the cleanup that never landed
        let after = runner(fx)
        #expect(!after.isRunning)
        #expect(fx.storage.data == nil)
        #expect(try results(fx).count == 1)
    }

    /// A set's row is written, then the state that moved past it is lost:
    /// the relaunch is on that set again, and completing it rewrites the one
    /// row (keyed by session, step and set) rather than adding another.
    @Test func aSetWrittenBeforeTheStateCaughtUpIsNotDuplicated() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        let before = try #require(fx.storage.data)
        try complete(vm)
        #expect(try results(fx).count == 1)
        fx.storage.data = before
        let after = runner(fx)
        #expect(after.isRunning && after.phase == .exercise && after.currentSetIndex == 0)
        try complete(after)
        #expect(try results(fx).count == 1)
        after.endSessionEarly()
    }

    /// D: the rest was saved, then its deadline passed while the app was
    /// gone: it is not started again.
    @Test func aRestThatRanOutWhileGoneIsNotStartedAgain() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        try complete(vm)
        #expect(vm.phase == .rest)
        vm.appDidEnterBackground()
        fx.clock.now = fx.clock.now.addingTimeInterval(600)
        let after = runner(fx)
        #expect(after.phase == .exercise && after.restDeadline == nil && after.currentSetIndex == 1)
        after.endSessionEarly()
    }

    // MARK: A file this build cannot use, or cannot read now

    @Test func aFileFromALaterBuildIsSetAsideBeforeANewWorkoutIsSaved() throws {
        let fx = try fixture()
        defer { finish(fx); RunnerPersistence.quarantineOverrides[fx.key] = nil }
        let aside = MemoryRestSnapshotStorage()
        RunnerPersistence.quarantineOverrides[fx.key] = aside
        let foreign = Data(#"{"version":99,"state":{"workout":"in progress"}}"#.utf8)
        fx.storage.data = foreign
        #expect(RunnerPersistence.save(state(fx), scope: fx.scope))
        #expect(aside.data == foreign, "kept beside, not destroyed")
        #expect(RunnerPersistence.load(scope: fx.scope)?.setIndex == 1)
    }

    @Test func aFileThatCannotBeSetAsideIsNotOverwritten() throws {
        let fx = try fixture()
        defer { finish(fx); RunnerPersistence.quarantineOverrides[fx.key] = nil }
        let aside = MemoryRestSnapshotStorage()
        aside.failWrites = true
        RunnerPersistence.quarantineOverrides[fx.key] = aside
        let damaged = Data("{damaged".utf8)
        fx.storage.data = damaged
        #expect(!RunnerPersistence.save(state(fx), scope: fx.scope))
        #expect(fx.storage.data == damaged)
    }

    /// Unreadable now (say, locked) is not "nothing there": no save replaces it.
    @Test func aFileUnreadableNowIsNeverOverwritten() throws {
        let fx = try fixture()
        defer { finish(fx) }
        #expect(RunnerPersistence.save(state(fx), scope: fx.scope))
        let kept = fx.storage.data
        fx.storage.failReads = true
        var newer = state(fx); newer.setIndex = 2
        #expect(!RunnerPersistence.save(newer, scope: fx.scope))
        fx.storage.failReads = false
        #expect(fx.storage.data == kept)
    }

    // MARK: A recorded set behind a lost state

    /// The set's row was written with 60 kg × 8 and its RIR, then the state
    /// went back to one where 40 kg × 3 was still typed. The relaunch shows
    /// the recorded values, and completing again keeps them and the RIR.
    @Test func aRecordedSetIsNotOverwrittenWithOlderTypedValues() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        vm.setCurrentWeight(40)
        vm.adjustCurrentReps(by: -7)                       // 3
        let older = try #require(fx.storage.data)
        vm.setCurrentWeight(60)
        vm.adjustCurrentReps(by: 5)                        // 8
        try complete(vm)
        vm.recordRepsInReserve(2, stepId: fx.steps[0].id, setIndex: 0)
        fx.storage.data = older

        let after = runner(fx)
        #expect(after.phase == .exercise && after.currentSetIndex == 0)
        #expect(after.currentWeightKg == 60 && after.currentReps == 8, "the row, not the older state")
        try complete(after)
        let rows = try results(fx)
        #expect(rows.count == 1)
        #expect(rows.first?.weightKg == 60 && rows.first?.actualReps == 8 && rows.first?.repsInReserve == 2)
        after.endSessionEarly()
    }

    /// A skipped set behind a lost state stays skipped: restoring changes no row.
    @Test func aSkippedSetIsNotChangedByARestore() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        let older = try #require(fx.storage.data)
        vm.handle(action: .skip)
        let skipped = try #require(try results(fx).first)
        #expect(!skipped.done)
        fx.storage.data = older
        let after = runner(fx)
        #expect(after.isRunning)
        let rows = try results(fx)
        #expect(rows.count == 1 && rows.first?.id == skipped.id && rows.first?.done == false)
        after.endSessionEarly()
    }

    /// C: the state moved to the next set, the rest never started. The
    /// relaunch is on that set with no rest: none twice, none revived, and
    /// the workout goes on.
    @Test func aStateAheadOfItsRestRestartsWithoutARest() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        try complete(vm)
        #expect(vm.phase == .rest)
        var ahead = try #require(RunnerPersistence.load(scope: fx.scope))
        ahead.phase = .exercise
        ahead.setIndex = 1
        ahead.restDeadline = nil
        ahead.restIdentity = nil
        ahead.restStartedAt = nil
        #expect(RunnerPersistence.save(ahead, scope: fx.scope))

        let after = runner(fx)
        #expect(after.phase == .exercise && after.currentSetIndex == 1 && after.restDeadline == nil)
        try complete(after)
        #expect(try results(fx).count == 2)
        after.endSessionEarly()
    }

    // MARK: Supersets through the file

    /// The round's last set is written, then the state that ended the round
    /// is lost: the relaunch is on that set with its recorded values, keeps
    /// the frozen group, records no second row, and rests once at the round's
    /// end.
    @Test func aRoundsLastSetWrittenBeforeTheStateCaughtUp() throws {
        let fx = try fixture(sets: [2, 2], grouped: true)
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        try complete(vm)                                   // A1
        #expect(vm.phase == .exercise && vm.currentStep?.id == fx.steps[1].id, "no rest inside a round")
        vm.setCurrentWeight(50)
        let older = try #require(fx.storage.data)
        vm.setCurrentWeight(55)
        try complete(vm)                                   // B1 ends round 1
        #expect(vm.phase == .rest)
        fx.storage.data = older
        // The routine is edited meanwhile: the group is undone.
        fx.steps.forEach { $0.supersetGroupId = nil }
        try fx.context.save()

        let after = runner(fx)
        #expect(after.supersetStatus?.round == 1 && after.supersetStatus?.position == 1, "the frozen group")
        #expect(after.currentStep?.id == fx.steps[1].id && after.currentWeightKg == 55)
        try complete(after)
        #expect(after.phase == .rest, "the round's one rest")
        let rows = try results(fx)
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { $0.supersetGroupIdAtExecution != nil })
        try complete(after)                                // end the rest
        #expect(after.currentStep?.id == fx.steps[0].id && after.currentSetIndex == 1, "A2")
        after.endSessionEarly()
    }

    // MARK: Saying a save failed

    /// The drop could not be recorded: the screen says so once, the drop
    /// keeps its id and values, nothing moves, no rest, and a retry records it.
    @Test func aDropThatCouldNotBeRecordedSaysSoAndCanBeRetried() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        vm.addDrop()
        try complete(vm)
        let open = try #require(vm.drop)
        vm.setCurrentWeight(42.5)
        #expect(vm.saveIssue == nil)
        fx.storage.failWrites = true
        try complete(vm)
        #expect(vm.saveIssue == .recordNotSaved)
        #expect(vm.drop == open && vm.currentWeightKg == 42.5 && vm.phase == .exercise && vm.restDeadline == nil)
        #expect(try results(fx).filter { $0.setType == .drop }.isEmpty)
        vm.dismissSaveIssue()
        #expect(vm.saveIssue == nil)
        fx.storage.failWrites = false
        try complete(vm)
        #expect(vm.saveIssue == nil)
        #expect(try results(fx).filter { $0.setType == .drop }.map(\.id) == [open.resultId])
        vm.endSessionEarly()
    }

    /// The set was recorded but its position could not be kept: that is not
    /// "not recorded".
    @Test func aRecordedSetWhosePositionCouldNotBeSavedIsNotCalledUnrecorded() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        fx.storage.failWrites = true
        try complete(vm)
        #expect(try results(fx).count == 1 && results(fx).first?.done == true)
        #expect(vm.saveIssue == .progressNotSaved)
        fx.storage.failWrites = false
        vm.endSessionEarly()
    }

    @Test func aWorkoutThatSavesShowsNoIssue() throws {
        let fx = try fixture()
        defer { finish(fx) }
        let vm = runner(fx)
        vm.start(routine: fx.routine)
        vm.addDrop()
        try complete(vm)
        try complete(vm)
        try complete(vm)
        #expect(vm.saveIssue == nil)
        vm.endSessionEarly()
    }
}
