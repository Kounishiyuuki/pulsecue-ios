//
//  WorkoutSyncTests.swift
//  Pulse CueTests
//
//  Workout sync client: wire format, journal, push/pull decisions, conflict
//  handling, crash windows, and the coordinator's scope and capability gates.
//  The API here is a scripted double; a real round trip through a local
//  Worker is `WorkoutSyncLocalWorkerTests`.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

@MainActor
struct WorkoutSyncTests {

    // MARK: - Fixture

    static let account = UUID()
    static let other = UUID()

    static func makeContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
    }

    static func journalStore() -> WorkoutSyncJournalStore {
        WorkoutSyncJournalStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkoutSyncTests-\(UUID().uuidString)", isDirectory: true))
    }

    @discardableResult
    static func session(_ context: ModelContext, owner: UUID? = account, status: SessionStatus = .completed,
                        start: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> Session {
        let s = Session(routineId: UUID(), dayDate: Date(timeIntervalSince1970: 1_799_971_200), startedAt: start,
                        endedAt: start.addingTimeInterval(1800), status: status, totalSeconds: 1800, ownerAccountID: owner)
        context.insert(s)
        return s
    }

    @discardableResult
    static func result(_ context: ModelContext, _ session: Session, index: Int = 0, reps: Int? = 8,
                       owner: UUID? = account, configure: (StepResult) -> Void = { _ in }) -> StepResult {
        let r = StepResult(sessionId: session.id, stepId: UUID(), setIndex: index, done: true, actualReps: reps,
                           ownerAccountID: owner, weightKg: 60, plannedSetsAtExecution: 3,
                           exerciseIdAtExecution: "bench_press", exerciseTitleAtExecution: "ベンチプレス")
        configure(r)
        context.insert(r)
        return r
    }

    static func engine(_ id: UUID = account) -> WorkoutSyncEngine { WorkoutSyncEngine(accountID: id) }

    static func accept(_ plan: WorkoutSyncEngine.PushPlan, seq: Int) -> WorkoutSyncUploadResponse {
        WorkoutSyncUploadResponse(
            changeSeq: seq, setMetadataVersion: 1, revisionVersion: 1,
            accepted: .init(sessions: plan.sessions.map { .init(id: $0.record.id, changeSeq: seq) },
                            stepResults: plan.stepResults.map { .init(id: $0.record.id, changeSeq: seq) }),
            conflicts: .init(sessions: [], stepResults: [])
        )
    }

    static func request(_ plan: WorkoutSyncEngine.PushPlan) -> WorkoutSyncUploadRequest {
        WorkoutSyncUploadRequest(sessions: plan.sessions, stepResults: plan.stepResults)
    }

    static func page(seq: Int, more: Bool = false, sessions: [WorkoutSyncSessionRecord] = [],
                     results: [WorkoutSyncStepResultRecord] = [], versions: Bool = true) -> WorkoutSyncPullResponse {
        WorkoutSyncPullResponse(changeSeq: seq, hasMore: more,
                                setMetadataVersion: versions ? 1 : nil, revisionVersion: versions ? 1 : nil,
                                sessions: sessions.map { .init(record: $0, changeSeq: seq) },
                                stepResults: results.map { .init(record: $0, changeSeq: seq) })
    }

    static func serverSession(_ id: UUID = UUID()) -> WorkoutSyncSessionRecord {
        WorkoutSyncSessionRecord(id: id.uuidString, startedAt: 1_800_000_000, endedAt: 1_800_001_800, title: nil,
                                 routineId: UUID().uuidString, dayDate: 1_799_971_200, status: "completed",
                                 totalSeconds: 1800, deleted: false)
    }

    static func serverResult(_ id: UUID = UUID(), session: String, index: Int = 0,
                             configure: (inout WorkoutSyncStepResultRecord) -> Void = { _ in }) -> WorkoutSyncStepResultRecord {
        var r = WorkoutSyncStepResultRecord(
            id: id.uuidString, sessionId: session, exerciseName: "ベンチプレス", orderIndex: index, reps: 8, weightKg: 60,
            durationSeconds: nil, completedAt: nil, repsInReserve: 2, setType: nil, dropParentResultId: nil,
            supersetGroupIdAtExecution: nil, supersetPositionAtExecution: nil, stepId: UUID().uuidString,
            setIndex: index, done: true, memo: nil, plannedSetsAtExecution: 3, exerciseIdAtExecution: "bench_press",
            deleted: false)
        configure(&r)
        return r
    }

    /// Push everything and acknowledge it, as a clean starting point.
    static func syncedJournal(_ context: ModelContext, seq: Int = 5) throws -> WorkoutSyncJournal {
        var journal = WorkoutSyncJournal(accountID: account)
        let plan = try engine().pushPlan(journal: journal, in: context)
        try engine().applyUpload(accept(plan, seq: seq), sent: request(plan), journal: &journal, in: context)
        return journal
    }

    // MARK: - Wire

    @Test func encodesEveryFieldIncludingNullAndTheBase() throws {
        let record = Self.serverResult(session: UUID().uuidString)
        let data = try JSONEncoder().encode(WorkoutSyncConditional(record: record, baseChangeSeq: nil))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["memo", "setType", "dropParentResultId", "supersetGroupIdAtExecution", "durationSeconds", "completedAt", "baseChangeSeq"] {
            #expect(object.keys.contains(key), "\(key) must be sent as null, not left out")
            #expect(object[key] is NSNull)
        }
        #expect(object["repsInReserve"] as? Int == 2)
        #expect(object["done"] as? Bool == true)
    }

    @Test func decodesAPullPageAndAnUploadAnswer() throws {
        let pull = """
        {"changeSeq":9,"hasMore":true,"setMetadataVersion":1,"revisionVersion":1,
         "sessions":[{"id":"S","startedAt":1,"endedAt":null,"title":null,"routineId":"R","dayDate":2,"status":"completed","totalSeconds":3,"changeSeq":9,"deleted":false}],
         "stepResults":[{"id":"X","sessionId":"S","exerciseName":"n","orderIndex":0,"reps":null,"weightKg":null,"durationSeconds":null,"completedAt":null,"repsInReserve":null,"setType":"drop","dropParentResultId":"P","supersetGroupIdAtExecution":null,"supersetPositionAtExecution":null,"stepId":"T","setIndex":1,"done":false,"memo":null,"plannedSetsAtExecution":null,"exerciseIdAtExecution":null,"changeSeq":8,"deleted":true}]}
        """
        let page = try JSONDecoder().decode(WorkoutSyncPullResponse.self, from: Data(pull.utf8))
        #expect(page.hasMore)
        #expect(page.stepResults[0].changeSeq == 8)
        #expect(page.stepResults[0].record.deleted)
        #expect(page.stepResults[0].record.dropParentResultId == "P")
        let upload = """
        {"changeSeq":4,"sessions":0,"stepResults":0,"setMetadataVersion":1,"revisionVersion":1,
         "accepted":{"sessions":[],"stepResults":[{"id":"X","changeSeq":3}]},
         "conflicts":{"sessions":[{"id":"S","server":null}],"stepResults":[]}}
        """
        let answer = try JSONDecoder().decode(WorkoutSyncUploadResponse.self, from: Data(upload.utf8))
        #expect(answer.accepted?.stepResults == [.init(id: "X", changeSeq: 3)])
        #expect(answer.conflicts?.sessions.first?.server == nil)
    }

    @Test func anOlderServerIsNotSupported() {
        #expect(WorkoutSyncCapability.isSupported(setMetadataVersion: 1, revisionVersion: 1))
        #expect(!WorkoutSyncCapability.isSupported(setMetadataVersion: 1, revisionVersion: nil))
        #expect(!WorkoutSyncCapability.isSupported(setMetadataVersion: nil, revisionVersion: 1))
    }

    // MARK: - Push

    @Test func sendsOnlyThisAccountsFinishedRecordsAsNew() throws {
        let context = ModelContext(try Self.makeContainer())
        let mine = Self.session(context)
        Self.result(context, mine)
        Self.session(context, owner: nil)                 // guest
        Self.session(context, owner: Self.other)          // another account
        Self.session(context, status: .inProgress)        // a draft
        let plan = try Self.engine().pushPlan(journal: WorkoutSyncJournal(accountID: Self.account), in: context)
        #expect(plan.sessions.map(\.record.id) == [mine.id.uuidString])
        #expect(plan.stepResults.count == 1)
        #expect(plan.sessions.allSatisfy { $0.baseChangeSeq == nil })
    }

    @Test func aRecordEditedAfterItsAckIsSentOnItsRevision() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        let journal = try Self.syncedJournal(context, seq: 7)
        #expect(try Self.engine().pushPlan(journal: journal, in: context).isEmpty)
        // Any write path — here a History-style edit — is picked up by content.
        r.actualReps = 9
        r.memo = "フォーム良好"
        let plan = try Self.engine().pushPlan(journal: journal, in: context)
        #expect(plan.stepResults.map(\.baseChangeSeq) == [7])
        #expect(plan.stepResults.first?.record.memo == "フォーム良好")
        #expect(plan.sessions.isEmpty)
    }

    @Test func batchesStayWithinTheLimitWithSessionsFirst() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        for i in 0..<600 { Self.result(context, s, index: i) }
        let batches = try Self.engine().pushPlan(journal: WorkoutSyncJournal(accountID: Self.account), in: context).batches()
        #expect(batches.map { $0.sessions.count + $0.stepResults.count } == [500, 101])
        #expect(batches[0].sessions.count == 1)
    }

    @Test func aRecordThatTheServerWouldRefuseIsHeldBackNotSent() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        Self.result(context, s) { $0.repsInReserve = 7 }
        Self.result(context, s, index: 1)
        let engine = Self.engine()
        let journal = WorkoutSyncJournal(accountID: Self.account)
        #expect(try engine.pushPlan(journal: journal, in: context).stepResults.count == 1)
        #expect(try engine.pending(journal: journal, in: context).unsendable == 1)
    }

    @Test func anEditDuringTheUploadStaysUnsynced() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let plan = try Self.engine().pushPlan(journal: journal, in: context)
        r.actualReps = 12                                   // while the request is in flight
        try Self.engine().applyUpload(Self.accept(plan, seq: 3), sent: Self.request(plan), journal: &journal, in: context)
        let next = try Self.engine().pushPlan(journal: journal, in: context)
        #expect(next.stepResults.map(\.record.reps) == [12])
        #expect(next.stepResults.map(\.baseChangeSeq) == [3])
    }

    @Test func anAnswerWithoutCapabilitiesAcknowledgesNothing() throws {
        let context = ModelContext(try Self.makeContainer())
        Self.result(context, Self.session(context))
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let plan = try Self.engine().pushPlan(journal: journal, in: context)
        var legacy = Self.accept(plan, seq: 3)
        legacy.revisionVersion = nil
        #expect(try Self.engine().applyUpload(legacy, sent: Self.request(plan), journal: &journal, in: context) == false)
        #expect(journal.sessions.isEmpty && journal.stepResults.isEmpty)
    }

    @Test func aConflictKeepsTheLocalRecordAndIsNotResent() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        var journal = try Self.syncedJournal(context, seq: 4)
        r.actualReps = 5
        let plan = try Self.engine().pushPlan(journal: journal, in: context)
        var server = try #require(journal.stepResults[r.id.uuidString]?.acked)
        server.reps = 11
        let answer = WorkoutSyncUploadResponse(
            changeSeq: 6, setMetadataVersion: 1, revisionVersion: 1,
            accepted: .init(sessions: [], stepResults: []),
            conflicts: .init(sessions: [], stepResults: [.init(id: r.id.uuidString, server: .init(record: server, changeSeq: 6))]))
        try Self.engine().applyUpload(answer, sent: Self.request(plan), journal: &journal, in: context)
        #expect(r.actualReps == 5)
        #expect(journal.conflictCount == 1)
        #expect(try Self.engine().pushPlan(journal: journal, in: context).isEmpty)
    }

    // MARK: - Pull

    @Test func restoresServerOnlyRecordsWithEveryFieldAndOwner() throws {
        let context = ModelContext(try Self.makeContainer())
        let sid = UUID()
        let parent = UUID()
        let group = UUID()
        let working = Self.serverResult(parent, session: sid.uuidString) { $0.supersetGroupIdAtExecution = group.uuidString; $0.supersetPositionAtExecution = 1 }
        let drop = Self.serverResult(session: sid.uuidString, index: 3) {
            $0.setType = "drop"; $0.dropParentResultId = parent.uuidString; $0.memo = "落とし"; $0.durationSeconds = 40
            $0.supersetGroupIdAtExecution = group.uuidString; $0.supersetPositionAtExecution = 1; $0.done = false
        }
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let summary = try Self.engine().applyPull(Self.page(seq: 3, sessions: [Self.serverSession(sid)], results: [working, drop]),
                                                  journal: &journal, in: context)
        #expect(summary.created == 3)
        let rows = try context.fetch(FetchDescriptor<StepResult>())
        let restored = try #require(rows.first { $0.id.uuidString == drop.id })
        #expect(restored.ownerAccountID == Self.account)
        #expect(restored.setTypeRaw == "drop")
        #expect(restored.dropParentResultId == parent)
        #expect(restored.supersetGroupIdAtExecution == group)
        #expect(restored.supersetPositionAtExecution == 1)
        #expect(restored.memo == "落とし")
        #expect(restored.actualDurationSeconds == 40)
        #expect(restored.done == false)
        #expect(restored.repsInReserve == 2)
        #expect(restored.exerciseTitleAtExecution == "ベンチプレス")
        #expect(restored.exerciseIdAtExecution == "bench_press")
        #expect(restored.plannedSetsAtExecution == 3)
        #expect(restored.setIndex == 3)
        let session = try #require(try context.fetch(FetchDescriptor<Session>()).first)
        #expect(session.status == .completed && session.totalSeconds == 1800 && session.ownerAccountID == Self.account)
        // Restored as acknowledged: nothing to send back.
        #expect(try Self.engine().pushPlan(journal: journal, in: context).isEmpty)
    }

    @Test func aChildBeforeItsSessionWaitsAndIsRestoredLater() throws {
        let context = ModelContext(try Self.makeContainer())
        let sid = UUID()
        var journal = WorkoutSyncJournal(accountID: Self.account)
        _ = try Self.engine().applyPull(Self.page(seq: 1, more: true, results: [Self.serverResult(session: sid.uuidString)]), journal: &journal, in: context)
        #expect(journal.unresolvedCount == 1)
        #expect(try context.fetchCount(FetchDescriptor<StepResult>()) == 0)
        _ = try Self.engine().applyPull(Self.page(seq: 2, sessions: [Self.serverSession(sid)]), journal: &journal, in: context)
        #expect(journal.unresolvedCount == 0)
        #expect(try context.fetchCount(FetchDescriptor<StepResult>()) == 1)
    }

    @Test func aRecordMissingWhatTheAppNeedsIsKeptUnresolvedNotGuessed() throws {
        let context = ModelContext(try Self.makeContainer())
        var legacy = Self.serverSession()
        legacy.routineId = nil
        var journal = WorkoutSyncJournal(accountID: Self.account)
        _ = try Self.engine().applyPull(Self.page(seq: 1, sessions: [legacy]), journal: &journal, in: context)
        #expect(try context.fetchCount(FetchDescriptor<Session>()) == 0)
        #expect(journal.unresolvedSessions[legacy.id] != nil)
    }

    @Test func aCleanLocalRecordTakesTheNewerServerVersion() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        var journal = try Self.syncedJournal(context, seq: 2)
        var newer = try #require(journal.stepResults[r.id.uuidString]?.acked)
        newer.reps = 10
        newer.repsInReserve = 1
        _ = try Self.engine().applyPull(Self.page(seq: 4, results: [newer]), journal: &journal, in: context)
        #expect(r.actualReps == 10 && r.repsInReserve == 1)
        #expect(journal.stepResults[r.id.uuidString]?.changeSeq == 4)
    }

    @Test func theSameIdWithDifferentContentAndUnsyncedLocalEditIsAConflict() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        var journal = try Self.syncedJournal(context, seq: 2)
        r.actualReps = 3                                    // local, unsynced
        var newer = try #require(journal.stepResults[r.id.uuidString]?.acked)
        newer.reps = 10
        let summary = try Self.engine().applyPull(Self.page(seq: 4, results: [newer]), journal: &journal, in: context)
        #expect(summary.conflicts == 1)
        #expect(r.actualReps == 3)
    }

    @Test func firstSyncNeverReplacesALocalRecordThatDiffers() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        var journal = WorkoutSyncJournal(accountID: Self.account)     // empty: first sync
        var server = try #require(WorkoutSyncEngine.record(for: r, stepTitles: [:]))
        server.reps = 99
        _ = try Self.engine().applyPull(Self.page(seq: 1, results: [server]), journal: &journal, in: context)
        #expect(r.actualReps == 8)
        #expect(journal.stepResults[r.id.uuidString]?.conflict != nil)
    }

    @Test func aPulledTombstoneDeletesACleanRecordAndConflictsWithAnEditedOne() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let clean = Self.result(context, s)
        let edited = Self.result(context, s, index: 1)
        var journal = try Self.syncedJournal(context, seq: 2)
        edited.actualReps = 1
        var t1 = try #require(journal.stepResults[clean.id.uuidString]?.acked); t1.deleted = true
        var t2 = try #require(journal.stepResults[edited.id.uuidString]?.acked); t2.deleted = true
        let cleanID = clean.id
        _ = try Self.engine().applyPull(Self.page(seq: 3, results: [t1, t2]), journal: &journal, in: context)
        #expect(try context.fetch(FetchDescriptor<StepResult>()).map(\.id) == [edited.id])
        #expect(try AccountScopedSyncStore().isTombstoned(.stepResult, cleanID, for: Self.account, in: context))
        #expect(journal.stepResults[edited.id.uuidString]?.conflict?.server?.deleted == true)
    }

    @Test func aPulledIdOwnedByAnotherAccountIsNeverApplied() throws {
        let context = ModelContext(try Self.makeContainer())
        let theirs = Self.session(context, owner: Self.other)
        var server = WorkoutSyncEngine.record(for: theirs)
        server.totalSeconds = 1
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let summary = try Self.engine().applyPull(Self.page(seq: 1, sessions: [server]), journal: &journal, in: context)
        #expect(summary.foreignCollisions == 1)
        #expect(theirs.totalSeconds == 1800 && theirs.ownerAccountID == Self.other)
    }

    @Test func reapplyingAPageAfterACrashBeforeTheJournalWriteChangesNothing() throws {
        let container = try Self.makeContainer()
        let context = ModelContext(container)
        let sid = UUID()
        let page = Self.page(seq: 3, sessions: [Self.serverSession(sid)], results: [Self.serverResult(session: sid.uuidString)])
        var lost = WorkoutSyncJournal(accountID: Self.account)
        _ = try Self.engine().applyPull(page, journal: &lost, in: context)
        try context.save()                                  // SwiftData saved; the journal write never happened
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let again = try Self.engine().applyPull(page, journal: &journal, in: ModelContext(container))
        #expect(again.created == 0 && again.conflicts == 0)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<StepResult>()) == 1)
    }

    // MARK: - Deletes

    @Test func aQueuedDeleteIsSentOnItsRevisionAndBecomesATombstone() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        var journal = try Self.syncedJournal(context, seq: 2)
        let id = r.id
        try AccountScopedSyncStore().recordStepResultMutation(.delete, r, for: Self.account, in: context)
        context.delete(r)                                   // same save as the queued delete
        try context.save()
        let plan = try Self.engine().pushPlan(journal: journal, in: context)
        #expect(plan.stepResults.map(\.record.deleted) == [true])
        #expect(plan.stepResults.map(\.baseChangeSeq) == [2])
        try Self.engine().applyUpload(Self.accept(plan, seq: 3), sent: Self.request(plan), journal: &journal, in: context)
        #expect(try AccountScopedSyncStore().isTombstoned(.stepResult, id, for: Self.account, in: context))
        #expect(try Self.engine().pushPlan(journal: journal, in: context).isEmpty)
    }

    @Test func aRecordMissingWithoutAQueuedDeleteIsNeverDeletedOnTheServer() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        let journal = try Self.syncedJournal(context, seq: 2)
        context.delete(r)
        try context.save()
        #expect(try Self.engine().pushPlan(journal: journal, in: context).isEmpty)
        #expect(try Self.engine().pending(journal: journal, in: context).missingLocally == 1)
    }

    // MARK: - Resolving

    @Test func keepingTheLocalRecordResendsItOnTheServersRevision() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        var journal = try Self.syncedJournal(context, seq: 2)
        r.actualReps = 3
        var newer = try #require(journal.stepResults[r.id.uuidString]?.acked); newer.reps = 10
        _ = try Self.engine().applyPull(Self.page(seq: 4, results: [newer]), journal: &journal, in: context)
        try Self.engine().resolveStepResult(r.id.uuidString, .useLocal, journal: &journal, in: context)
        let plan = try Self.engine().pushPlan(journal: journal, in: context)
        #expect(plan.stepResults.map(\.baseChangeSeq) == [4])
        #expect(plan.stepResults.map(\.record.reps) == [3])
    }

    @Test func usingTheServerRecordReplacesTheLocalOneAndATombstoneCannotBeKeptLocally() throws {
        let context = ModelContext(try Self.makeContainer())
        let s = Self.session(context)
        let r = Self.result(context, s)
        let gone = Self.result(context, s, index: 1)
        var journal = try Self.syncedJournal(context, seq: 2)
        r.actualReps = 3
        gone.actualReps = 4
        var newer = try #require(journal.stepResults[r.id.uuidString]?.acked); newer.reps = 10
        var tomb = try #require(journal.stepResults[gone.id.uuidString]?.acked); tomb.deleted = true
        _ = try Self.engine().applyPull(Self.page(seq: 4, results: [newer, tomb]), journal: &journal, in: context)
        try Self.engine().resolveStepResult(r.id.uuidString, .useServer, journal: &journal, in: context)
        #expect(r.actualReps == 10)
        #expect(throws: WorkoutSyncEngine.ResolveError.serverRecordDeleted) {
            try Self.engine().resolveStepResult(gone.id.uuidString, .useLocal, journal: &journal, in: context)
        }
        #expect(gone.actualReps == 4)
    }

    @Test func aPulledRecordIsAcknowledgedAsTheServerStoresItNotAsThisDeviceReadsIt() throws {
        let context = ModelContext(try Self.makeContainer())
        let sid = UUID()
        // An older upload: a title the app does not keep, and an order index
        // that is not the set index this device would send.
        var session = Self.serverSession(sid); session.title = "朝"
        let legacy = Self.serverResult(session: sid.uuidString) { $0.orderIndex = 7 }
        let current = Self.serverResult(session: sid.uuidString, index: 1)
        var journal = WorkoutSyncJournal(accountID: Self.account)
        _ = try Self.engine().applyPull(Self.page(seq: 3, sessions: [session], results: [legacy, current]),
                                        journal: &journal, in: context)
        let plan = try Self.engine().pushPlan(journal: journal, in: context)
        // The title alone never makes the session look edited...
        #expect(plan.sessions.isEmpty)
        // ...but the field the server does not hold as this device would is
        // unsynced, sent on the server's revision, not taken as stored.
        #expect(plan.stepResults.map(\.record.id) == [legacy.id])
        #expect(plan.stepResults.map(\.baseChangeSeq) == [3])
    }

    // MARK: - Restored history without routines

    @Test func restoredRecordsWithoutTheirRoutineFeedPreviousPerformanceAndProgress() throws {
        let context = ModelContext(try Self.makeContainer())
        let sid = UUID()
        let step = UUID().uuidString
        let rows = (0..<3).map { i in Self.serverResult(session: sid.uuidString, index: i) { $0.stepId = step; $0.reps = 10 - i } }
        var journal = WorkoutSyncJournal(accountID: Self.account)
        _ = try Self.engine().applyPull(Self.page(seq: 1, sessions: [Self.serverSession(sid)], results: rows), journal: &journal, in: context)
        // No Routine or Step exists on this device.
        #expect(try context.fetchCount(FetchDescriptor<Step>()) == 0)
        let sessions = try context.fetch(FetchDescriptor<Session>())
        let results = try context.fetch(FetchDescriptor<StepResult>())
        let previous = PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
                                                       steps: [], sessions: sessions, results: results)
        #expect(previous?.setReps == [10, 9, 8])
        let insights = WorkoutProgressQuery.exerciseInsights(steps: [], sessions: sessions, results: results)
        #expect(insights.map(\.exerciseId) == ["bench_press"])
    }

    // MARK: - Journal

    @Test func anUnreadableJournalIsNeverOverwritten() throws {
        let store = Self.journalStore()
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("{\"version\":99}".utf8).write(to: store.url(for: Self.account))
        #expect(store.load(for: Self.account) == .unreadable)
        #expect(throws: WorkoutSyncJournalStore.StoreError.unreadableJournal) { try store.journalForSync(accountID: Self.account) }
        #expect(try Data(contentsOf: store.url(for: Self.account)) == Data("{\"version\":99}".utf8))
    }

    @Test func aJournalRoundTripsPerAccount() throws {
        let store = Self.journalStore()
        var journal = WorkoutSyncJournal(accountID: Self.account)
        journal.cursor = 42
        try store.save(journal)
        #expect(store.load(for: Self.account) == .loaded(journal))
        #expect(store.load(for: Self.other) == .missing)
    }

    // MARK: - Coordinator

    final class ScriptedAPI: WorkoutSyncAPI {
        var uploads: [WorkoutSyncUploadRequest] = []
        var pulls: [Int] = []
        var probeVersions: (Int?, Int?) = (1, 1)
        var pages: [WorkoutSyncPullResponse] = []
        var onUpload: (() -> Void)?
        var failWith: WorkoutSyncAPIError?
        /// A current server has routine sync; with none to send, empty pages.
        var routinesSupported = true

        func uploadRoutines(_ request: RoutineSyncUploadRequest, sessionToken: String) async throws -> RoutineSyncUploadResponse {
            guard routinesSupported else { throw WorkoutSyncAPIError.rejected(status: 404, code: nil) }
            return .init(changeSeq: 1, routineSyncVersion: 1, revisionVersion: 1, accepted: [], conflicts: [])
        }

        func pullRoutines(since: Int, sessionToken: String) async throws -> RoutineSyncPullResponse {
            guard routinesSupported else { throw WorkoutSyncAPIError.rejected(status: 404, code: nil) }
            return .init(changeSeq: max(since, 1), hasMore: false, routineSyncVersion: 1, revisionVersion: 1, routines: [])
        }

        func upload(_ request: WorkoutSyncUploadRequest, sessionToken: String) async throws -> WorkoutSyncUploadResponse {
            if let failWith { throw failWith }
            onUpload?()
            if request.sessions.isEmpty && request.stepResults.isEmpty {
                return .init(changeSeq: 0, setMetadataVersion: probeVersions.0, revisionVersion: probeVersions.1,
                             accepted: .init(sessions: [], stepResults: []), conflicts: .init(sessions: [], stepResults: []))
            }
            uploads.append(request)
            let seq = uploads.count + 10
            return .init(changeSeq: seq, setMetadataVersion: 1, revisionVersion: 1,
                         accepted: .init(sessions: request.sessions.map { .init(id: $0.record.id, changeSeq: seq) },
                                         stepResults: request.stepResults.map { .init(id: $0.record.id, changeSeq: seq) }),
                         conflicts: .init(sessions: [], stepResults: []))
        }

        func pull(since: Int, sessionToken: String) async throws -> WorkoutSyncPullResponse {
            pulls.append(since)
            return pages.isEmpty ? WorkoutSyncTests.page(seq: max(since, 20)) : pages.removeFirst()
        }
    }

    static func coordinator(_ container: ModelContainer, _ api: ScriptedAPI, _ authority: WorkoutScopeAuthority,
                            journals: WorkoutSyncJournalStore, enabled: Bool = true) -> WorkoutSyncCoordinator {
        WorkoutSyncCoordinator(container: container, api: api, token: { "t" }, authority: authority,
                               journals: journals, isEnabled: { enabled }, debounce: .seconds(3600))
    }

    @Test func offByDefaultAndNothingIsSent() async throws {
        let api = ScriptedAPI()
        let c = Self.coordinator(try Self.makeContainer(), api, WorkoutScopeAuthority(scope: .account(Self.account)),
                                 journals: Self.journalStore(), enabled: false)
        #expect(await c.syncNow() == .skipped)
        #expect(api.uploads.isEmpty && api.pulls.isEmpty)
        #expect(!UserDefaults.standard.bool(forKey: WorkoutSyncFeature.enabledKey))
    }

    @Test func aLaunchArgumentWinsOverTheDebugSwitchEitherWay() {
        #expect(WorkoutSyncFeature.resolve(launchValue: true, debugOverride: false))
        #expect(!WorkoutSyncFeature.resolve(launchValue: false, debugOverride: true))
        #expect(!WorkoutSyncFeature.resolve(launchValue: nil, debugOverride: false))
        // This test target builds DEBUG, where the saved switch applies.
        #expect(WorkoutSyncFeature.resolve(launchValue: nil, debugOverride: true))
    }

    @Test func theDebugSwitchIsSavedAndAPersistedGateKeyIsNotHonoured() throws {
        let suite = "WorkoutSyncFeatureTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try #require(UserDefaults(suiteName: suite))
        // Only a launch argument may set the gate key; a stored one is ignored.
        defaults.set(true, forKey: WorkoutSyncFeature.enabledKey)
        #expect(WorkoutSyncFeature.launchValue(defaults) == nil)
        #expect(!WorkoutSyncFeature.isEnabled(defaults))
        defaults.set(true, forKey: WorkoutSyncFeature.debugOverrideKey)
        // A fresh instance reads it back: it survives a relaunch.
        #expect(WorkoutSyncFeature.isEnabled(try #require(UserDefaults(suiteName: suite))))
        defaults.set(false, forKey: WorkoutSyncFeature.debugOverrideKey)
        #expect(!WorkoutSyncFeature.isEnabled(defaults))
    }

    @Test func anOlderServerGetsNoRecordsAndNothingCountsAsSynced() async throws {
        let container = try Self.makeContainer()
        let context = container.mainContext
        Self.result(context, Self.session(context))
        try context.save()
        let api = ScriptedAPI()
        api.probeVersions = (1, nil)
        let c = Self.coordinator(container, api, WorkoutScopeAuthority(scope: .account(Self.account)), journals: Self.journalStore())
        #expect(await c.syncNow() == .failed(.serverNotSupported))
        #expect(api.uploads.isEmpty)
        #expect(!c.status.isFullySynced)
        #expect(c.status.pending.unsynced == 2)
    }

    @Test func aFullPassUploadsPullsAndThenSaysSynced() async throws {
        let container = try Self.makeContainer()
        let context = container.mainContext
        Self.result(context, Self.session(context))
        try context.save()
        let api = ScriptedAPI()
        let journals = Self.journalStore()
        let c = Self.coordinator(container, api, WorkoutScopeAuthority(scope: .account(Self.account)), journals: journals)
        #expect(await c.syncNow() == .completed)
        #expect(api.uploads.count == 1)
        #expect(c.status.isFullySynced)
        guard case let .loaded(journal) = journals.load(for: Self.account) else { Issue.record("no journal"); return }
        #expect(journal.cursor == 20)
        // A second pass sends nothing and pulls from the saved cursor.
        #expect(await c.syncNow() == .completed)
        #expect(api.uploads.count == 1)
        #expect(api.pulls.last == 20)
    }

    @Test func aScopeChangeMidPassDiscardsTheAnswerEvenAToBToA() async throws {
        let container = try Self.makeContainer()
        let context = container.mainContext
        Self.result(context, Self.session(context))
        try context.save()
        let api = ScriptedAPI()
        let authority = WorkoutScopeAuthority(scope: .account(Self.account))
        let journals = Self.journalStore()
        var calls = 0
        api.onUpload = {
            calls += 1
            if calls == 2 {                                  // the real upload, not the probe
                authority.update(.account(Self.other))
                authority.update(.account(Self.account))
            }
        }
        let c = Self.coordinator(container, api, authority, journals: journals)
        #expect(await c.syncNow() == .scopeChanged)
        // Nothing of the workout acknowledged. (The routine phase before it
        // may have saved its own, empty, cursor.)
        switch journals.load(for: Self.account) {
        case .missing: break
        case let .loaded(journal):
            #expect(journal.sessions.isEmpty && journal.stepResults.isEmpty && journal.cursor == 0)
        default: Issue.record("journal unreadable")
        }
    }

    @Test func offlineFailsWithoutLosingAnything() async throws {
        let container = try Self.makeContainer()
        let context = container.mainContext
        Self.result(context, Self.session(context))
        try context.save()
        let api = ScriptedAPI()
        api.failWith = .unavailable
        let c = Self.coordinator(container, api, WorkoutScopeAuthority(scope: .account(Self.account)), journals: Self.journalStore())
        #expect(await c.syncNow() == .failed(.offline))
        #expect(c.status.pending.unsynced == 2)
        #expect(WorkoutSyncStatusView.summary(c.status).contains("未同期の変更 2件"))
    }

    /// The server's `SYNC_PAUSED` switch answers 503. It reads as paused —
    /// keep everything, back off, say so — never as a rejection or a sign-out.
    @Test func aPausedServerReadsAsPausedForPullAndUpload() async throws {
        let body = Data(#"{"error":{"code":"sync_paused","message":"Sync is temporarily paused."}}"#.utf8)
        let client = WorkoutSyncAPIClient(unvalidatedBaseURL: URL(string: "https://api.test/")!,
                                          transport: StubTransport(status: 503, body: body))
        await #expect(throws: WorkoutSyncAPIError.paused(retryAfterSeconds: nil)) {
            _ = try await client.pull(since: 0, sessionToken: "t")
        }
        await #expect(throws: WorkoutSyncAPIError.paused(retryAfterSeconds: nil)) {
            _ = try await client.upload(WorkoutSyncUploadRequest(sessions: [], stepResults: []), sessionToken: "t")
        }
    }

    @Test func aPageIsAppliedBeforeTheCursorMoves() async throws {
        let container = try Self.makeContainer()
        let sid = UUID()
        let api = ScriptedAPI()
        api.pages = [Self.page(seq: 5, more: true, sessions: [Self.serverSession(sid)]),
                     Self.page(seq: 9, results: [Self.serverResult(session: sid.uuidString)])]
        let journals = Self.journalStore()
        let c = Self.coordinator(container, api, WorkoutScopeAuthority(scope: .account(Self.account)), journals: journals)
        #expect(await c.syncNow() == .completed)
        #expect(api.pulls == [0, 5])
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<StepResult>()) == 1)
        guard case let .loaded(journal) = journals.load(for: Self.account) else { Issue.record("no journal"); return }
        #expect(journal.cursor == 9)
    }

    @Test func resolvingIsRefusedWhileAPassIsRunning() async throws {
        let container = try Self.makeContainer()
        let api = ScriptedAPI()
        let c = Self.coordinator(container, api, WorkoutScopeAuthority(scope: .account(Self.account)), journals: Self.journalStore())
        var refused: Int?
        api.onUpload = { refused = c.resolveAllConflicts(.useServer) }
        #expect(await c.syncNow() == .completed)
        #expect(refused == -1)
    }

    @Test func onlyTheConflictsTheUserWasShownAreResolved() async throws {
        let container = try Self.makeContainer()
        let context = container.mainContext
        let s = Self.session(context)
        let shown = Self.result(context, s)
        let later = Self.result(context, s, index: 1)
        var journal = try Self.syncedJournal(context, seq: 2)
        shown.actualReps = 3
        later.actualReps = 4
        var a = try #require(journal.stepResults[shown.id.uuidString]?.acked); a.reps = 10
        _ = try Self.engine().applyPull(Self.page(seq: 4, results: [a]), journal: &journal, in: context)
        let journals = Self.journalStore()
        try journals.save(journal)
        let c = Self.coordinator(container, ScriptedAPI(), WorkoutScopeAuthority(scope: .account(Self.account)), journals: journals)
        let seen = c.openConflicts()
        #expect(seen == ["r:" + shown.id.uuidString])
        // A second conflict arrives after the dialog opened.
        var b = try #require(journal.stepResults[later.id.uuidString]?.acked); b.reps = 11
        _ = try Self.engine().applyPull(Self.page(seq: 5, results: [b]), journal: &journal, in: context)
        try journals.save(journal)
        #expect(c.resolveAllConflicts(.useServer, shown: seen) == 0)
        #expect(shown.actualReps == 10)
        #expect(later.actualReps == 4)
        #expect(c.openConflicts() == ["r:" + later.id.uuidString])
    }

    @Test func guestRecordsAreSentOnlyAfterAdoption() throws {
        let context = ModelContext(try Self.makeContainer())
        let guest = Self.session(context, owner: nil)
        Self.result(context, guest, owner: nil)
        try context.save()
        let journal = WorkoutSyncJournal(accountID: Self.account)
        #expect(try Self.engine().pushPlan(journal: journal, in: context).isEmpty)
        try AccountScopedSyncStore().adoptGuestWorkoutData(for: Self.account, in: context)
        let plan = try Self.engine().pushPlan(journal: journal, in: context)
        #expect(plan.sessions.count == 1 && plan.stepResults.count == 1)
    }
}

