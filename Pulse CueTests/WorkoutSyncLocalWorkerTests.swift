//
//  WorkoutSyncLocalWorkerTests.swift
//  Pulse CueTests
//
//  The real client against a real Worker and D1, both local. Two "devices"
//  are two in-memory stores with their own journals, signed in to the same
//  account with different sessions; a third token is another account.
//
//  Runs only when the local Worker's address and tokens are passed in
//  (TEST_RUNNER_WORKOUT_SYNC_LOCAL_URL / _TOKEN_A / _TOKEN_B / _TOKEN_OTHER,
//  _ROUTINE_TOKEN_A / _B / _OTHER and _METADATA_TOKEN_A / _B); otherwise every test here is skipped.
//  It is never pointed anywhere else. Each scenario has accounts of its own,
//  so the per-user upload rate limit one uses never throttles the next:
//  `server/scripts/local-sync-it-accounts.sh` makes them in a fresh local D1.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

private enum LocalWorker {
    static let env = ProcessInfo.processInfo.environment
    static let url = env["WORKOUT_SYNC_LOCAL_URL"].flatMap(URL.init(string:))
    static let tokenA = env["WORKOUT_SYNC_TOKEN_A"]
    static let tokenB = env["WORKOUT_SYNC_TOKEN_B"]
    static let tokenOther = env["WORKOUT_SYNC_TOKEN_OTHER"]
    static let routineTokenA = env["WORKOUT_SYNC_ROUTINE_TOKEN_A"]
    static let routineTokenB = env["WORKOUT_SYNC_ROUTINE_TOKEN_B"]
    static let routineTokenOther = env["WORKOUT_SYNC_ROUTINE_TOKEN_OTHER"]
    static let metadataTokenA = env["WORKOUT_SYNC_METADATA_TOKEN_A"]
    static let metadataTokenB = env["WORKOUT_SYNC_METADATA_TOKEN_B"]
    static let reviewTokenA = env["WORKOUT_SYNC_REVIEW_TOKEN_A"]
    static let reviewTokenB = env["WORKOUT_SYNC_REVIEW_TOKEN_B"]
    static let pauseTokenA = env["WORKOUT_SYNC_PAUSE_TOKEN_A"]
    static let pauseTokenB = env["WORKOUT_SYNC_PAUSE_TOKEN_B"]
    static let pauseTokenOther = env["WORKOUT_SYNC_PAUSE_TOKEN_OTHER"]
    /// A second Worker on the same local D1 with `SYNC_PAUSED=true`.
    static let pausedURL = env["WORKOUT_SYNC_LOCAL_PAUSED_URL"].flatMap(URL.init(string:))
    // Recovery scenarios (`WorkoutSyncLocalRecoveryTests`).
    static let recoveryTokenA = env["WORKOUT_SYNC_RECOVERY_TOKEN_A"]
    static let recoveryTokenB = env["WORKOUT_SYNC_RECOVERY_TOKEN_B"]
    static let restoreTokenA = env["WORKOUT_SYNC_RESTORE_TOKEN_A"]
    static let restoreTokenB = env["WORKOUT_SYNC_RESTORE_TOKEN_B"]
    static let restoreTokenOther = env["WORKOUT_SYNC_RESTORE_TOKEN_OTHER"]
    static let oldBackupTokenA = env["WORKOUT_SYNC_OLD_BACKUP_TOKEN_A"]
    static let oldBackupTokenB = env["WORKOUT_SYNC_OLD_BACKUP_TOKEN_B"]
    static let deleteTokenA = env["WORKOUT_SYNC_DELETE_TOKEN_A"]
    static let deleteTokenB = env["WORKOUT_SYNC_DELETE_TOKEN_B"]
    static let deleteTokenOther = env["WORKOUT_SYNC_DELETE_TOKEN_OTHER"]
    /// A loopback port nothing listens on: what a stopped Worker looks like.
    static let downURL = env["WORKOUT_SYNC_LOCAL_DOWN_URL"].flatMap(URL.init(string:))
    /// `write` before the Worker is stopped and restarted, `read` after.
    static let restartPhase = env["WORKOUT_SYNC_RESTART_PHASE"]
    static let restartSessionID = env["WORKOUT_SYNC_RESTART_SESSION_ID"].flatMap(UUID.init(uuidString:))
    static var isRecoveryAvailable: Bool {
        isAvailable && [recoveryTokenA, recoveryTokenB, restoreTokenA, restoreTokenB, restoreTokenOther,
                        oldBackupTokenA, oldBackupTokenB, deleteTokenA, deleteTokenB, deleteTokenOther].allSatisfy { $0 != nil }
    }
    static var isDownAvailable: Bool {
        guard isRecoveryAvailable, let host = downURL?.host, ["127.0.0.1", "localhost"].contains(host) else { return false }
        return downURL?.port != url?.port
    }
    static var isPausedAvailable: Bool {
        guard isAvailable, let host = pausedURL?.host, ["127.0.0.1", "localhost"].contains(host) else { return false }
        return [pauseTokenA, pauseTokenB, pauseTokenOther].allSatisfy { $0 != nil }
    }
    /// Loopback only, so this suite cannot reach a deployed server.
    static var isAvailable: Bool {
        guard let host = url?.host, ["127.0.0.1", "localhost"].contains(host) else { return false }
        return [tokenA, tokenB, tokenOther, routineTokenA, routineTokenB, routineTokenOther, metadataTokenA, metadataTokenB,
                reviewTokenA, reviewTokenB]
            .allSatisfy { $0 != nil }
    }
}

@MainActor
@Suite(.enabled(if: LocalWorker.isAvailable, "local Worker not configured"), .serialized)
struct WorkoutSyncLocalWorkerTests {

    @MainActor struct Device {
        let container: ModelContainer
        let coordinator: WorkoutSyncCoordinator
        let journals: WorkoutSyncJournalStore
        var context: ModelContext { container.mainContext }
    }

