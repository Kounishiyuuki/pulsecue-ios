//
//  WorkoutSyncLocalWorkerTests.swift
//  Pulse CueTests
//
//  The real client against a real Worker and D1, both local. Two "devices"
//  are two in-memory stores with their own journals, signed in to the same
//  account with different sessions; a third token is another account.
//
//  Runs only when the local Worker's address and tokens are passed in
//  (TEST_RUNNER_WORKOUT_SYNC_LOCAL_URL / _TOKEN_A / _TOKEN_B / _TOKEN_OTHER);
//  otherwise every test here is skipped. It is never pointed anywhere else.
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
    /// Loopback only, so this suite cannot reach a deployed server.
    static var isAvailable: Bool {
        guard let host = url?.host, ["127.0.0.1", "localhost"].contains(host) else { return false }
        return tokenA != nil && tokenB != nil && tokenOther != nil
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
}