/// What a pulled set's metadata reads as in History. A pulled record is
/// restored exactly as the server sent it; values the app could not have
/// recorded are read as absent, never guessed or clamped (#250, #256, #263,
/// #300).
@MainActor
struct PulledSetMetadataReadTests {
    private func restore(_ results: [WorkoutSyncStepResultRecord], session sid: UUID) throws -> (ModelContext, [StepResult]) {
        let (context, rows, _) = try restoreKeepingJournal(results, session: sid)
        return (context, rows)
    }

    private func restoreKeepingJournal(_ results: [WorkoutSyncStepResultRecord], session sid: UUID) throws
        -> (ModelContext, [StepResult], WorkoutSyncJournal) {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        var journal = WorkoutSyncJournal(accountID: WorkoutSyncTests.account)
        _ = try WorkoutSyncTests.engine().applyPull(
            WorkoutSyncTests.page(seq: 1, sessions: [WorkoutSyncTests.serverSession(sid)], results: results),
            journal: &journal, in: context)
        let rows = try context.fetch(FetchDescriptor<StepResult>())
        #expect(rows.count == results.count)
        return (context, rows, journal)
    }

    private func row(_ rows: [StepResult], _ record: WorkoutSyncStepResultRecord) throws -> StepResult {
        try #require(rows.first { $0.id.uuidString == record.id })
    }

