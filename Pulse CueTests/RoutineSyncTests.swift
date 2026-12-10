//
//  RoutineSyncTests.swift
//  Pulse CueTests
//
//  The routine half of a sync pass (#306), against scripted answers. The
//  real Worker round trip is `WorkoutSyncLocalWorkerTests`.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

@MainActor
struct RoutineSyncTests {

    static let account = WorkoutSyncTests.account

    static func routine(_ context: ModelContext, owner: UUID? = account, ownership: RoutineOwnership? = .account,
                        origin: RoutineOrigin = .userSaved, steps: Int = 2) -> Routine {
        let routine = Routine(name: "胸の日", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                              updatedAt: Date(timeIntervalSince1970: 1_700_000_100), origin: origin)
        routine.ownership = ownership
        routine.ownerAccountID = owner
        context.insert(routine)
        for i in 0..<steps {
            let step = Step(routineId: routine.id, order: i, title: "種目\(i)", sets: 3, repsTarget: 8, restSeconds: 90)
            step.ownerAccountID = owner
            context.insert(step)
        }
        return routine
    }

    static func engine() -> WorkoutSyncEngine { WorkoutSyncEngine(accountID: account) }

    static func accept(_ plan: WorkoutSyncEngine.RoutinePushPlan, seq: Int) -> RoutineSyncUploadResponse {
        RoutineSyncUploadResponse(changeSeq: seq, routineSyncVersion: 1, revisionVersion: 1,
                                  accepted: plan.routines.map { .init(id: $0.record.id, changeSeq: seq) }, conflicts: [])
    }

    static func page(seq: Int, _ routines: [RoutineSyncRecord], more: Bool = false) -> RoutineSyncPullResponse {
        RoutineSyncPullResponse(changeSeq: seq, hasMore: more, routineSyncVersion: 1, revisionVersion: 1,
                                routines: routines.map { .init(record: $0, changeSeq: seq) })
    }

    static func syncedJournal(_ context: ModelContext, seq: Int = 5) throws -> WorkoutSyncJournal {
        var journal = WorkoutSyncJournal(accountID: account)
        let plan = try engine().routinePushPlan(journal: journal, in: context)
        try engine().applyRoutineUpload(accept(plan, seq: seq), sent: .init(routines: plan.routines), journal: &journal, in: context)
        return journal
    }

    static func steps(_ context: ModelContext, of id: UUID) throws -> [Step] {
        try context.fetch(FetchDescriptor<Step>()).filter { $0.routineId == id }.sorted { $0.order < $1.order }
    }

    // MARK: - Push

    @Test func sendsOnlyThisAccountsRoutinesWithEveryStepField() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let mine = Self.routine(context)
        let group = UUID()
        let mySteps = try Self.steps(context, of: mine.id)
        mySteps[0].supersetGroupId = group; mySteps[1].supersetGroupId = group
        mySteps[0].isWarmup = true; mySteps[0].note = "軽く"; mySteps[1].exerciseId = "bench_press"
        _ = Self.routine(context, owner: nil, ownership: .guest)
        _ = Self.routine(context, owner: nil, ownership: .undetermined)
        _ = Self.routine(context, owner: nil, ownership: nil)
        _ = Self.routine(context, owner: UUID(), ownership: .account)
        let hidden = Self.routine(context, origin: .freeWorkout, steps: 1)