    static func device(account: UUID, token: String) throws -> Device {
        let container = try WorkoutSyncTests.makeContainer()
        let journals = WorkoutSyncTests.journalStore()
        let api = WorkoutSyncAPIClient(unvalidatedBaseURL: LocalWorker.url!)
        let coordinator = WorkoutSyncCoordinator(
            container: container, api: api, token: { token },
            authority: WorkoutScopeAuthority(scope: .account(account)),
            journals: journals, isEnabled: { true }, debounce: .seconds(3600))
        return Device(container: container, coordinator: coordinator, journals: journals)
    }

    @Test func twoDevicesRoundTripEveryFieldThenConflictAndDelete() async throws {
        // The account id is local bookkeeping; the server scopes by token.
        let account = UUID()
        let a = try Self.device(account: account, token: LocalWorker.tokenA!)
        let b = try Self.device(account: account, token: LocalWorker.tokenB!)

        // Device A records a workout with every kind of set.
        let session = WorkoutSyncTests.session(a.context, owner: account)
        let group = UUID()
        let working = WorkoutSyncTests.result(a.context, session, index: 0, owner: account) {
            $0.repsInReserve = 2; $0.supersetGroupIdAtExecution = group; $0.supersetPositionAtExecution = 0
        }
        WorkoutSyncTests.result(a.context, session, index: 1, owner: account) { $0.setTypeRaw = "warmup"; $0.memo = "軽め" }
        let drop = WorkoutSyncTests.result(a.context, session, index: 3, reps: 6, owner: account) {
            $0.stepId = working.stepId; $0.setTypeRaw = "drop"; $0.dropParentResultId = working.id
            $0.supersetGroupIdAtExecution = group; $0.supersetPositionAtExecution = 0
        }
        // Not something the app writes (a skipped set keeps no duration, see
        // `appEditsReachTheOtherDeviceIncludingClears`): an older client's
        // inconsistent row, which sync carries as sent and never deletes.
        WorkoutSyncTests.result(a.context, session, index: 2, reps: nil, owner: account) {
            $0.done = false; $0.exerciseIdAtExecution = "plank"; $0.actualDurationSeconds = 45
        }
        try a.context.save()

        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced)