    // #256

    @Test func everyRecordableRIRReadsBack() throws {
        let sid = UUID()
        let records = (0...4).map { value in WorkoutSyncTests.serverResult(session: sid.uuidString, index: value) { $0.repsInReserve = value } }
            + [WorkoutSyncTests.serverResult(session: sid.uuidString, index: 5) { $0.repsInReserve = nil }]
        let (_, rows) = try restore(records, session: sid)
        #expect(try records.map { try SessionHistoryPresentation.setRIRText(row(rows, $0)) }
                == ["RIR 0", "RIR 1", "RIR 2", "RIR 3", "RIR 4+", nil])
    }

    @Test func anRIRTheAppCannotRecordIsKeptAsSentButReadsAsNone() throws {
        let sid = UUID()
        let five = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 0) { $0.repsInReserve = 5 }
        let negative = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 1) { $0.repsInReserve = -1 }
        let (_, rows) = try restore([five, negative], session: sid)
        // The rest of the set is restored; only the RIR is unreadable.
        #expect(try row(rows, five).repsInReserve == 5 && row(rows, five).actualReps == 8)
        #expect(try SessionHistoryPresentation.setRIRText(row(rows, five)) == nil)
        #expect(try SessionHistoryPresentation.setRIRText(row(rows, negative)) == nil)
        #expect(try !SessionHistoryPresentation.setAccessibilityLabel(row(rows, five)).contains("RIR"))
    }

    @Test func aTimedOrSkippedSetNeverShowsAnRIRItWasSent() throws {
        let sid = UUID()
        let timed = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 0) {
            $0.exerciseIdAtExecution = "treadmill_warmup"; $0.exerciseName = "トレッドミルウォームアップ"; $0.reps = nil; $0.weightKg = nil
            $0.durationSeconds = 45; $0.repsInReserve = 2
        }
        let skipped = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 1) { $0.done = false; $0.repsInReserve = 1 }
        let (_, rows) = try restore([timed, skipped], session: sid)
        #expect(try SessionHistoryPresentation.setRIRText(row(rows, timed)) == nil)
        #expect(try SessionHistoryPresentation.setRIRText(row(rows, skipped)) == nil)
    }

    // #263

    @Test func aTimedSetSentAsAWarmupReadsAsAPlainSet() throws {
        let sid = UUID()
        let timed = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 0) {
            $0.exerciseIdAtExecution = "treadmill_warmup"; $0.exerciseName = "トレッドミルウォームアップ"; $0.reps = nil; $0.durationSeconds = 45
            $0.setType = "warmup"
        }
        let (_, rows) = try restore([timed], session: sid)
        let restored = try row(rows, timed)
        #expect(restored.setTypeRaw == "warmup")
        let groups = SessionHistoryPresentation.groupedResults(results: rows, steps: [])
        let labels = SessionHistoryPresentation.setLabels(try #require(groups.first))
        #expect(labels[restored.id] == .working(1))
    }

    @Test func aWarmupAndAnUnknownTypeRoundTripAsSentOnARepCountedSet() throws {
        let sid = UUID()
        let warmup = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 0) { $0.setType = "warmup" }
        let unknown = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 1) { $0.setType = "cluster" }
        let (context, rows, journal) = try restoreKeepingJournal([warmup, unknown], session: sid)
        #expect(try row(rows, warmup).setType == .warmup)
        #expect(try row(rows, unknown).setTypeRaw == "cluster" && row(rows, unknown).setType == .working)
        // Restored as acknowledged: an unknown kind is not rewritten and sent back.
        #expect(try WorkoutSyncTests.engine().pushPlan(journal: journal, in: context).stepResults.isEmpty)
    }

    // #250

    @Test func aTimedSetsDurationReadsBackAndASkippedOneShowsNoTime() throws {
        let sid = UUID()
        let legacy = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 0) {
            $0.exerciseIdAtExecution = "treadmill_warmup"; $0.exerciseName = "トレッドミルウォームアップ"; $0.reps = nil; $0.durationSeconds = nil
        }
        let timed = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 1) {
            $0.exerciseIdAtExecution = "treadmill_warmup"; $0.exerciseName = "トレッドミルウォームアップ"; $0.reps = nil; $0.durationSeconds = 45
        }
        let skipped = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 2) {
            $0.exerciseIdAtExecution = "treadmill_warmup"; $0.exerciseName = "トレッドミルウォームアップ"; $0.reps = nil
            $0.durationSeconds = nil; $0.done = false
        }
        let (_, rows) = try restore([legacy, timed, skipped], session: sid)
        #expect(try SessionHistoryPresentation.setValueText(row(rows, legacy)) == ProgressionPresentation.performedText)
        #expect(try row(rows, timed).actualDurationSeconds == 45)
        #expect(try SessionHistoryPresentation.setValueText(row(rows, timed)) == SetDuration.text(45))
        let skippedText = try SessionHistoryPresentation.setValueText(row(rows, skipped))
        #expect(skippedText != ProgressionPresentation.performedText && skippedText != SetDuration.text(45))
    }

    // #300

    @Test func aPulledSupersetIsShownAndAnInconsistentOneIsShownPlain() throws {
        let sid = UUID(), group = UUID(), other = UUID()
        let a = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 0) {
            $0.exerciseIdAtExecution = "bench_press"; $0.supersetGroupIdAtExecution = group.uuidString; $0.supersetPositionAtExecution = 0
        }
        let b = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 0) {
            $0.exerciseIdAtExecution = "barbell_row"; $0.exerciseName = "ベントオーバーロウ"
            $0.supersetGroupIdAtExecution = group.uuidString; $0.supersetPositionAtExecution = 1
        }
        // One exercise whose sets name two groups: nothing is guessed.
        let c1 = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 0) {
            $0.exerciseIdAtExecution = "squat"; $0.exerciseName = "スクワット"; $0.supersetGroupIdAtExecution = other.uuidString
        }
        var c2 = WorkoutSyncTests.serverResult(session: sid.uuidString, index: 1) {
            $0.exerciseIdAtExecution = "squat"; $0.exerciseName = "スクワット"; $0.supersetGroupIdAtExecution = UUID().uuidString
        }
        c2.stepId = c1.stepId
        let (_, rows) = try restore([a, b, c1, c2], session: sid)
        let laid = SessionHistoryPresentation.supersets(SessionHistoryPresentation.groupedResults(results: rows, steps: []))
        let tagged = laid.order.filter { laid.tags[$0.id] != nil }
        #expect(tagged.count == 2)
        #expect(Set(tagged.compactMap { laid.tags[$0.id]?.badge }) == ["A1", "A2"])
        let squat = try #require(laid.order.first { $0.results.contains { $0.exerciseIdAtExecution == "squat" } })
        #expect(laid.tags[squat.id] == nil)
    }
}