        let plan = try Self.engine().routinePushPlan(journal: WorkoutSyncJournal(accountID: Self.account), in: context)
        #expect(Set(plan.routines.map(\.record.id)) == [mine.id.uuidString, hidden.id.uuidString])
        #expect(plan.routines.allSatisfy { $0.baseChangeSeq == nil })
        let sent = try #require(plan.routines.first { $0.record.id == mine.id.uuidString }?.record)
        #expect(sent.steps?.map(\.supersetGroupId) == [group.uuidString, group.uuidString])
        #expect(sent.steps?.first?.isWarmup == true && sent.steps?.first?.note == "軽く")
        #expect(sent.steps?.last?.exerciseId == "bench_press")
        #expect(plan.routines.first { $0.record.id == hidden.id.uuidString }?.record.origin == "freeWorkout")
    }

    @Test func anEditAfterTheAckIsSentOnItsRevisionAsOneRecord() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let routine = Self.routine(context, steps: 3)
        let journal = try Self.syncedJournal(context, seq: 4)
        #expect(try Self.engine().routinePushPlan(journal: journal, in: context).routines.isEmpty)
        // Reorder and make a superset: one record, one revision.
        let steps = try Self.steps(context, of: routine.id)
        steps[0].order = 2; steps[2].order = 0
        let group = UUID(); steps[1].supersetGroupId = group; steps[2].supersetGroupId = group
        let plan = try Self.engine().routinePushPlan(journal: journal, in: context)
        #expect(plan.routines.count == 1 && plan.routines[0].baseChangeSeq == 4)
        #expect(plan.routines[0].record.steps?.map(\.id) == [steps[2], steps[1], steps[0]].map(\.id.uuidString))
    }

    @Test func aRoutineAnInProgressWorkoutRunsOnIsNotSent() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let routine = Self.routine(context, origin: .freeWorkout)
        context.insert(Session(routineId: routine.id, dayDate: Date(), status: .inProgress, ownerAccountID: Self.account))
        #expect(try Self.engine().routinePushPlan(journal: WorkoutSyncJournal(accountID: Self.account), in: context).routines.isEmpty)
    }

    @Test func aDeletedRoutineIsQueuedInTheSameSaveAndSentAsATombstone() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let routine = Self.routine(context)
        let guestRoutine = Self.routine(context, owner: nil, ownership: .guest)
        var journal = try Self.syncedJournal(context, seq: 3)
        let id = routine.id
        for step in try Self.steps(context, of: id) { context.delete(step) }
        context.delete(routine)
        context.delete(guestRoutine)
        RoutineStamping.stamp(context, scope: .account(Self.account), now: Date())
        let plan = try Self.engine().routinePushPlan(journal: journal, in: context)
        #expect(plan.routines.map(\.record.deleted) == [true])
        #expect(plan.routines.map(\.baseChangeSeq) == [3])
        try Self.engine().applyRoutineUpload(Self.accept(plan, seq: 6), sent: .init(routines: plan.routines), journal: &journal, in: context)
        #expect(try AccountScopedSyncStore().isTombstoned(.routine, id, for: Self.account, in: context))
        #expect(try Self.engine().routinePushPlan(journal: journal, in: context).routines.isEmpty)
    }

    /// The hook queues the delete from inside `willSave`; what it inserts
    /// there must be part of that same save.
    @Test func aDeleteQueuedDuringWillSaveIsPersistedWithTheDeletion() throws {
        let container = try WorkoutSyncTests.makeContainer()
        let c = ModelContext(container)
        let routine = Self.routine(c, steps: 0)
        let id = routine.id
        try RoutineStamping.withoutStamping { try c.save() }
        let token = NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: c, queue: nil) { _ in
            MainActor.assumeIsolated { RoutineStamping.stamp(c, scope: .account(Self.account), now: Date()) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        c.delete(routine)
        try c.save()
        let fresh = ModelContext(container)
        #expect(try fresh.fetchCount(FetchDescriptor<Routine>()) == 0)
        let queued = try fresh.fetch(FetchDescriptor<SyncOutboxItem>())
        #expect(queued.count == 1)
        #expect(queued.first?.entityType == .routine && queued.first?.entityID == id && queued.first?.mutation == .delete)
    }

    // MARK: - Pull

    static func serverRoutine(_ id: UUID = UUID(), name: String = "リモート", origin: String = "userSaved",
                              steps: [RoutineSyncStepRecord]) -> RoutineSyncRecord {
        RoutineSyncRecord(id: id.uuidString, name: name, origin: origin, isPinned: true, createdAt: 1_700_000_000,
                          updatedAt: 1_700_000_900, steps: steps, deleted: false)
    }

    static func serverStep(_ id: UUID = UUID(), order: Int, group: UUID? = nil) -> RoutineSyncStepRecord {
        RoutineSyncStepRecord(id: id.uuidString, order: order, title: "種目\(order)", sets: 4, repsTarget: 6, restSeconds: 120,
                              note: "n\(order)", isWarmup: order == 0, exerciseId: "bench_press",
                              supersetGroupId: group?.uuidString, updatedAt: 1_700_000_800)
    }

    @Test func restoresARoutineWithItsStepsSupersetAndHiddenOrigin() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let id = UUID(), group = UUID()
        let server = Self.serverRoutine(id, origin: "freeWorkout",
                                        steps: [Self.serverStep(order: 0), Self.serverStep(order: 1, group: group), Self.serverStep(order: 2, group: group)])
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let summary = try Self.engine().applyRoutinePull(Self.page(seq: 7, [server]), journal: &journal, in: context)
        #expect(summary.created == 1)
        let routine = try #require(try context.fetch(FetchDescriptor<Routine>()).first { $0.id == id })
        #expect(routine.origin == .freeWorkout && routine.isPinned && routine.name == "リモート")
        #expect(routine.ownership == .account && routine.ownerAccountID == Self.account)
        let steps = try Self.steps(context, of: id)
        #expect(steps.map(\.supersetGroupId) == [nil, group, group])
        #expect(steps.allSatisfy { $0.ownerAccountID == Self.account && $0.sets == 4 && $0.restSeconds == 120 })
        #expect(steps.first?.isWarmup == true && steps.first?.updatedAt == Date(timeIntervalSince1970: 1_700_000_800))
        // Restored as the server holds it: nothing left to send.
        #expect(try Self.engine().routinePushPlan(journal: journal, in: context).routines.isEmpty)
    }

    @Test func aCleanRoutineTakesTheServerEditAndKeepsItsLocalPlanLinkAndHistory() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let routine = Self.routine(context, steps: 2)
        let plan = UUID()
        routine.savedTrainingPlanId = plan; routine.planDayIndex = 1
        var journal = try Self.syncedJournal(context, seq: 2)
        let removed = try Self.steps(context, of: routine.id)[1]
        let session = Session(routineId: routine.id, dayDate: Date(), status: .completed, ownerAccountID: Self.account)
        context.insert(session)
        let result = StepResult(sessionId: session.id, stepId: removed.id, setIndex: 0, done: true, actualReps: 8,
                                ownerAccountID: Self.account, weightKg: 70, plannedSetsAtExecution: 3,
                                exerciseIdAtExecution: "row", exerciseTitleAtExecution: "ロウ")
        context.insert(result)
        var server = try #require(journal.routines[routine.id.uuidString]?.acked)
        server.name = "編集済み"
        server.steps = [server.steps![0]] // the second step removed elsewhere
        _ = try Self.engine().applyRoutinePull(Self.page(seq: 9, [server]), journal: &journal, in: context)
        #expect(routine.name == "編集済み")
        #expect(try Self.steps(context, of: routine.id).count == 1)
        #expect(routine.savedTrainingPlanId == plan && routine.planDayIndex == 1)
        // The set recorded on the removed step is untouched.
        #expect(result.stepId == removed.id && result.weightKg == 70 && result.exerciseTitleAtExecution == "ロウ")
        #expect(try context.fetchCount(FetchDescriptor<StepResult>()) == 1)
    }

    @Test func aStaleLocalEditIsAConflictKeptLocallyAndResolvedOnTheServersRevision() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let routine = Self.routine(context)
        var journal = try Self.syncedJournal(context, seq: 2)
        routine.name = "この端末の編集"
        var server = try #require(journal.routines[routine.id.uuidString]?.acked)
        server.name = "別端末の編集"
        let summary = try Self.engine().applyRoutinePull(Self.page(seq: 5, [server]), journal: &journal, in: context)
        #expect(summary.conflicts == 1 && routine.name == "この端末の編集")
        #expect(try Self.engine().routinePushPlan(journal: journal, in: context).routines.isEmpty)
        try Self.engine().resolveRoutine(routine.id.uuidString, .useLocal, journal: &journal, in: context)
        let plan = try Self.engine().routinePushPlan(journal: journal, in: context)
        #expect(plan.routines.map(\.baseChangeSeq) == [5] && plan.routines.first?.record.name == "この端末の編集")
    }

    @Test func aPulledChangeToARoutineInUseWaitsUntilTheWorkoutEnds() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let routine = Self.routine(context, steps: 2)
        var journal = try Self.syncedJournal(context, seq: 2)
        let group = UUID()
        let running = Session(routineId: routine.id, dayDate: Date(), status: .inProgress, ownerAccountID: Self.account)
        context.insert(running)
        var server = try #require(journal.routines[routine.id.uuidString]?.acked)
        server.steps = server.steps!.map { var s = $0; s.supersetGroupId = group.uuidString; return s }
        _ = try Self.engine().applyRoutinePull(Self.page(seq: 6, [server]), journal: &journal, in: context)
        #expect(try Self.steps(context, of: routine.id).allSatisfy { $0.supersetGroupId == nil })
        #expect(journal.unresolvedRoutines[routine.id.uuidString]?.reason == "inProgress")
        // Workout over: the next page (even an empty one) applies it.
        running.status = .completed
        _ = try Self.engine().applyRoutinePull(Self.page(seq: 6, []), journal: &journal, in: context)
        #expect(try Self.steps(context, of: routine.id).allSatisfy { $0.supersetGroupId == group })
        #expect(journal.unresolvedRoutines.isEmpty && journal.routines[routine.id.uuidString]?.changeSeq == 6)
    }

    @Test func aTombstoneDeletesACleanRoutineButNeverItsHistory() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let routine = Self.routine(context, steps: 1)
        var journal = try Self.syncedJournal(context, seq: 2)
        let step = try Self.steps(context, of: routine.id)[0]
        let session = Session(routineId: routine.id, dayDate: Date(), status: .completed, ownerAccountID: Self.account)
        context.insert(session)
        context.insert(StepResult(sessionId: session.id, stepId: step.id, setIndex: 0, done: true, actualReps: 5, ownerAccountID: Self.account))
        let tomb = RoutineSyncRecord(id: routine.id.uuidString, name: nil, origin: nil, isPinned: nil, createdAt: nil,
                                     updatedAt: nil, steps: nil, deleted: true)
        _ = try Self.engine().applyRoutinePull(Self.page(seq: 8, [tomb]), journal: &journal, in: context)
        #expect(try context.fetchCount(FetchDescriptor<Routine>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<Step>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<Session>()) == 1)
        #expect(try context.fetch(FetchDescriptor<StepResult>()).first?.actualReps == 5)
    }

    @Test func aRoutineThatCannotBeRestoredExactlyIsKeptUnresolvedNotGuessed() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let other = Self.routine(context, steps: 1)
        let taken = try Self.steps(context, of: other.id)[0].id
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let unknownOrigin = Self.serverRoutine(origin: "laterKind", steps: [])
        let stolenStep = Self.serverRoutine(steps: [Self.serverStep(taken, order: 0)])
        _ = try Self.engine().applyRoutinePull(Self.page(seq: 3, [unknownOrigin, stolenStep]), journal: &journal, in: context)
        #expect(journal.unresolvedRoutines[unknownOrigin.id]?.reason == "fields")
        #expect(journal.unresolvedRoutines[stolenStep.id]?.reason == "stepCollision")
        #expect(try context.fetchCount(FetchDescriptor<Routine>()) == 1)
        #expect(try Self.steps(context, of: other.id).first?.id == taken)
    }

    @Test func aPulledIdOfAGuestOrUndeterminedRoutineIsNeverApplied() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let guest = Self.routine(context, owner: nil, ownership: .guest)
        let unclear = Self.routine(context, owner: nil, ownership: .undetermined)
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let summary = try Self.engine().applyRoutinePull(
            Self.page(seq: 3, [Self.serverRoutine(guest.id, steps: []), Self.serverRoutine(unclear.id, steps: [])]),
            journal: &journal, in: context)
        #expect(summary.foreignCollisions == 2)
        #expect(guest.name == "胸の日" && unclear.name == "胸の日")
    }

    // MARK: - Guest adoption

    @Test func adoptionTakesGuestRoutinesButNeverUndeterminedOnesAndUndoesOnFailure() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let guest = Self.routine(context, owner: nil, ownership: .guest)
        let unclear = Self.routine(context, owner: nil, ownership: .undetermined)
        try context.save()
        struct Boom: Error {}
        #expect(throws: Boom.self) {
            try AccountLocalDataAdoptionStore(commit: { _ in throw Boom() })
                .adoptGuestData(workout: true, health: false, for: Self.account, in: context)
        }
        #expect(guest.ownership == .guest && guest.ownerAccountID == nil)
        #expect(try Self.steps(context, of: guest.id).allSatisfy { $0.ownerAccountID == nil })

        let summary = try AccountLocalDataAdoptionStore().adoptGuestData(workout: true, health: false, for: Self.account, in: context)
        #expect(summary.workout.adoptedRoutines == 1)
        #expect(guest.ownership == .account && guest.ownerAccountID == Self.account)
        #expect(try Self.steps(context, of: guest.id).allSatisfy { $0.ownerAccountID == Self.account })
        #expect(unclear.ownership == .undetermined && unclear.ownerAccountID == nil)
        let plan = try Self.engine().routinePushPlan(journal: WorkoutSyncJournal(accountID: Self.account), in: context)
        #expect(plan.routines.map(\.record.id) == [guest.id.uuidString])
    }

    // MARK: - Coordinator

    final class API: WorkoutSyncAPI {
        var routinesSupported = true
        var routineUploads: [RoutineSyncUploadRequest] = []
        var routinePages: [RoutineSyncPullResponse] = []

        func upload(_ request: WorkoutSyncUploadRequest, sessionToken: String) async throws -> WorkoutSyncUploadResponse {
            .init(changeSeq: 1, setMetadataVersion: 1, revisionVersion: 1,
                  accepted: .init(sessions: request.sessions.map { .init(id: $0.record.id, changeSeq: 1) },
                                  stepResults: request.stepResults.map { .init(id: $0.record.id, changeSeq: 1) }),
                  conflicts: .init(sessions: [], stepResults: []))
        }

        func pull(since: Int, sessionToken: String) async throws -> WorkoutSyncPullResponse {
            WorkoutSyncTests.page(seq: max(since, 1))
        }

        func uploadRoutines(_ request: RoutineSyncUploadRequest, sessionToken: String) async throws -> RoutineSyncUploadResponse {
            guard routinesSupported else { throw WorkoutSyncAPIError.rejected(status: 404, code: nil) }
            if !request.routines.isEmpty { routineUploads.append(request) }
            return .init(changeSeq: 10, routineSyncVersion: 1, revisionVersion: 1,
                         accepted: request.routines.map { .init(id: $0.record.id, changeSeq: 10) }, conflicts: [])
        }

        func pullRoutines(since: Int, sessionToken: String) async throws -> RoutineSyncPullResponse {
            guard routinesSupported else { throw WorkoutSyncAPIError.rejected(status: 404, code: nil) }
            return routinePages.isEmpty ? RoutineSyncTests.page(seq: max(since, 10), []) : routinePages.removeFirst()
        }
    }

    static func coordinator(_ container: ModelContainer, _ api: API) -> WorkoutSyncCoordinator {
        WorkoutSyncCoordinator(container: container, api: api, token: { "t" },
                               authority: WorkoutScopeAuthority(scope: .account(account)),
                               journals: WorkoutSyncTests.journalStore(), isEnabled: { true }, debounce: .seconds(3600))
    }

    @Test func aFullPassSendsAndPullsRoutinesBeforeWorkouts() async throws {
        let container = try WorkoutSyncTests.makeContainer()
        let routine = Self.routine(container.mainContext)
        let remote = Self.serverRoutine(steps: [Self.serverStep(order: 0)])
        try container.mainContext.save()
        let api = API()
        api.routinePages = [Self.page(seq: 11, [remote])]
        let c = Self.coordinator(container, api)
        #expect(await c.syncNow() == .completed)
        #expect(api.routineUploads.flatMap(\.routines).map(\.record.id) == [routine.id.uuidString])
        #expect(try container.mainContext.fetch(FetchDescriptor<Routine>()).contains { $0.id.uuidString == remote.id })
        #expect(c.status.isFullySynced)
        // The restored step keeps the server's time: saving did not restamp it.
        let restored = try #require(try container.mainContext.fetch(FetchDescriptor<Step>()).first { $0.id.uuidString == remote.steps?.first?.id })
        #expect(restored.updatedAt == Date(timeIntervalSince1970: 1_700_000_800))
    }

    @Test func aServerWithoutRoutineSyncStillSyncsWorkoutsAndNeverCallsRoutinesSynced() async throws {
        let container = try WorkoutSyncTests.makeContainer()
        _ = Self.routine(container.mainContext)
        try container.mainContext.save()
        let api = API()
        api.routinesSupported = false
        let c = Self.coordinator(container, api)
        #expect(await c.syncNow() == .completed)
        #expect(c.status.pending.unsynced == 1)
        #expect(!c.status.isFullySynced)
    }

    @Test func undeterminedRoutinesAreShownButDoNotBlockSynced() async throws {
        let container = try WorkoutSyncTests.makeContainer()
        _ = Self.routine(container.mainContext, owner: nil, ownership: .undetermined)
        try container.mainContext.save()
        let c = Self.coordinator(container, API())
        #expect(await c.syncNow() == .completed)
        #expect(c.status.pending.ownerUndetermined == 1)
        #expect(c.status.isFullySynced)
        #expect(WorkoutSyncStatusView.summary(c.status).contains("所有者が未確定のルーティン 1件は同期しません"))
    }
}