        // Device B, empty, restores all of it.
        #expect(await b.coordinator.syncNow() == .completed)
        // Scoped to this run's session: the local D1 keeps earlier runs.
        let sid = session.id
        let restored = try b.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }
        let original = try a.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }
        #expect(restored.count == 4)
        for row in original {
            let copy = try #require(restored.first { $0.id == row.id })
            #expect(WorkoutSyncEngine.record(for: copy, stepTitles: [:]) == WorkoutSyncEngine.record(for: row, stepTitles: [:]))
            #expect(copy.ownerAccountID == account)
        }
        let restoredSession = try #require(try b.context.fetch(FetchDescriptor<Session>()).first { $0.id == sid })
        #expect(WorkoutSyncEngine.record(for: restoredSession) == WorkoutSyncEngine.record(for: session))
        #expect(b.coordinator.status.isFullySynced)

        // B edits the drop and syncs; A, offline, edits the same drop.
        let dropOnB = try #require(restored.first { $0.id == drop.id })
        dropOnB.actualReps = 7
        try b.context.save()
        #expect(await b.coordinator.syncNow() == .completed)
        drop.actualReps = 4
        drop.memo = "A の編集"
        try a.context.save()
        #expect(await a.coordinator.syncNow() == .completed)
        // A's stale edit did not overwrite B's; A keeps its own and reports it.
        #expect(drop.actualReps == 4)
        #expect(a.coordinator.status.pending.conflicts == 1)
        #expect(!a.coordinator.status.isFullySynced)
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(dropOnB.actualReps == 7)

        // A keeps its version on purpose; it is written on B's revision.
        #expect(a.coordinator.resolveAllConflicts(.useLocal) == 0)
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced)
        #expect(await b.coordinator.syncNow() == .completed)
        // The row B's screens hold is updated in place, not only the store.
        let stored = try ModelContext(b.container).fetch(FetchDescriptor<StepResult>()).first { $0.id == drop.id }
        #expect(stored?.actualReps == 4)
        #expect(dropOnB.actualReps == 4 && dropOnB.memo == "A の編集")

        // A deletes the warm-up through the outbox; B receives the tombstone.
        let warmup = try #require(original.first { $0.setTypeRaw == "warmup" })
        let warmupID = warmup.id
        try AccountScopedSyncStore().recordStepResultMutation(.delete, warmup, for: account, in: a.context)
        a.context.delete(warmup)
        try a.context.save()
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(try b.context.fetch(FetchDescriptor<StepResult>()).contains { $0.id == warmupID } == false)
        #expect(try AccountScopedSyncStore().isTombstoned(.stepResult, warmupID, for: account, in: b.context))

        // Another account sees none of it.
        let other = try Self.device(account: UUID(), token: LocalWorker.tokenOther!)
        #expect(await other.coordinator.syncNow() == .completed)
        #expect(try other.context.fetch(FetchDescriptor<StepResult>()).contains { $0.sessionId == sid } == false)

        // A retry of an already-acknowledged upload (its answer "lost") is
        // accepted as-is and duplicates nothing.
        let journal = try a.journals.journalForSync(accountID: account)
        var forgetful = journal
        forgetful.stepResults[working.id.uuidString] = nil
        try a.journals.save(forgetful)
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced)
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(try b.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }.count == 3)
    }

    /// Routines and workouts together (#306): what a new device needs to
    /// train from where the old one left off, and what must never change.
    @Test func routinesAndWorkoutsRoundTripThenEditConflictAndDelete() async throws {
        let account = UUID()
        let a = try Self.device(account: account, token: LocalWorker.routineTokenA!)
        let b = try Self.device(account: account, token: LocalWorker.routineTokenB!)

        // 1. A creates a routine with a superset.
        let routine = Routine(name: "上半身 \(UUID().uuidString.prefix(4))")
        routine.ownership = .account
        routine.ownerAccountID = account
        a.context.insert(routine)
        let group = UUID()
        let bench = Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 8, restSeconds: 120,
                         exerciseId: "bench_press", supersetGroupId: group)
        let row = Step(routineId: routine.id, order: 1, title: "ロウ", sets: 3, repsTarget: 10, restSeconds: 90,
                       exerciseId: "seated_row", supersetGroupId: group)
        let plank = Step(routineId: routine.id, order: 2, title: "プランク", sets: 1, repsTarget: 1, restSeconds: 60, exerciseId: "plank")
        for step in [bench, row, plank] { step.ownerAccountID = account; a.context.insert(step) }

        // 2–3. A records a workout on it: warm-up, working, drop, RIR, duration, superset as run.
        let session = Session(routineId: routine.id, dayDate: Date(timeIntervalSince1970: 1_799_971_200),
                              startedAt: Date(timeIntervalSince1970: 1_800_000_000), endedAt: Date(timeIntervalSince1970: 1_800_001_800),
                              status: .completed, totalSeconds: 1800, ownerAccountID: account)
        a.context.insert(session)
        func set(_ step: Step, _ index: Int, reps: Int?, kg: Double?, _ configure: (StepResult) -> Void = { _ in }) -> StepResult {
            let r = StepResult(sessionId: session.id, stepId: step.id, setIndex: index, done: true, actualReps: reps,
                               ownerAccountID: account, weightKg: kg, plannedSetsAtExecution: step.sets,
                               exerciseIdAtExecution: step.exerciseId, exerciseTitleAtExecution: step.title)
            r.supersetGroupIdAtExecution = step.supersetGroupId
            r.supersetPositionAtExecution = step.supersetGroupId == nil ? nil : step.order
            configure(r)
            a.context.insert(r)
            return r
        }
        _ = set(bench, 0, reps: 12, kg: 40) { $0.setTypeRaw = "warmup" }
        let working = set(bench, 1, reps: 8, kg: 80) { $0.repsInReserve = 2 }
        _ = set(bench, 2, reps: 6, kg: 60) { $0.setTypeRaw = "drop"; $0.dropParentResultId = working.id }
        _ = set(row, 0, reps: 10, kg: 50) { $0.repsInReserve = 1 }
        _ = set(plank, 0, reps: nil, kg: nil) { $0.actualDurationSeconds = 45 }
        try a.context.save()
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced)

        // 4–5. An empty B gets the routine and the workout.
        #expect(await b.coordinator.syncNow() == .completed)
        let rid = routine.id, sid = session.id
        let routineOnB = try #require(try b.context.fetch(FetchDescriptor<Routine>()).first { $0.id == rid })
        #expect(routineOnB.name == routine.name && routineOnB.ownership == .account && routineOnB.ownerAccountID == account)
        let stepsOnB = try b.context.fetch(FetchDescriptor<Step>()).filter { $0.routineId == rid }.sorted { $0.order < $1.order }
        #expect(stepsOnB.map(\.id) == [bench.id, row.id, plank.id])
        #expect(stepsOnB.map(\.supersetGroupId) == [group, group, nil])
        let resultsOnA = try a.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }
        let resultsOnB = try b.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }
        #expect(resultsOnB.count == 5)
        for r in resultsOnA {
            let copy = try #require(resultsOnB.first { $0.id == r.id })
            #expect(WorkoutSyncEngine.record(for: copy, stepTitles: [:]) == WorkoutSyncEngine.record(for: r, stepTitles: [:]))
        }
        #expect(b.coordinator.status.isFullySynced)

        // 6. History, previous performance and progression on B.
        let sessionsB = try b.context.fetch(FetchDescriptor<Session>())
        let allResultsB = try b.context.fetch(FetchDescriptor<StepResult>())
        let previous = PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
                                                       steps: stepsOnB, sessions: sessionsB, results: allResultsB)
        #expect(previous != nil)
        let insights = WorkoutProgressQuery.exerciseInsights(steps: stepsOnB, sessions: sessionsB, results: allResultsB)
        #expect(insights.contains { $0.exerciseId == "bench_press" })
        let historyBefore = resultsOnB.map { WorkoutSyncEngine.record(for: $0, stepTitles: [:]) }

        // 7–8. B edits the routine (rename, reorder, superset undone) and A receives it.
        routineOnB.name = "上半身（改）"
        stepsOnB[0].order = 1; stepsOnB[1].order = 0
        for step in stepsOnB { step.supersetGroupId = nil }
        try b.context.save()
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(routine.name == "上半身（改）")
        let stepsOnA = try a.context.fetch(FetchDescriptor<Step>()).filter { $0.routineId == rid }.sorted { $0.order < $1.order }
        #expect(stepsOnA.map(\.id) == [row.id, bench.id, plank.id])
        #expect(stepsOnA.allSatisfy { $0.supersetGroupId == nil })

        // 9. The past workout is exactly as recorded, superset included.
        #expect(try a.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }
            .map { WorkoutSyncEngine.record(for: $0, stepTitles: [:]) }.sorted { $0!.id < $1!.id }
            == historyBefore.sorted { $0!.id < $1!.id })
        #expect(working.supersetGroupIdAtExecution == group && working.supersetPositionAtExecution == 0)

        // 10. Offline conflict: both edit; the later upload is a conflict, not an overwrite.
        stepsOnB[2].restSeconds = 30
        try b.context.save()
        #expect(await b.coordinator.syncNow() == .completed)
        plank.restSeconds = 75
        try a.context.save()
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(plank.restSeconds == 75 && a.coordinator.status.pending.conflicts == 1)
        #expect(a.coordinator.resolveAllConflicts(.useServer, shown: a.coordinator.openConflicts()) == 0)
        #expect(plank.restSeconds == 30)
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced)

        // A retry after a lost answer duplicates nothing.
        var journal = try a.journals.journalForSync(accountID: account)
        journal.routines[rid.uuidString] = nil
        try a.journals.save(journal)
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced)

        // Delete on B; A drops the routine and keeps its history.
        // In the app the save hook queues this; here it is queued explicitly,
        // since the hook is the app's (same call, idempotent).
        try AccountScopedSyncStore().recordRoutineDeletion(routineOnB, in: b.context)
        for step in try b.context.fetch(FetchDescriptor<Step>()).filter({ $0.routineId == rid }) { b.context.delete(step) }
        b.context.delete(routineOnB)
        try b.context.save()
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(try a.context.fetch(FetchDescriptor<Routine>()).contains { $0.id == rid } == false)
        #expect(try a.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }.count == 5)

        // Another account sees none of it.
        let other = try Self.device(account: UUID(), token: LocalWorker.routineTokenOther!)
        #expect(await other.coordinator.syncNow() == .completed)
        #expect(try other.context.fetch(FetchDescriptor<Routine>()).contains { $0.id == rid } == false)
    }

    /// Edits made through the app's own writers — skip, clear an RIR, back to
    /// Working — reach the other device as explicit nulls (#250, #256, #263),
    /// and a second pass changes and duplicates nothing.
    @Test func appEditsReachTheOtherDeviceIncludingClears() async throws {
        let account = UUID()
        let a = try Self.device(account: account, token: try #require(LocalWorker.metadataTokenA))
        let b = try Self.device(account: account, token: try #require(LocalWorker.metadataTokenB))
        let session = Session(routineId: UUID(), dayDate: Date(timeIntervalSince1970: 1_799_971_200),
                              startedAt: Date(timeIntervalSince1970: 1_800_000_000), endedAt: Date(timeIntervalSince1970: 1_800_001_800),
                              status: .completed, totalSeconds: 1800, ownerAccountID: account)
        a.context.insert(session)
        let bench = Step(routineId: session.routineId, order: 0, title: "ベンチプレス", sets: 2, repsTarget: 8, restSeconds: 90,
                         exerciseId: "bench_press")
        let tread = Step(routineId: session.routineId, order: 1, title: "トレッドミルウォームアップ", sets: 1, repsTarget: 1,
                         restSeconds: 0, exerciseId: "treadmill_warmup")
        func record(_ step: Step, _ index: Int, done: Bool, reps: Int?, kg: Double?, seconds: Int? = nil,
                    type: WorkoutSetType? = nil) -> StepResult {
            StepResultWriter.record(in: a.context, sessionId: session.id, ownerAccountID: account, step: step, setIndex: index,
                                    done: done, actualReps: reps, weightKg: kg, actualDurationSeconds: seconds, setType: type)
        }
        let warmup = record(bench, 0, done: true, reps: 12, kg: 40, type: .warmup)
        let working = record(bench, 1, done: true, reps: 8, kg: 80)
        #expect(StepResultWriter.recordRepsInReserve(2, in: a.context, sessionId: session.id, step: bench, setIndex: 1) != nil)
        let timed = record(tread, 0, done: true, reps: nil, kg: nil, seconds: 600)
        try a.context.save()
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(await b.coordinator.syncNow() == .completed)
        func onB(_ id: UUID) throws -> StepResult {
            try #require(try b.context.fetch(FetchDescriptor<StepResult>()).first { $0.id == id })
        }
        #expect(try onB(warmup.id).setType == .warmup)
        #expect(try onB(working.id).repsInReserve == 2)
        #expect(try onB(timed.id).actualDurationSeconds == 600)

        // A edits through the app: skips the timed set, clears the RIR, and
        // makes the warm-up a working set again.
        _ = record(tread, 0, done: false, reps: nil, kg: nil, seconds: 600)
        #expect(timed.done == false && timed.actualDurationSeconds == nil)
        #expect(StepResultWriter.recordRepsInReserve(nil, in: a.context, sessionId: session.id, step: bench, setIndex: 1) != nil)
        #expect(StepResultWriter.recordSetType(.working, in: a.context, resultId: warmup.id, sessionId: session.id, step: bench) != nil)
        try a.context.save()
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced)
        #expect(await b.coordinator.syncNow() == .completed)
        let skipped = try onB(timed.id)
        #expect(skipped.done == false && skipped.actualDurationSeconds == nil)
        #expect(try onB(working.id).repsInReserve == nil)
        #expect(try onB(warmup.id).setTypeRaw == nil && onB(warmup.id).setType == .working)
        // A skipped set is not shown as performed.
        #expect(!SessionHistoryPresentation.isTimedPerformance(skipped))
        #expect(SessionHistoryPresentation.setValueText(skipped) != ProgressionPresentation.performedText)

        // Another pass on both: nothing sent back, nothing duplicated or cleared.
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced && b.coordinator.status.isFullySynced)
        let sid = session.id
        #expect(try b.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }.count == 3)
        #expect(try onB(working.id).actualReps == 8 && onB(warmup.id).actualReps == 12)
    }

    /// v1.0 review screens against a real server: each conflict decided on
    /// its own, a server deletion that cannot be overruled and does not come
    /// back, and an undetermined routine sent only once claimed.
    @Test func conflictsAreDecidedOneByOneAndAClaimedRoutineReachesTheOtherDevice() async throws {
        let account = UUID()
        let a = try Self.device(account: account, token: try #require(LocalWorker.reviewTokenA))
        let b = try Self.device(account: account, token: try #require(LocalWorker.reviewTokenB))
        let session = WorkoutSyncTests.session(a.context, owner: account)
        let kept = WorkoutSyncTests.result(a.context, session, index: 0, owner: account)
        let taken = WorkoutSyncTests.result(a.context, session, index: 1, owner: account)
        let removed = WorkoutSyncTests.result(a.context, session, index: 2, owner: account)
        let shared = RoutineSyncTests.routine(a.context, owner: nil, ownership: .undetermined)
        try RoutineStamping.withoutStamping { try a.context.save() }
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(await b.coordinator.syncNow() == .completed)
        // Not claimed: never sent.
        #expect(try b.context.fetch(FetchDescriptor<Routine>()).isEmpty)

        func onB(_ id: UUID) throws -> StepResult? {
            try b.context.fetch(FetchDescriptor<StepResult>(predicate: #Predicate { $0.id == id })).first
        }
        // Both devices edit while apart; B is first to the server.
        try #require(try onB(kept.id)).actualReps = 20
        try #require(try onB(taken.id)).actualReps = 21
        let gone = try #require(try onB(removed.id))
        try AccountScopedSyncStore().recordStepResultMutation(.delete, gone, for: account, in: b.context)
        b.context.delete(gone)
        try b.context.save()
        #expect(await b.coordinator.syncNow() == .completed)
        kept.actualReps = 5
        taken.actualReps = 6
        removed.actualReps = 7
        try a.context.save()
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.pending.conflicts == 3 && !a.coordinator.status.isFullySynced)

        // Looking decides nothing.
        let items = a.coordinator.conflictItems()
        #expect(items.count == 3)
        #expect(kept.actualReps == 5 && taken.actualReps == 6 && removed.actualReps == 7)
        let deletion = try #require(items.first { $0.id == "r:" + removed.id.uuidString })
        #expect(deletion.serverDeleted && !deletion.canKeepLocal)

        #expect(a.coordinator.resolveConflict("r:" + kept.id.uuidString, .useLocal) == .resolved)
        #expect(a.coordinator.resolveConflict("r:" + taken.id.uuidString, .useServer) == .resolved)
        #expect(a.coordinator.resolveConflict(deletion.id, .useLocal) == .refused)
        #expect(a.coordinator.resolveConflict(deletion.id, .useServer) == .resolved)
        #expect(taken.actualReps == 21)

        #expect(a.coordinator.claimRoutine(shared.id))
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced)
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(b.coordinator.status.isFullySynced)

        let onBNow = try b.context.fetch(FetchDescriptor<StepResult>())
        #expect(onBNow.count == 2)
        #expect(try onB(kept.id)?.actualReps == 5)
        #expect(try onB(taken.id)?.actualReps == 21)
        #expect(try onB(removed.id) == nil)
        #expect(try a.context.fetch(FetchDescriptor<StepResult>()).count == 2)
        let routineOnB = try #require(try b.context.fetch(FetchDescriptor<Routine>()).first)
        #expect(routineOnB.id == shared.id && routineOnB.ownerAccountID == account)
        #expect(Set(try b.context.fetch(FetchDescriptor<Step>()).map(\.id))
                == Set(try a.context.fetch(FetchDescriptor<Step>()).map(\.id)))

        // Once more on each: nothing sent, nothing comes back.
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(try a.context.fetch(FetchDescriptor<StepResult>()).count == 2)
        #expect(try b.context.fetch(FetchDescriptor<StepResult>()).count == 2)
    }

    /// Sends to the paused Worker or the live one, and runs a hook before
    /// each upload — the moment to switch accounts in the middle of a pass.
    final class SwitchableAPI: WorkoutSyncAPI {
        let live = WorkoutSyncAPIClient(unvalidatedBaseURL: LocalWorker.url!)
        let paused = WorkoutSyncAPIClient(unvalidatedBaseURL: LocalWorker.pausedURL ?? LocalWorker.url!)
        var usePaused = false
        var beforeUpload: (() -> Void)?
        var api: WorkoutSyncAPIClient { usePaused ? paused : live }
        func upload(_ r: WorkoutSyncUploadRequest, sessionToken: String) async throws -> WorkoutSyncUploadResponse {
            beforeUpload?()
            return try await api.upload(r, sessionToken: sessionToken)
        }
        func pull(since: Int, sessionToken: String) async throws -> WorkoutSyncPullResponse {
            try await api.pull(since: since, sessionToken: sessionToken)
        }
        func uploadRoutines(_ r: RoutineSyncUploadRequest, sessionToken: String) async throws -> RoutineSyncUploadResponse {
            try await api.uploadRoutines(r, sessionToken: sessionToken)
        }
        func pullRoutines(since: Int, sessionToken: String) async throws -> RoutineSyncPullResponse {
            try await api.pullRoutines(since: since, sessionToken: sessionToken)
        }
    }

    /// Production is paused. Recording goes on, nothing is stored or moved,
    /// nothing reads as synced; once resumed, it all arrives once.
    @Test(.enabled(if: LocalWorker.isPausedAvailable, "paused local Worker not configured"))
    func aPausedServerKeepsEverythingAndAResumedOneReceivesItOnce() async throws {
        let account = UUID()
        let api = SwitchableAPI()
        api.usePaused = true
        let container = try WorkoutSyncTests.makeContainer()
        let journals = WorkoutSyncTests.journalStore()
        let a = WorkoutSyncCoordinator(container: container, api: api, token: { LocalWorker.pauseTokenA },
                                       authority: WorkoutScopeAuthority(scope: .account(account)),
                                       journals: journals, isEnabled: { true }, debounce: .seconds(3600))
        let context = container.mainContext
        let session = WorkoutSyncTests.session(context, owner: account)
        WorkoutSyncTests.result(context, session, owner: account)
        try context.save()

        #expect(await a.syncNow() == .failed(.serverPaused(retryAfterSeconds: 300)))
        #expect(!a.status.isFullySynced && a.status.lastSyncedAt == nil)
        WorkoutSyncTests.result(context, session, index: 1, owner: account)
        try context.save()
        #expect(await a.syncNow() == .failed(.serverPaused(retryAfterSeconds: 300)))
        #expect(a.status.pending.unsynced == 3)
        // Nothing acknowledged yet: no journal written, or an empty one.
        switch journals.load(for: account) {
        case .missing: break
        case let .loaded(journal): #expect(journal.cursor == 0 && journal.sessions.isEmpty && journal.stepResults.isEmpty)
        case .unreadable: Issue.record("journal unreadable")
        }
        let b = try Self.device(account: account, token: try #require(LocalWorker.pauseTokenB))
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(try b.context.fetchCount(FetchDescriptor<StepResult>()) == 0)

        api.usePaused = false
        #expect(await a.syncNow() == .completed)
        #expect(a.status.isFullySynced)
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(try b.context.fetchCount(FetchDescriptor<Session>()) == 1)
        #expect(try b.context.fetchCount(FetchDescriptor<StepResult>()) == 2)
        #expect(await a.syncNow() == .completed)
        #expect(await b.coordinator.syncNow() == .completed)
        #expect(try b.context.fetchCount(FetchDescriptor<StepResult>()) == 2)
    }

    /// Signed in as another account while a pass of the first is on the
    /// wire: nothing of the first is shown, sent or applied as the second's.
    @Test(.enabled(if: LocalWorker.isPausedAvailable, "paused local Worker not configured"))
    func switchingAccountsDuringAPassMixesNothing() async throws {
        let first = UUID(), second = UUID()
        let api = SwitchableAPI()
        let container = try WorkoutSyncTests.makeContainer()
        let context = container.mainContext
        let authority = WorkoutScopeAuthority(scope: .account(first))
        let journals = WorkoutSyncTests.journalStore()
        let c = WorkoutSyncCoordinator(
            container: container, api: api,
            token: { authority.scope == .account(first) ? LocalWorker.pauseTokenA : LocalWorker.pauseTokenOther },
            authority: authority, journals: journals, isEnabled: { true }, debounce: .seconds(3600))
        WorkoutSyncTests.result(context, WorkoutSyncTests.session(context, owner: first), owner: first)
        WorkoutSyncTests.result(context, WorkoutSyncTests.session(context, owner: second), owner: second)
        try context.save()

        var switched = false
        api.beforeUpload = {
            guard !switched else { return }
            switched = true
            authority.update(.account(second))
        }
        #expect(await c.syncNow() == .scopeChanged)
        for _ in 0..<200 where c.accountInScope != second { await Task.yield() }
        #expect(c.accountInScope == second)
        #expect(c.status.lastSyncedAt == nil && !c.status.isFullySynced)
        switch journals.load(for: first) {
        case .missing: break
        case let .loaded(j): #expect(j.cursor == 0 && j.sessions.isEmpty)
        case .unreadable: Issue.record("journal unreadable")
        }

        api.beforeUpload = nil
        #expect(await c.syncNow() == .completed)
        guard case let .loaded(journal) = journals.load(for: second) else { Issue.record("no journal"); return }
        let firstSessions = try context.fetch(FetchDescriptor<Session>()).filter { $0.ownerAccountID == first }.map(\.id.uuidString)
        #expect(journal.sessions.count == 1 && Set(journal.sessions.keys).isDisjoint(with: firstSessions))

        // The other account's server holds only its own workout.
        let otherDevice = try Self.device(account: second, token: try #require(LocalWorker.pauseTokenOther))
        #expect(await otherDevice.coordinator.syncNow() == .completed)
        let received = try otherDevice.context.fetch(FetchDescriptor<Session>()).map(\.id.uuidString)
        #expect(received.count == 1 && Set(received).isDisjoint(with: firstSessions))
    }
}

/// What the app must survive on the way to a real server: an unreachable
/// Worker, a refused session, a Worker restart, a reinstall restored from a
/// backup (new or old), and an account being deleted. Same local Worker as
/// above; each scenario has accounts of its own.
@MainActor
@Suite(.enabled(if: LocalWorker.isRecoveryAvailable, "local Worker recovery accounts not configured"), .serialized)
struct WorkoutSyncLocalRecoveryTests {

    typealias Device = WorkoutSyncLocalWorkerTests.Device

    static func device(account: UUID, token: String, url: URL = LocalWorker.url!,
                       container: ModelContainer? = nil, journals: WorkoutSyncJournalStore? = nil) throws -> Device {
        let container = try container ?? WorkoutSyncTests.makeContainer()
        let journals = journals ?? WorkoutSyncTests.journalStore()
        let coordinator = WorkoutSyncCoordinator(
            container: container, api: WorkoutSyncAPIClient(unvalidatedBaseURL: url), token: { token },
            authority: WorkoutScopeAuthority(scope: .account(account)),
            journals: journals, isEnabled: { true }, debounce: .seconds(3600))
        return Device(container: container, coordinator: coordinator, journals: journals)
    }

    /// A routine with two steps (edit times set as the app's stamping does)
    /// and a finished workout on it, all the account's.
    @discardableResult
    static func seedTraining(_ context: ModelContext, account: UUID, sessionID: UUID = UUID()) throws -> (routine: Routine, session: Session) {
        let routine = Routine(name: "復元テスト \(UUID().uuidString.prefix(4))")
        routine.ownership = .account
        routine.ownerAccountID = account
        context.insert(routine)
        let edited = Date(timeIntervalSince1970: 1_800_000_123.375)
        let bench = Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 8, restSeconds: 120, exerciseId: "bench_press")
        let row = Step(routineId: routine.id, order: 1, title: "ロウ", sets: 3, repsTarget: 10, restSeconds: 90, exerciseId: "seated_row")
        for step in [bench, row] { step.ownerAccountID = account; step.updatedAt = edited; context.insert(step) }
        let session = Session(routineId: routine.id, dayDate: Date(timeIntervalSince1970: 1_799_971_200),
                              startedAt: Date(timeIntervalSince1970: 1_800_000_000), endedAt: Date(timeIntervalSince1970: 1_800_001_800),
                              status: .completed, totalSeconds: 1800, ownerAccountID: account)
        session.id = sessionID
        context.insert(session)
        for (index, step) in [bench, bench, row].enumerated() {
            context.insert(StepResult(sessionId: session.id, stepId: step.id, setIndex: index, done: true, actualReps: 8,
                                      ownerAccountID: account, weightKg: 60 + Double(index) * 2.5, plannedSetsAtExecution: step.sets,
                                      exerciseIdAtExecution: step.exerciseId, exerciseTitleAtExecution: step.title))
        }
        try context.save()
        return (routine, session)
    }

    private static func count<T: PersistentModel>(_ type: T.Type, _ context: ModelContext) throws -> Int {
        try context.fetchCount(FetchDescriptor<T>())
    }

    // MARK: Worker unreachable, then back

    /// The Worker is down (nothing listens): every pass fails as offline,
    /// nothing is lost or marked synced, and the first pass once it is
    /// reachable again delivers everything exactly once.
    @Test(.enabled(if: LocalWorker.isDownAvailable, "no unreachable loopback URL configured"))
    func anUnreachableWorkerKeepsEverythingAndTheNextPassDeliversItOnce() async throws {
        let account = UUID()
        let container = try WorkoutSyncTests.makeContainer()
        let journals = WorkoutSyncTests.journalStore()
        let down = try Self.device(account: account, token: LocalWorker.recoveryTokenA!, url: LocalWorker.downURL!,
                                   container: container, journals: journals)
        let (_, session) = try Self.seedTraining(down.context, account: account)

        #expect(await down.coordinator.syncNow() == .failed(.offline))
        // Recording goes on while the Worker is down.
        let logged = try #require(try down.context.fetch(FetchDescriptor<StepResult>()).first)
        down.context.insert(StepResult(sessionId: session.id, stepId: logged.stepId, setIndex: 3, done: true, actualReps: 5,
                                       ownerAccountID: account, weightKg: 40, plannedSetsAtExecution: logged.plannedSetsAtExecution,
                                       exerciseIdAtExecution: logged.exerciseIdAtExecution,
                                       exerciseTitleAtExecution: logged.exerciseTitleAtExecution))
        try down.context.save()
        #expect(await down.coordinator.syncNow() == .failed(.offline))
        #expect(!down.coordinator.status.isFullySynced && down.coordinator.status.lastSyncedAt == nil)
        #expect(down.coordinator.status.pending.unsynced > 0)
        #expect(try Self.count(StepResult.self, down.context) == 4)
        switch journals.load(for: account) {
        case .missing: break
        case let .loaded(journal): #expect(journal.cursor == 0 && journal.sessions.isEmpty && journal.stepResults.isEmpty)
        case .unreadable: Issue.record("journal unreadable")
        }

        // Same store and journal, the Worker reachable again.
        let up = try Self.device(account: account, token: LocalWorker.recoveryTokenA!, container: container, journals: journals)
        #expect(await up.coordinator.syncNow() == .completed)
        #expect(up.coordinator.status.isFullySynced)
        let other = try Self.device(account: account, token: LocalWorker.recoveryTokenB!)
        #expect(await other.coordinator.syncNow() == .completed)
        let sid = session.id
        #expect(try other.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }.count == 4)
        #expect(try other.context.fetch(FetchDescriptor<Routine>()).count == 1)
        // A second pass sends and duplicates nothing.
        #expect(await up.coordinator.syncNow() == .completed)
        #expect(await other.coordinator.syncNow() == .completed)
        #expect(try other.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }.count == 4)
    }

    /// A session the server no longer honours (signed out elsewhere,
    /// expired): nothing is sent, nothing local is touched, nothing reads as
    /// synced.
    @Test func aRefusedSessionKeepsEverythingLocal() async throws {
        let account = UUID()
        let refused = try Self.device(account: account, token: "not-a-session-\(UUID().uuidString)")
        try Self.seedTraining(refused.context, account: account)
        #expect(await refused.coordinator.syncNow() == .failed(.unauthorized))
        #expect(!refused.coordinator.status.isFullySynced && refused.coordinator.status.lastSyncedAt == nil)
        #expect(try Self.count(StepResult.self, refused.context) == 3)
        #expect(try Self.count(Routine.self, refused.context) == 1)
    }

    // MARK: Worker stopped and restarted

    /// Run with `WORKOUT_SYNC_RESTART_PHASE=write`, stop and restart the
    /// Worker on the same D1, then run with `read`: a reinstalled device
    /// still receives exactly what was acknowledged before the restart.
    @Test(.enabled(if: LocalWorker.restartPhase == "write" && LocalWorker.restartSessionID != nil, "restart phase write not requested"))
    func beforeARestartTheWorkerAcknowledgesAWorkout() async throws {
        let account = UUID()
        let a = try Self.device(account: account, token: LocalWorker.recoveryTokenA!)
        try Self.seedTraining(a.context, account: account, sessionID: LocalWorker.restartSessionID!)
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced)
    }

    @Test(.enabled(if: LocalWorker.restartPhase == "read" && LocalWorker.restartSessionID != nil, "restart phase read not requested"))
    func afterARestartAReinstalledDeviceReceivesTheWorkout() async throws {
        let sid = LocalWorker.restartSessionID!
        let fresh = try Self.device(account: UUID(), token: LocalWorker.recoveryTokenB!)
        #expect(await fresh.coordinator.syncNow() == .completed)
        let session = try #require(try fresh.context.fetch(FetchDescriptor<Session>()).first { $0.id == sid })
        #expect(session.totalSeconds == 1800 && session.status == .completed)
        let results = try fresh.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }
        #expect(results.map(\.weightKg).sorted { ($0 ?? 0) < ($1 ?? 0) } == [60, 62.5, 65])
        #expect(try fresh.context.fetch(FetchDescriptor<Routine>()).contains { $0.id == session.routineId })
    }

    // MARK: Reinstall, restore a backup, first sync

    private static func backup(_ container: ModelContainer, account: UUID) throws -> Data {
        let defaults = UserDefaults(suiteName: "WorkoutSyncLocalRecoveryTests-\(UUID().uuidString)")!
        return try LocalBackupExporter.data(context: ModelContext(container), scope: .account(account), defaults: defaults, now: .now)
    }

    /// Restores into `target` as the app does, with the app's stamping live
    /// for that store (the host app's own observer covers only its store).
    private static func restore(_ envelope: BackupEnvelope, into target: ModelContainer, account: UUID) throws {
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: nil, queue: nil) { note in
            guard let saving = note.object as? ModelContext, saving.container === target, Thread.isMainThread else { return }
            MainActor.assumeIsolated { RoutineStamping.stamp(saving, scope: .account(account), now: .now) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let defaults = UserDefaults(suiteName: "WorkoutSyncLocalRecoveryTests-\(UUID().uuidString)")!
        let safety = URL.temporaryDirectory.appending(path: "WorkoutSyncLocalRecoveryTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        _ = try LocalBackupRestore.apply(envelope, container: target, scope: .account(account), defaults: defaults, safetyDirectory: safety)
    }

    /// A synced device is backed up; the app is reinstalled (an empty store,
    /// no journal) and the file restored; the first sync agrees with the
    /// server — no conflict, nothing re-sent, nothing duplicated — and the
    /// other device sees no change.
    @Test func aReinstallRestoredFromABackupSyncsWithoutConflictOrDuplicates() async throws {
        let account = UUID()
        let a = try Self.device(account: account, token: LocalWorker.restoreTokenA!)
        let (_, session) = try Self.seedTraining(a.context, account: account)
        #expect(await a.coordinator.syncNow() == .completed)
        let file = try Self.backup(a.container, account: account)

        let reinstalled = try WorkoutSyncTests.makeContainer()
        try Self.restore(try LocalBackupCodec.decode(file), into: reinstalled, account: account)
        let c = try Self.device(account: account, token: LocalWorker.restoreTokenB!, container: reinstalled)
        #expect(await c.coordinator.syncNow() == .completed)
        #expect(c.coordinator.status.pending.conflicts == 0)
        #expect(c.coordinator.status.isFullySynced)
        let sid = session.id
        #expect(try c.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }.count == 3)
        #expect(try Self.count(Routine.self, c.context) == 1)
        #expect(try Self.count(Step.self, c.context) == 2)

        // The first device: nothing new, nothing in conflict.
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced && a.coordinator.status.pending.conflicts == 0)
        #expect(try a.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }.count == 3)

        // Another account sees none of it.
        let other = try Self.device(account: UUID(), token: LocalWorker.restoreTokenOther!)
        #expect(await other.coordinator.syncNow() == .completed)
        #expect(try other.context.fetch(FetchDescriptor<Session>()).contains { $0.id == sid } == false)
    }

    /// A file from a build before steps carried edit times. Its routine
    /// disagrees with the server's copy once (Docs/workout-sync-design.md
    /// §10); the user resolves it and nothing else is affected.
    @Test func aRestoreFromAnOldBackupConflictsAtMostOnceAndResolves() async throws {
        let account = UUID()
        let a = try Self.device(account: account, token: LocalWorker.oldBackupTokenA!)
        let (routine, session) = try Self.seedTraining(a.context, account: account)
        #expect(await a.coordinator.syncNow() == .completed)
        var envelope = try LocalBackupCodec.decode(try Self.backup(a.container, account: account))
        var payload = envelope.payload
        for index in payload.steps.indices { payload.steps[index].updatedAt = nil }
        let old = try LocalBackupCodec.encode(payload, owner: envelope.owner, createdAt: envelope.createdAt, appVersion: "1.1")
        envelope = try LocalBackupCodec.decode(old)

        let reinstalled = try WorkoutSyncTests.makeContainer()
        try Self.restore(envelope, into: reinstalled, account: account)
        let c = try Self.device(account: account, token: LocalWorker.oldBackupTokenB!, container: reinstalled)
        #expect(await c.coordinator.syncNow() == .completed)
        let conflicts = c.coordinator.status.pending.conflicts
        // Exactly the routine: its steps came back without edit times.
        #expect(conflicts == 1, "\(c.coordinator.status)")
        // The workouts agree regardless.
        let sid = session.id
        #expect(try c.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == sid }.count == 3)

        // Keeping the server's copy settles it, with no second conflict.
        #expect(c.coordinator.resolveAllConflicts(.useServer) == 0)
        #expect(await c.coordinator.syncNow() == .completed)
        #expect(c.coordinator.status.isFullySynced && c.coordinator.status.pending.conflicts == 0)
        #expect(await a.coordinator.syncNow() == .completed)
        #expect(a.coordinator.status.isFullySynced && a.coordinator.status.pending.conflicts == 0)
        let rid = routine.id
        let steps = try c.context.fetch(FetchDescriptor<Step>(predicate: #Predicate { $0.routineId == rid }))
        #expect(steps.map(\.title).sorted() == ["ベンチプレス", "ロウ"])
        #expect(try Self.count(Routine.self, c.context) == 1)
    }

    // MARK: Account deletion

    /// The account is deleted on the server: its sessions stop working at
    /// once, a pass after that is refused and changes nothing on the device,
    /// and another account's data is untouched. (That the D1 keeps no row of
    /// the deleted user is checked by the runner with SQL afterwards.)
    @Test func aDeletedAccountIsRefusedAndAnotherAccountIsUntouched() async throws {
        let account = UUID(), otherAccount = UUID()
        let a = try Self.device(account: account, token: LocalWorker.deleteTokenA!)
        let (_, session) = try Self.seedTraining(a.context, account: account)
        #expect(await a.coordinator.syncNow() == .completed)
        let other = try Self.device(account: otherAccount, token: LocalWorker.deleteTokenOther!)
        let (_, otherSession) = try Self.seedTraining(other.context, account: otherAccount)
        #expect(await other.coordinator.syncNow() == .completed)

        let accountAPI = PulseCueAccountAPIClient(configuration: PulseCueAPIConfiguration(baseURL: LocalWorker.url))
        let outcome = try await accountAPI.deleteAccount(sessionToken: LocalWorker.deleteTokenA!)
        #expect(outcome == .deleted)

        // Every session of the account is gone, the other device's too.
        #expect(await a.coordinator.syncNow() == .failed(.unauthorized))
        let b = try Self.device(account: account, token: LocalWorker.deleteTokenB!)
        #expect(await b.coordinator.syncNow() == .failed(.unauthorized))
        #expect(try Self.count(Session.self, b.context) == 0)
        // What the device holds is the device's: a refused pass deletes nothing.
        #expect(try a.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == session.id }.count == 3)

        // The other account still syncs and still has its own workout.
        let otherAgain = try Self.device(account: otherAccount, token: LocalWorker.deleteTokenOther!)
        #expect(await otherAgain.coordinator.syncNow() == .completed)
        let osid = otherSession.id
        #expect(try otherAgain.context.fetch(FetchDescriptor<StepResult>()).filter { $0.sessionId == osid }.count == 3)
        #expect(try otherAgain.context.fetch(FetchDescriptor<Session>()).contains { $0.id == session.id } == false)
    }
}