/// Absent, explicit null, valid-but-not-applicable and unreadable set
/// metadata on a pull (#250, #256, #263). Null clears; absent and unreadable
/// keep the local value; a value that does not fit the set is kept as sent
/// and left out where it is read.
@MainActor
struct PulledSetMetadataPresenceTests {
    private static let sid = UUID()

    /// A pull page as the server's JSON, with one result's metadata edited.
    private func page(_ result: WorkoutSyncStepResultRecord, seq: Int = 1,
                      edit: (inout [String: Any]) -> Void) throws -> WorkoutSyncPullResponse {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as! [String: Any]
        edit(&json)
        json["changeSeq"] = seq
        let pulled = try JSONDecoder().decode(WorkoutSyncPulled<WorkoutSyncStepResultRecord>.self,
                                              from: JSONSerialization.data(withJSONObject: json))
        var page = WorkoutSyncTests.page(seq: seq, sessions: [WorkoutSyncTests.serverSession(Self.sid)])
        page.stepResults = [pulled]
        return page
    }

    /// A clean local copy of `server`, as after an earlier pull.
    private func restored(_ server: WorkoutSyncStepResultRecord) throws -> (ModelContext, WorkoutSyncJournal, StepResult) {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        var journal = WorkoutSyncJournal(accountID: WorkoutSyncTests.account)
        _ = try WorkoutSyncTests.engine().applyPull(
            WorkoutSyncTests.page(seq: 1, sessions: [WorkoutSyncTests.serverSession(Self.sid)], results: [server]),
            journal: &journal, in: context)
        let row = try #require(try context.fetch(FetchDescriptor<StepResult>()).first)
        return (context, journal, row)
    }

    @Test func aFractionalRIRNeitherFailsThePageNorTouchesTheRestOfTheSet() throws {
        let server = WorkoutSyncTests.serverResult(session: Self.sid.uuidString) { $0.repsInReserve = 2 }
        let (context, before, row) = try restored(server)
        var journal = before
        let newer = try page(server, seq: 2) { $0["repsInReserve"] = 1.5; $0["reps"] = 9 }
        #expect(newer.stepResults[0].record.unspecifiedMetadata.keys == [.repsInReserve])
        _ = try WorkoutSyncTests.engine().applyPull(newer, journal: &journal, in: context)
        #expect(row.actualReps == 9)          // the rest of the set is applied
        #expect(row.repsInReserve == 2)       // the valid local RIR is not nulled
        // The valid local value is what goes back, replacing the server's
        // unreadable one; the unreadable value itself is never sent.
        let plan = try WorkoutSyncTests.engine().pushPlan(journal: journal, in: context)
        #expect(plan.stepResults.map(\.record.repsInReserve) == [2])
    }

    @Test func aStoredConflictStillSaysWhatItDoesNotSpeakFor() throws {
        let server = WorkoutSyncTests.serverResult(session: Self.sid.uuidString)
        let pulled = try page(server) { $0["repsInReserve"] = 1.5; $0["setType"] = nil }.stepResults[0].record
        // The journal is stored as JSON; a reload must not turn "unspecified" into null.
        let reloaded = try JSONDecoder().decode(WorkoutSyncStepResultRecord.self, from: JSONEncoder().encode(pulled))
        #expect(reloaded.unspecifiedMetadata.keys == [.repsInReserve, .setType])
        let local = try JSONSerialization.jsonObject(with: JSONEncoder().encode(server)) as! [String: Any]
        #expect(local["unspecifiedMetadata"] == nil)   // a local record's upload never carries it
        // "Use the server's" after the reload keeps the local RIR and kind.
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let row = StepResult(sessionId: Self.sid, stepId: UUID(), setIndex: 0, done: true)
        row.repsInReserve = 3; row.setTypeRaw = "warmup"
        context.insert(row)
        try #require(StepResultValues(reloaded)).apply(to: row)
        #expect(row.repsInReserve == 3 && row.setTypeRaw == "warmup" && row.actualReps == 8)
    }

    @Test func aFractionalRIROnANewSetRestoresItWithoutRIRAndSendsNothingBack() throws {
        let server = WorkoutSyncTests.serverResult(session: Self.sid.uuidString)
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        var journal = WorkoutSyncJournal(accountID: WorkoutSyncTests.account)
        _ = try WorkoutSyncTests.engine().applyPull(try page(server) { $0["repsInReserve"] = 1.5 }, journal: &journal, in: context)
        let row = try #require(try context.fetch(FetchDescriptor<StepResult>()).first)
        #expect(row.repsInReserve == nil && row.actualReps == 8)
        // Nothing is re-sent, so the server's row is not rewritten by this read.
        #expect(try WorkoutSyncTests.engine().pushPlan(journal: journal, in: context).stepResults.isEmpty)
    }

    @Test func absentMetadataKeepsTheLocalValueAndExplicitNullClearsIt() throws {
        let server = WorkoutSyncTests.serverResult(session: Self.sid.uuidString) {
            $0.repsInReserve = 2; $0.setType = "warmup"; $0.durationSeconds = nil
        }
        let (context, before, row) = try restored(server)
        var journal = before
        let absent = try page(server, seq: 2) { $0["repsInReserve"] = nil; $0["setType"] = nil; $0["reps"] = 9 }
        #expect(absent.stepResults[0].record.unspecifiedMetadata.keys == [.repsInReserve, .setType])
        _ = try WorkoutSyncTests.engine().applyPull(absent, journal: &journal, in: context)
        #expect(row.actualReps == 9 && row.repsInReserve == 2 && row.setTypeRaw == "warmup")

        // Explicit null, on a clean copy: the field is cleared.
        let (context2, before2, row2) = try restored(server)
        var journal2 = before2
        let nulls = try page(server, seq: 2) { $0["repsInReserve"] = NSNull(); $0["setType"] = NSNull() }
        #expect(nulls.stepResults[0].record.unspecifiedMetadata.keys.isEmpty)
        _ = try WorkoutSyncTests.engine().applyPull(nulls, journal: &journal2, in: context2)
        #expect(row2.repsInReserve == nil && row2.setType == .working)
    }

    @Test func theUnspecifiedKeysAreNotContentAndNeverGoUpInAnUpload() throws {
        let server = WorkoutSyncTests.serverResult(session: Self.sid.uuidString)
        let pulled = try page(server) { $0["repsInReserve"] = 1.5 }.stepResults[0].record
        var expected = server
        expected.repsInReserve = nil
        #expect(pulled == expected)
        // What an upload sends is built from the local row, which has none.
        let (_, _, row) = try restored(server)
        let upload = try #require(WorkoutSyncEngine.record(for: row, stepTitles: [:]))
        #expect(upload.unspecifiedMetadata.keys.isEmpty)
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(upload)) as! [String: Any]
        #expect(sent["unspecifiedMetadata"] == nil && sent["repsInReserve"] as? Int == 2)
        // The journal's copy of the pulled one keeps the list.
        let stored = try JSONSerialization.jsonObject(with: JSONEncoder().encode(pulled)) as! [String: Any]
        #expect(stored["unspecifiedMetadata"] as? [String] == ["repsInReserve"])
    }

    @Test func theEditorNeverOffersAnOutOfRangeRIRAsAValue() {
        #expect(SetRIRPicker.text(5) == "RIR –" && SetRIRPicker.text(-1) == "RIR –")
        #expect(SetRIRPicker.spokenText(5) == "RIR 未入力")
        #expect(SetRIRPicker.text(4) == "RIR 4+" && SetRIRPicker.text(2) == "RIR 2")
    }

    @Test func anOlderServerStopsSafelyAndASupportingOneResumes() async throws {
        let container = try WorkoutSyncTests.makeContainer()
        let context = container.mainContext
        WorkoutSyncTests.result(context, WorkoutSyncTests.session(context))
        try context.save()
        let api = WorkoutSyncTests.ScriptedAPI()
        api.probeVersions = (1, nil)
        let journals = WorkoutSyncTests.journalStore()
        let c = WorkoutSyncTests.coordinator(container, api, WorkoutScopeAuthority(scope: .account(WorkoutSyncTests.account)), journals: journals)
        #expect(await c.syncNow() == .failed(.serverNotSupported))
        // Nothing sent, nothing pulled, no ack or cursor moved, not "synced".
        #expect(api.uploads.isEmpty && api.pulls.isEmpty)
        switch journals.load(for: WorkoutSyncTests.account) {
        case .missing: break   // nothing written at all
        case let .loaded(journal):
            #expect(journal.cursor == 0 && journal.stepResults.isEmpty && journal.sessions.isEmpty)
        case .unreadable: Issue.record("the journal is unreadable")
        }
        #expect(!c.status.isFullySynced)
        // Recording goes on locally and nothing is lost.
        WorkoutSyncTests.result(context, WorkoutSyncTests.session(context))
        try context.save()
        #expect(await c.syncNow() == .failed(.serverNotSupported))
        #expect(c.status.pending.unsynced == 4)
        // A server that supports it: everything goes up in one pass.
        api.probeVersions = (1, 1)
        #expect(await c.syncNow() == .completed)
        #expect(api.uploads.count == 1 && api.uploads[0].stepResults.count == 2 && api.uploads[0].sessions.count == 2)
        #expect(c.status.isFullySynced)
    }
}

/// Acceptance checks for #256 (an RIR overwrite goes up as the new value)
/// and #263 (a server's explicit "working" reads as a working set and is
/// not rewritten by this device).
@MainActor
struct SyncedSetMetadataEditTests {
    @Test func anRIRChangedFromTwoToOneIsSentAsOneOnItsRevision() throws {
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        let session = WorkoutSyncTests.session(context)
        let bench = Step(routineId: session.routineId, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 8,
                         restSeconds: 90, exerciseId: "bench_press")
        StepResultWriter.record(in: context, sessionId: session.id, ownerAccountID: WorkoutSyncTests.account, step: bench,
                                setIndex: 0, done: true, actualReps: 8, weightKg: 60)
        #expect(StepResultWriter.recordRepsInReserve(2, in: context, sessionId: session.id, step: bench, setIndex: 0) != nil)
        let journal = try WorkoutSyncTests.syncedJournal(context, seq: 5)
        #expect(try WorkoutSyncTests.engine().pushPlan(journal: journal, in: context).stepResults.isEmpty)

        #expect(StepResultWriter.recordRepsInReserve(1, in: context, sessionId: session.id, step: bench, setIndex: 0) != nil)
        let plan = try WorkoutSyncTests.engine().pushPlan(journal: journal, in: context)
        #expect(plan.stepResults.map(\.record.repsInReserve) == [1])
        #expect(plan.stepResults.map(\.baseChangeSeq) == [5])
    }

    @Test func aServersExplicitWorkingReadsAsWorkingAndIsNotRewritten() throws {
        let sid = UUID()
        let server = WorkoutSyncTests.serverResult(session: sid.uuidString) { $0.setType = "working" }
        let context = ModelContext(try WorkoutSyncTests.makeContainer())
        var journal = WorkoutSyncJournal(accountID: WorkoutSyncTests.account)
        _ = try WorkoutSyncTests.engine().applyPull(
            WorkoutSyncTests.page(seq: 1, sessions: [WorkoutSyncTests.serverSession(sid)], results: [server]),
            journal: &journal, in: context)
        let row = try #require(try context.fetch(FetchDescriptor<StepResult>()).first)
        #expect(row.setTypeRaw == "working" && row.setType == .working)
        let group = try #require(SessionHistoryPresentation.groupedResults(results: [row], steps: []).first)
        #expect(SessionHistoryPresentation.setLabels(group)[row.id] == .working(1))
        #expect(try WorkoutSyncTests.engine().pushPlan(journal: journal, in: context).stepResults.isEmpty)
    }
}

/// The person's sync switch, what the status says, and deciding conflicts
/// and routine owners one at a time (v1.0 general availability).
@MainActor
struct WorkoutSyncGeneralAvailabilityTests {
    typealias T = WorkoutSyncTests

    /// A coordinator on the real gate (no `isEnabled` override), so the
    /// per-account switch in UserDefaults.standard decides. Accounts are
    /// fresh per test and their keys removed afterwards.
    static func gated(_ container: ModelContainer, _ api: T.ScriptedAPI, _ authority: WorkoutScopeAuthority,
                      journals: WorkoutSyncJournalStore,
                      isAvailable: @escaping () -> Bool = { true }) throws -> WorkoutSyncCoordinator {
        // The developer switch or a launch argument would turn every account
        // on and hide what these tests are about.
        try #require(!WorkoutSyncFeature.debugOverride() && WorkoutSyncFeature.launchValue() == nil,
                     "the test host has the DEBUG sync switch or a launch argument set")
        return WorkoutSyncCoordinator(container: container, api: api, token: { "t" }, authority: authority,
                               journals: journals, isAvailable: isAvailable, debounce: .seconds(3600))
    }

    static func cleanUp(_ ids: UUID...) {
        for id in ids { UserDefaults.standard.removeObject(forKey: WorkoutSyncFeature.userPreferenceKey(for: id)) }
    }

    // MARK: Gate

    @Test func theSwitchIsPerAccountAndSurvivesARelaunch() throws {
        let suite = "WorkoutSyncGA-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try #require(UserDefaults(suiteName: suite))
        let a = UUID(), b = UUID()
        #expect(!WorkoutSyncFeature.isEnabled(defaults, accountID: a))
        WorkoutSyncFeature.setUserPreference(true, for: a, defaults)
        #expect(WorkoutSyncFeature.isEnabled(try #require(UserDefaults(suiteName: suite)), accountID: a))
        #expect(!WorkoutSyncFeature.isEnabled(defaults, accountID: b))
        #expect(!WorkoutSyncFeature.isEnabled(defaults, accountID: nil))
        WorkoutSyncFeature.setUserPreference(false, for: a, defaults)
        #expect(defaults.object(forKey: WorkoutSyncFeature.userPreferenceKey(for: a)) == nil)
        #expect(!WorkoutSyncFeature.isEnabled(defaults, accountID: a))
    }

    @Test func aLaunchArgumentStillWinsOverThePersonsChoice() {
        #expect(WorkoutSyncFeature.resolve(launchValue: nil, debugOverride: false, userPreference: true))
        #expect(!WorkoutSyncFeature.resolve(launchValue: false, debugOverride: false, userPreference: true))
        #expect(!WorkoutSyncFeature.resolve(launchValue: nil, debugOverride: false, userPreference: false))
    }

    // MARK: Release gate

    @Test func onlyDebugAndInternalBuildsOfferSyncUntilItIsReleased() {
        // This build ships it to everyone; the gate's own rule still holds.
        #expect(WorkoutSyncAvailability.generallyReleased)
        #expect(WorkoutSyncAvailability.isAvailable(.appStore))
        #expect(WorkoutSyncAvailability.isAvailable(.debug, generallyReleased: false))
        #expect(WorkoutSyncAvailability.isAvailable(.internalTesting, generallyReleased: false))
        #expect(!WorkoutSyncAvailability.isAvailable(.appStore, generallyReleased: false))
        #expect(!WorkoutSyncAvailability.isAvailable(.unknown, generallyReleased: false))
        for channel in [WorkoutSyncAvailability.Channel.debug, .internalTesting, .appStore, .unknown] {
            #expect(WorkoutSyncAvailability.isAvailable(channel, generallyReleased: true))
        }
        // Not offered: off, whatever was chosen, forced or passed at launch.
        #expect(!WorkoutSyncFeature.resolve(launchValue: true, debugOverride: true, userPreference: true, available: false))
        #expect(!WorkoutSyncFeature.resolve(launchValue: nil, debugOverride: false, userPreference: true, available: false))
    }

    @Test func aSavedChoiceDoesNothingWhileNotOfferedAndNothingIsLost() async throws {
        let a = UUID()
        defer { Self.cleanUp(a) }
        let container = try T.makeContainer()
        let context = container.mainContext
        T.result(context, T.session(context, owner: a), owner: a)
        try context.save()
        let api = T.ScriptedAPI()
        let journals = T.journalStore()
        var offered = true
        let c = try Self.gated(container, api, WorkoutScopeAuthority(scope: .account(a)), journals: journals,
                               isAvailable: { offered })
        c.setTurnedOn(true)
        #expect(await c.syncNow() == .completed)
        let sent = api.uploads.count

        // An App Store build of the same install: the switch was on.
        offered = false
        c.refreshAvailability()
        #expect(!c.isOffered)
        #expect(c.status == WorkoutSyncCoordinator.Status())
        #expect(await c.syncNow() == .skipped)
        #expect(api.uploads.count == sent)
        #expect(UserDefaults.standard.bool(forKey: WorkoutSyncFeature.userPreferenceKey(for: a)))
        #expect(try context.fetchCount(FetchDescriptor<StepResult>()) == 1)
        guard case let .loaded(journal) = journals.load(for: a) else { Issue.record("journal removed"); return }
        #expect(!journal.stepResults.isEmpty)

        // Offered again: continues from where it was, nothing re-sent.
        offered = true
        c.refreshAvailability()
        #expect(c.isOffered)
        #expect(await c.syncNow() == .completed)
        #expect(api.uploads.count == sent)
    }

    @Test func anotherAccountSignedInSeesNothingOfTheFirstAndSendsNothing() async throws {
        let a = UUID(), b = UUID()
        defer { Self.cleanUp(a, b) }
        let container = try T.makeContainer()
        let context = container.mainContext
        T.result(context, T.session(context, owner: a), owner: a)
        T.session(context, owner: b)
        try context.save()
        let api = T.ScriptedAPI()
        let authority = WorkoutScopeAuthority(scope: .account(a))
        let c = try Self.gated(container, api, authority, journals: T.journalStore())
        #expect(await c.syncNow() == .skipped)
        #expect(api.uploads.isEmpty && api.pulls.isEmpty)

        c.setTurnedOn(true)
        #expect(await c.syncNow() == .completed)
        #expect(c.status.isFullySynced && c.status.lastSyncedAt != nil)
        let sent = api.uploads.flatMap { $0.sessions.map(\.record.id) }

        authority.update(.account(b))
        #expect(!c.isTurnedOnForCurrentAccount)
        #expect(await c.syncNow() == .skipped)
        #expect(c.status == WorkoutSyncCoordinator.Status())
        #expect(api.uploads.flatMap { $0.sessions.map(\.record.id) } == sent)
    }

    /// Review finding: right after a switch, before any pass of B's, the
    /// screen still said A was 同期済み, with A's time.
    @Test func switchingAccountsNeverShowsThePreviousAccountsStatus() async throws {
        let a = UUID(), b = UUID()
        defer { Self.cleanUp(a, b) }
        let container = try T.makeContainer()
        let context = container.mainContext
        T.session(context, owner: a)
        T.result(context, T.session(context, owner: b), owner: b)
        try context.save()
        let authority = WorkoutScopeAuthority(scope: .account(a))
        let c = try Self.gated(container, T.ScriptedAPI(), authority, journals: T.journalStore())
        c.setTurnedOn(true)
        #expect(await c.syncNow() == .completed)
        #expect(c.status.isFullySynced && c.status.lastSyncedAt != nil)
        WorkoutSyncFeature.setUserPreference(true, for: b)

        authority.update(.account(b))
        for _ in 0..<200 where c.accountInScope != b { await Task.yield() }
        #expect(c.accountInScope == b)
        #expect(!c.status.isFullySynced)
        #expect(c.status.lastSyncedAt == nil)
        #expect(c.status.pending.unsynced == 2)
        #expect(!WorkoutSyncStatusView.summary(c.status).contains("同期済み"))
    }

    @Test func turningOffKeepsEverythingAndTurningOnContinuesWithoutResending() async throws {
        let a = UUID()
        defer { Self.cleanUp(a) }
        let container = try T.makeContainer()
        let context = container.mainContext
        let s = T.session(context, owner: a)
        T.result(context, s, owner: a)
        try context.save()
        let api = T.ScriptedAPI()
        let journals = T.journalStore()
        let c = try Self.gated(container, api, WorkoutScopeAuthority(scope: .account(a)), journals: journals)
        c.setTurnedOn(true)
        #expect(await c.syncNow() == .completed)
        let uploads = api.uploads.count

        c.setTurnedOn(false)
        #expect(c.status.phase == .disabled)
        #expect(await c.syncNow() == .skipped)
        #expect(try context.fetchCount(FetchDescriptor<Session>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<StepResult>()) == 1)
        guard case let .loaded(journal) = journals.load(for: a) else { Issue.record("journal removed"); return }
        #expect(journal.sessions[s.id.uuidString]?.acked != nil)

        c.setTurnedOn(true)
        #expect(await c.syncNow() == .completed)
        #expect(api.uploads.count == uploads)
    }

    @Test func turningOffDuringAPassStopsItBeforeAnythingIsSentOrMoved() async throws {
        let a = UUID()
        defer { Self.cleanUp(a) }
        let container = try T.makeContainer()
        let context = container.mainContext
        T.result(context, T.session(context, owner: a), owner: a)
        try context.save()
        let api = T.ScriptedAPI()
        let journals = T.journalStore()
        let c = try Self.gated(container, api, WorkoutScopeAuthority(scope: .account(a)), journals: journals)
        c.setTurnedOn(true)
        api.onUpload = { c.setTurnedOn(false) }
        #expect(await c.syncNow() == .scopeChanged)
        #expect(api.uploads.isEmpty && api.pulls.isEmpty)
        #expect(c.status == WorkoutSyncCoordinator.Status())
        if case let .loaded(journal) = journals.load(for: a) { #expect(journal.cursor == 0 && journal.sessions.isEmpty) }
    }

    // MARK: Server paused

    struct Stub503: AccountHTTPTransport {
        let code: String
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: ["Retry-After": "300"])!
            return (Data(#"{"error":{"code":"\#(code)"}}"#.utf8), response)
        }
    }

    @Test func aPausedServerIsToldApartFromAnOutage() async {
        let paused = WorkoutSyncAPIClient(unvalidatedBaseURL: URL(string: "http://127.0.0.1:1")!, transport: Stub503(code: "sync_paused"))
        await #expect(throws: WorkoutSyncAPIError.paused(retryAfterSeconds: 300)) {
            _ = try await paused.pull(since: 0, sessionToken: "t")
        }
        let down = WorkoutSyncAPIClient(unvalidatedBaseURL: URL(string: "http://127.0.0.1:1")!, transport: Stub503(code: "internal"))
        await #expect(throws: WorkoutSyncAPIError.unavailable) {
            _ = try await down.pull(since: 0, sessionToken: "t")
        }
    }

    @Test func whilePausedNothingMovesNothingIsLostAndNothingSaysSynced() async throws {
        let container = try T.makeContainer()
        let context = container.mainContext
        T.result(context, T.session(context))
        try context.save()
        let api = T.ScriptedAPI()
        api.failWith = .paused(retryAfterSeconds: 300)
        let journals = T.journalStore()
        let c = T.coordinator(container, api, WorkoutScopeAuthority(scope: .account(T.account)), journals: journals)
        #expect(await c.syncNow() == .failed(.serverPaused(retryAfterSeconds: 300)))
        #expect(!c.status.isFullySynced)
        #expect(c.status.pending.unsynced == 2)
        let text = WorkoutSyncStatusView.summary(c.status)
        #expect(text.contains("一時停止中") && text.contains("未同期の変更 2件") && !text.contains("同期済み"))
        #expect(try context.fetchCount(FetchDescriptor<StepResult>()) == 1)
        if case let .loaded(journal) = journals.load(for: T.account) { #expect(journal.cursor == 0 && journal.lastSyncedAt == nil) }

        // Recording goes on; once the server is back, both go up together.
        T.result(context, try #require(try context.fetch(FetchDescriptor<Session>()).first), index: 1)
        try context.save()
        api.failWith = nil
        #expect(await c.syncNow() == .completed)
        #expect(api.uploads.flatMap(\.stepResults).count == 2)
        #expect(c.status.isFullySynced)
    }

    // MARK: Conflicts, one at a time

    /// Two sets edited here while the server changed them too.
    static func twoConflicts(_ container: ModelContainer) throws -> (StepResult, StepResult, WorkoutSyncJournalStore) {
        let context = container.mainContext
        let s = T.session(context)
        let first = T.result(context, s)
        let second = T.result(context, s, index: 1)
        var journal = try T.syncedJournal(context, seq: 2)
        first.actualReps = 3
        second.actualReps = 4
        var x = try #require(journal.stepResults[first.id.uuidString]?.acked); x.reps = 10
        var y = try #require(journal.stepResults[second.id.uuidString]?.acked); y.reps = 11
        _ = try T.engine().applyPull(T.page(seq: 4, results: [x, y]), journal: &journal, in: context)
        let journals = T.journalStore()
        try journals.save(journal)
        return (first, second, journals)
    }

    @Test func lookingAtConflictsDecidesNothing() throws {
        let container = try T.makeContainer()
        let (first, second, journals) = try Self.twoConflicts(container)
        let c = T.coordinator(container, T.ScriptedAPI(), WorkoutScopeAuthority(scope: .account(T.account)), journals: journals)
        let before = c.openConflicts()
        let items = c.conflictItems()
        #expect(items.count == 2)
        let item = try #require(items.first { $0.id == "r:" + first.id.uuidString })
        #expect(item.local?.first { $0.label == "回数" }?.value == "3回")
        #expect(item.server?.first { $0.label == "回数" }?.value == "10回")
        #expect(item.canKeepLocal && item.canUseServer && !item.serverDeleted)
        #expect(item.title == "ベンチプレス" && item.subtitle == "1セット目")
        #expect(c.openConflicts() == before)
        #expect(first.actualReps == 3 && second.actualReps == 4)
    }

    @Test func resolvingOneConflictLeavesTheOtherAndSendsTheKeptCopyOnce() throws {
        let container = try T.makeContainer()
        let context = container.mainContext
        let (first, second, journals) = try Self.twoConflicts(container)
        let c = T.coordinator(container, T.ScriptedAPI(), WorkoutScopeAuthority(scope: .account(T.account)), journals: journals)
        #expect(c.resolveConflict("r:" + first.id.uuidString, .useLocal) == .resolved)
        #expect(c.openConflicts() == ["r:" + second.id.uuidString])
        #expect(first.actualReps == 3 && second.actualReps == 4)
        guard case let .loaded(journal) = journals.load(for: T.account) else { Issue.record("no journal"); return }
        let plan = try T.engine().pushPlan(journal: journal, in: context)
        #expect(plan.stepResults.map(\.record.id) == [first.id.uuidString])
        #expect(plan.stepResults.first?.baseChangeSeq == 4)

        #expect(c.resolveConflict("r:" + second.id.uuidString, .useServer) == .resolved)
        #expect(second.actualReps == 11)
        #expect(c.openConflicts().isEmpty)
        #expect(c.resolveConflict("r:" + second.id.uuidString, .useServer) == .refused)
    }

    @Test func aServerDeletionCannotBeOverruledAndIsNotRevived() throws {
        let container = try T.makeContainer()
        let context = container.mainContext
        let s = T.session(context)
        let set = T.result(context, s)
        var journal = try T.syncedJournal(context, seq: 2)
        set.actualReps = 3
        var gone = try #require(journal.stepResults[set.id.uuidString]?.acked); gone.deleted = true
        _ = try T.engine().applyPull(T.page(seq: 4, results: [gone]), journal: &journal, in: context)
        let journals = T.journalStore()
        try journals.save(journal)
        let c = T.coordinator(container, T.ScriptedAPI(), WorkoutScopeAuthority(scope: .account(T.account)), journals: journals)
        let key = "r:" + set.id.uuidString
        let item = try #require(c.conflictItems().first { $0.id == key })
        #expect(item.serverDeleted && !item.canKeepLocal && item.canUseServer && item.server == nil)

        #expect(c.resolveConflict(key, .useLocal) == .refused)
        #expect(c.openConflicts() == [key])
        #expect(set.actualReps == 3)

        #expect(c.resolveConflict(key, .useServer) == .resolved)
        #expect(c.openConflicts().isEmpty)
        guard case let .loaded(after) = journals.load(for: T.account) else { Issue.record("no journal"); return }
        #expect(try T.engine().pushPlan(journal: after, in: context).stepResults.isEmpty)
    }

    @Test func aConflictShownForOneAccountCannotBeResolvedUnderAnother() throws {
        let container = try T.makeContainer()
        let (first, _, journals) = try Self.twoConflicts(container)
        let authority = WorkoutScopeAuthority(scope: .account(T.account))
        let c = T.coordinator(container, T.ScriptedAPI(), authority, journals: journals)
        let item = try #require(c.conflictItems().first { $0.id == "r:" + first.id.uuidString })
        #expect(item.accountID == T.account)
        let before = journals.load(for: T.account)

        authority.update(.account(T.other))
        #expect(c.resolveConflict(item.id, .useLocal, shownFor: item.accountID) == .refused)
        #expect(c.conflictItems().isEmpty)
        #expect(journals.load(for: T.account) == before)
        #expect(first.actualReps == 3)

        authority.update(.account(T.account))
        // The guard alone: the conflict is open in this account's journal,
        // but it was shown for another account, so it is not resolved.
        #expect(c.openConflicts().contains(item.id))
        #expect(c.resolveConflict(item.id, .useLocal, shownFor: T.other) == .refused)
        #expect(c.openConflicts().contains(item.id) && first.actualReps == 3)
        #expect(c.resolveConflict(item.id, .useLocal, shownFor: item.accountID) == .resolved)
    }

    @Test func aConflictCannotBeResolvedWhileAPassRuns() async throws {
        let container = try T.makeContainer()
        let (first, _, journals) = try Self.twoConflicts(container)
        let api = T.ScriptedAPI()
        let c = T.coordinator(container, api, WorkoutScopeAuthority(scope: .account(T.account)), journals: journals)
        var outcome: SyncConflictResolveOutcome?
        api.onUpload = { outcome = c.resolveConflict("r:" + first.id.uuidString, .useLocal) }
        _ = await c.syncNow()
        #expect(outcome == .busy)
        #expect(c.openConflicts().contains("r:" + first.id.uuidString))
    }

    // MARK: Routines with no determined owner

    @Test func anUndeterminedRoutineIsListedButNotSentUntilClaimed() throws {
        let container = try T.makeContainer()
        let context = container.mainContext
        let routine = RoutineSyncTests.routine(context, owner: nil, ownership: .undetermined)
        let steps = try context.fetch(FetchDescriptor<Step>())
        let stepIDs = Set(steps.map(\.id))
        let stamps = Dictionary(uniqueKeysWithValues: steps.map { ($0.id, $0.updatedAt) })
        let used = T.session(context, owner: T.other)
        used.routineId = routine.id
        try RoutineStamping.withoutStamping { try context.save() }
        let journal = WorkoutSyncJournal(accountID: T.account)
        let c = T.coordinator(container, T.ScriptedAPI(), WorkoutScopeAuthority(scope: .account(T.account)), journals: T.journalStore())

        let items = c.undeterminedRoutines()
        #expect(items.map(\.id) == [routine.id] && items.first?.stepCount == 2)
        #expect(routine.ownership == .undetermined)
        #expect(try T.engine().routinePushPlan(journal: journal, in: context).routines.isEmpty)

        #expect(c.claimRoutine(routine.id))
        #expect(routine.ownership == .account && routine.ownerAccountID == T.account)
        let after = try context.fetch(FetchDescriptor<Step>())
        #expect(Set(after.map(\.id)) == stepIDs && after.allSatisfy { $0.ownerAccountID == T.account })
        #expect(Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0.updatedAt) }) == stamps)
        #expect(used.routineId == routine.id && used.ownerAccountID == T.other)
        #expect(try T.engine().routinePushPlan(journal: journal, in: context).routines.map(\.record.id) == [routine.id.uuidString])
        #expect(c.undeterminedRoutines().isEmpty)
        // The other account's workout is still not this account's to send.
        #expect(try T.engine().pushPlan(journal: WorkoutSyncJournal(accountID: T.account), in: context).sessions.isEmpty)
    }

    @Test func onlyAnUndeterminedRoutineCanBeClaimedAndOnlyWhenSignedIn() throws {
        let container = try T.makeContainer()
        let context = container.mainContext
        let undetermined = RoutineSyncTests.routine(context, owner: nil, ownership: .undetermined)
        let others = RoutineSyncTests.routine(context, owner: T.other, ownership: .account)
        let guest = RoutineSyncTests.routine(context, owner: nil, ownership: .guest)
        try RoutineStamping.withoutStamping { try context.save() }

        let signedOut = T.coordinator(container, T.ScriptedAPI(), WorkoutScopeAuthority(scope: .guest), journals: T.journalStore())
        #expect(signedOut.undeterminedRoutines().isEmpty)
        #expect(!signedOut.claimRoutine(undetermined.id))
        #expect(undetermined.ownership == .undetermined)

        let c = T.coordinator(container, T.ScriptedAPI(), WorkoutScopeAuthority(scope: .account(T.account)), journals: T.journalStore())
        #expect(!c.claimRoutine(others.id) && others.ownerAccountID == T.other)
        #expect(!c.claimRoutine(guest.id) && guest.ownership == .guest)
    }
}
