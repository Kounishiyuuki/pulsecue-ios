//
//  WorkoutSyncEngine.swift
//  Pulse Cue
//
//  The decisions of one sync pass, with no networking: what to upload, what an
//  upload's answer means, and how a pulled page is applied. The coordinator
//  owns the network and the order; everything that can lose a record is here,
//  where tests can drive it directly.
//
//  Rules (Docs/workout-sync-design.md §3):
//  - Only rows owned by the account are read or written. Guest rows and other
//    accounts' rows are never sent, and a pulled id that collides with one is
//    never applied over it.
//  - In-progress sessions and their sets are not synced: they are drafts.
//  - A record is unsynced when its content differs from what the server last
//    acknowledged. It is sent conditionally on that acknowledged revision.
//  - A conflict keeps the local record untouched and is not re-sent until
//    someone resolves it. Nothing is merged field by field.
//  - A pulled record that cannot be restored exactly is kept as unresolved,
//    never guessed into shape.
//

import Foundation
import SwiftData

@MainActor
struct WorkoutSyncEngine {
    let accountID: UUID
    let store = AccountScopedSyncStore()

    // MARK: - Local → wire

    static func seconds(_ date: Date) -> Int { Int(date.timeIntervalSince1970.rounded(.down)) }

    static func record(for session: Session) -> WorkoutSyncSessionRecord {
        WorkoutSyncSessionRecord(
            id: session.id.uuidString,
            startedAt: seconds(session.startedAt),
            endedAt: session.endedAt.map(seconds),
            title: nil,
            routineId: session.routineId.uuidString,
            dayDate: seconds(session.dayDate),
            status: session.status.rawValue,
            totalSeconds: session.totalSeconds,
            deleted: false
        )
    }

    /// nil when the set has no name to send: the server requires one, and
    /// inventing it would put a name on another device that was never recorded.
    static func record(for result: StepResult, stepTitles: [UUID: String]) -> WorkoutSyncStepResultRecord? {
        let name = [result.exerciseTitleAtExecution, stepTitles[result.stepId], result.exerciseIdAtExecution]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let name else { return nil }
        return WorkoutSyncStepResultRecord(
            id: result.id.uuidString,
            sessionId: result.sessionId.uuidString,
            exerciseName: name,
            orderIndex: result.setIndex,
            reps: result.actualReps,
            weightKg: result.weightKg,
            durationSeconds: result.actualDurationSeconds,
            completedAt: nil,
            repsInReserve: result.repsInReserve,
            setType: result.setTypeRaw,
            dropParentResultId: result.dropParentResultId?.uuidString,
            supersetGroupIdAtExecution: result.supersetGroupIdAtExecution?.uuidString,
            supersetPositionAtExecution: result.supersetPositionAtExecution,
            stepId: result.stepId.uuidString,
            setIndex: result.setIndex,
            done: result.done,
            memo: result.memo,
            plannedSetsAtExecution: result.plannedSetsAtExecution,
            exerciseIdAtExecution: result.exerciseIdAtExecution,
            deleted: false
        )
    }

    /// What the journal records for a record pulled from the server: the
    /// server's own values, never this device's reading of them, so a field
    /// an older upload left empty is not taken as already stored. Only the
    /// fields the app does not keep (and always sends as nil) are blanked, so
    /// they alone never make a record look edited.
    static func acknowledged(_ r: WorkoutSyncSessionRecord) -> WorkoutSyncSessionRecord {
        var r = r; r.title = nil; return r
    }

    static func acknowledged(_ r: WorkoutSyncStepResultRecord) -> WorkoutSyncStepResultRecord {
        var r = r; r.completedAt = nil; return r
    }

    /// The server's validation (`syncWorkouts.ts`), so one out-of-range value
    /// is held back instead of failing the whole upload with a 400 forever.
    static func isSendable(_ r: WorkoutSyncSessionRecord) -> Bool {
        (r.totalSeconds.map { (0...864_000).contains($0) } ?? true)
    }

    static func isSendable(_ r: WorkoutSyncStepResultRecord) -> Bool {
        func within(_ value: Int?, _ range: ClosedRange<Int>) -> Bool { value.map(range.contains) ?? true }
        let setTypeOK = r.setType.map { $0.range(of: "^[a-z][a-z0-9_]{0,31}$", options: .regularExpression) != nil } ?? true
        return (1...200).contains(r.exerciseName.count)
            && within(r.orderIndex, 0...10_000)
            && within(r.reps, 0...10_000)
            && (r.weightKg.map { $0 >= 0 && $0 <= 10_000 } ?? true)
            && within(r.durationSeconds, 0...86_400)
            && within(r.repsInReserve, 0...4)
            && setTypeOK
            && within(r.supersetPositionAtExecution, 0...999)
            && within(r.setIndex, 0...10_000)
            && (r.memo.map { $0.count <= 2000 } ?? true)
            && within(r.plannedSetsAtExecution, 0...1000)
            && (r.exerciseIdAtExecution.map { (1...200).contains($0.count) } ?? true)
    }

    // MARK: - Reading the store

    struct LocalState {
        var sessions: [String: Session] = [:]
        var results: [String: StepResult] = [:]
        var sessionRecords: [String: WorkoutSyncSessionRecord] = [:]
        var resultRecords: [String: WorkoutSyncStepResultRecord] = [:]
        /// Owned records that cannot be sent as they stand.
        var unsendable: Set<String> = []
    }

    func localState(in context: ModelContext) throws -> LocalState {
        var state = LocalState()
        let sessions = try store.syncCandidateSessions(for: accountID, in: context).filter { $0.status != .inProgress }
        for session in sessions {
            let key = session.id.uuidString
            state.sessions[key] = session
            let record = Self.record(for: session)
            if Self.isSendable(record) { state.sessionRecords[key] = record } else { state.unsendable.insert(key) }
        }
        let titles = Dictionary(
            try context.fetch(FetchDescriptor<Step>()).map { ($0.id, $0.title) },
            uniquingKeysWith: { first, _ in first }
        )
        for result in try store.syncCandidateStepResults(for: accountID, in: context)
        where state.sessions[result.sessionId.uuidString] != nil {
            let key = result.id.uuidString
            state.results[key] = result
            if let record = Self.record(for: result, stepTitles: titles), Self.isSendable(record) {
                state.resultRecords[key] = record
            } else {
                state.unsendable.insert(key)
            }
        }
        return state
    }

    // MARK: - Push

    struct PushPlan {
        var sessions: [WorkoutSyncConditional<WorkoutSyncSessionRecord>] = []
        var stepResults: [WorkoutSyncConditional<WorkoutSyncStepResultRecord>] = []
        /// Queued deletes of records the server never acknowledged: nothing
        /// to tell it, so they are only cleared locally.
        var localOnlyDeletes: [SyncOutboxItem] = []

        var isEmpty: Bool { sessions.isEmpty && stepResults.isEmpty }

        /// At most `limit` records per upload, sessions first, so a set's
        /// session is always in the same or an earlier upload.
        func batches(limit: Int = WorkoutSyncLimits.maxRecordsPerUpload) -> [WorkoutSyncUploadRequest] {
            var out: [WorkoutSyncUploadRequest] = []
            var current = WorkoutSyncUploadRequest(sessions: [], stepResults: [])
            func flushIfFull() {
                if current.sessions.count + current.stepResults.count == limit {
                    out.append(current)
                    current = WorkoutSyncUploadRequest(sessions: [], stepResults: [])
                }
            }
            for s in sessions { current.sessions.append(s); flushIfFull() }
            for r in stepResults { current.stepResults.append(r); flushIfFull() }
            if !current.sessions.isEmpty || !current.stepResults.isEmpty { out.append(current) }
            return out
        }
    }

    func pushPlan(journal: WorkoutSyncJournal, in context: ModelContext) throws -> PushPlan {
        let local = try localState(in: context)
        var plan = PushPlan()
        var deletedSessions = Set<String>()
        var deletedResults = Set<String>()

        for item in try store.outboxItems(for: accountID, in: context) where item.mutation == .delete {
            let key = item.entityID.uuidString
            switch item.entityType {
            case .session:
                guard let entry = journal.sessions[key], entry.conflict == nil else {
                    if journal.sessions[key] == nil { plan.localOnlyDeletes.append(item) }
                    continue
                }
                guard var record = entry.acked else { plan.localOnlyDeletes.append(item); continue }
                record.deleted = true
                deletedSessions.insert(key)
                if entry.acked?.deleted == true { continue }
                plan.sessions.append(.init(record: record, baseChangeSeq: entry.changeSeq))
            case .stepResult:
                guard let entry = journal.stepResults[key], entry.conflict == nil else {
                    if journal.stepResults[key] == nil { plan.localOnlyDeletes.append(item) }
                    continue
                }
                guard var record = entry.acked else { plan.localOnlyDeletes.append(item); continue }
                record.deleted = true
                // The journal's bookkeeping, not content: never part of an upload.
                record.unspecifiedMetadata = .init()
                deletedResults.insert(key)
                if entry.acked?.deleted == true { continue }
                plan.stepResults.append(.init(record: record, baseChangeSeq: entry.changeSeq))
            case .routine:
                continue // `routinePushPlan`
            }
        }

        for (key, record) in local.sessionRecords.sorted(by: { $0.key < $1.key }) where !deletedSessions.contains(key) {
            let entry = journal.sessions[key]
            guard entry?.conflict == nil, entry?.acked != record else { continue }
            plan.sessions.append(.init(record: record, baseChangeSeq: entry?.changeSeq))
        }
        for (key, record) in local.resultRecords.sorted(by: { $0.key < $1.key }) where !deletedResults.contains(key) {
            let entry = journal.stepResults[key]
            guard entry?.conflict == nil, entry?.acked != record else { continue }
            // A set whose session is itself held back waits with it.
            if journal.sessions[record.sessionId]?.conflict != nil { continue }
            plan.stepResults.append(.init(record: record, baseChangeSeq: entry?.changeSeq))
        }
        return plan
    }

    /// Records what the server said about one upload. Returns false when the
    /// response does not prove the server kept every field and honoured the
    /// revisions, in which case nothing is recorded as acknowledged.
    @discardableResult
    func applyUpload(
        _ response: WorkoutSyncUploadResponse,
        sent: WorkoutSyncUploadRequest,
        journal: inout WorkoutSyncJournal,
        in context: ModelContext,
        now: Date = Date()
    ) throws -> Bool {
        guard WorkoutSyncCapability.isSupported(setMetadataVersion: response.setMetadataVersion,
                                                revisionVersion: response.revisionVersion),
              let accepted = response.accepted, let conflicts = response.conflicts
        else { return false }

        let sentSessions = Dictionary(sent.sessions.map { ($0.record.id, $0.record) }, uniquingKeysWith: { a, _ in a })
        let sentResults = Dictionary(sent.stepResults.map { ($0.record.id, $0.record) }, uniquingKeysWith: { a, _ in a })

        for ack in accepted.sessions {
            guard let record = sentSessions[ack.id] else { continue }
            journal.sessions[ack.id] = .init(changeSeq: ack.changeSeq, acked: record, conflict: nil)
            if record.deleted, let id = UUID(uuidString: ack.id) {
                try store.confirmDeletion(.session, id, for: accountID, in: context, now: now)
            }
        }
        for ack in accepted.stepResults {
            guard let record = sentResults[ack.id] else { continue }
            journal.stepResults[ack.id] = .init(changeSeq: ack.changeSeq, acked: record, conflict: nil)
            if record.deleted, let id = UUID(uuidString: ack.id) {
                try store.confirmDeletion(.stepResult, id, for: accountID, in: context, now: now)
            }
        }
        for conflict in conflicts.sessions where sentSessions[conflict.id] != nil {
            var entry = journal.sessions[conflict.id] ?? .init(changeSeq: nil, acked: nil, conflict: nil)
            entry.conflict = .init(server: conflict.server?.record, serverChangeSeq: conflict.server?.changeSeq, detectedAt: now)
            journal.sessions[conflict.id] = entry
        }
        for conflict in conflicts.stepResults where sentResults[conflict.id] != nil {
            var entry = journal.stepResults[conflict.id] ?? .init(changeSeq: nil, acked: nil, conflict: nil)
            entry.conflict = .init(server: conflict.server?.record, serverChangeSeq: conflict.server?.changeSeq, detectedAt: now)
            journal.stepResults[conflict.id] = entry
        }
        return true
    }

    // MARK: - Pull

    struct PullSummary: Equatable {
        var created = 0
        var updated = 0
        var deleted = 0
        var conflicts = 0
        var unresolved = 0
        /// Ids that collide with a row of another owner (or a guest row).
        var foreignCollisions = 0
    }

    /// Applies one pulled page to the context (not saved) and the journal
    /// (not written). The caller saves both, context first, and only then
    /// moves the cursor.
    func applyPull(
        _ page: WorkoutSyncPullResponse,
        journal: inout WorkoutSyncJournal,
        in context: ModelContext,
        now: Date = Date()
    ) throws -> PullSummary {
        var summary = PullSummary()
        // Anything unresolved before gets another chance with this page.
        let retrySessions = journal.unresolvedSessions.values.map { WorkoutSyncPulled(record: $0.record, changeSeq: $0.changeSeq) }
        let retryResults = journal.unresolvedStepResults.values.map { WorkoutSyncPulled(record: $0.record, changeSeq: $0.changeSeq) }
        journal.unresolvedSessions = [:]
        journal.unresolvedStepResults = [:]

        for pulled in retrySessions + page.sessions {
            try applySession(pulled, journal: &journal, in: context, now: now, summary: &summary)
        }
        let titles = Dictionary(
            try context.fetch(FetchDescriptor<Step>()).map { ($0.id, $0.title) },
            uniquingKeysWith: { first, _ in first }
        )
        for pulled in retryResults + page.stepResults {
            try applyStepResult(pulled, titles: titles, journal: &journal, in: context, now: now, summary: &summary)
        }
        summary.unresolved = journal.unresolvedCount
        return summary
    }

    private func fetchSession(_ id: UUID, in context: ModelContext) throws -> Session? {
        try context.fetch(FetchDescriptor<Session>(predicate: #Predicate { $0.id == id })).first
    }

    private func fetchResult(_ id: UUID, in context: ModelContext) throws -> StepResult? {
        try context.fetch(FetchDescriptor<StepResult>(predicate: #Predicate { $0.id == id })).first
    }

    private func applySession(
        _ pulled: WorkoutSyncPulled<WorkoutSyncSessionRecord>,
        journal: inout WorkoutSyncJournal,
        in context: ModelContext,
        now: Date,
        summary: inout PullSummary
    ) throws {
        let server = pulled.record
        let key = server.id
        guard let id = UUID(uuidString: key) else {
            journal.unresolvedSessions[key] = .init(record: server, changeSeq: pulled.changeSeq, reason: "id")
            return
        }
        let entry = journal.sessions[key]
        let local = try fetchSession(id, in: context)
        if let local, local.ownerAccountID != accountID {
            summary.foreignCollisions += 1
            return
        }
        let localRecord = local.map(Self.record(for:))
        // A local in-progress session is a draft this device is still
        // writing; it is never overwritten from the server.
        if local?.status == .inProgress {
            markConflict(&journal.sessions, key, entry, server, pulled.changeSeq, now, &summary)
            return
        }

        if server.deleted {
            guard let local else {
                journal.sessions[key] = .init(changeSeq: pulled.changeSeq, acked: server, conflict: nil)
                return
            }
            guard entry?.conflict == nil, let localRecord, entry?.acked == localRecord else {
                markConflict(&journal.sessions, key, entry, server, pulled.changeSeq, now, &summary)
                return
            }
            context.delete(local)
            try store.confirmDeletion(.session, id, for: accountID, in: context, now: now)
            journal.sessions[key] = .init(changeSeq: pulled.changeSeq, acked: server, conflict: nil)
            summary.deleted += 1
            return
        }

        guard let local else {
            guard let values = SessionValues(server) else {
                journal.unresolvedSessions[key] = .init(record: server, changeSeq: pulled.changeSeq, reason: "fields")
                return
            }
            let session = Session(id: id, routineId: values.routineId, dayDate: values.dayDate,
                                  startedAt: values.startedAt, endedAt: values.endedAt, status: values.status,
                                  totalSeconds: values.totalSeconds, ownerAccountID: accountID)
            context.insert(session)
            // Acknowledged as the server stores it (`acknowledged`): a value
            // the server lacks but this device fills in stays unsynced.
            journal.sessions[key] = .init(changeSeq: pulled.changeSeq, acked: Self.acknowledged(server), conflict: nil)
            summary.created += 1
            return
        }

        if localRecord == server {
            journal.sessions[key] = .init(changeSeq: pulled.changeSeq, acked: server, conflict: nil)
            return
        }
        guard entry?.conflict == nil, let acked = entry?.acked, acked == localRecord else {
            markConflict(&journal.sessions, key, entry, server, pulled.changeSeq, now, &summary)
            return
        }
        guard let values = SessionValues(server) else {
            journal.unresolvedSessions[key] = .init(record: server, changeSeq: pulled.changeSeq, reason: "fields")
            return
        }
        values.apply(to: local)
        journal.sessions[key] = .init(changeSeq: pulled.changeSeq, acked: Self.acknowledged(server), conflict: nil)
        summary.updated += 1
    }

    private func applyStepResult(
        _ pulled: WorkoutSyncPulled<WorkoutSyncStepResultRecord>,
        titles: [UUID: String],
        journal: inout WorkoutSyncJournal,
        in context: ModelContext,
        now: Date,
        summary: inout PullSummary
    ) throws {
        let server = pulled.record
        let key = server.id
        guard let id = UUID(uuidString: key), let sessionID = UUID(uuidString: server.sessionId) else {
            journal.unresolvedStepResults[key] = .init(record: server, changeSeq: pulled.changeSeq, reason: "id")
            return
        }
        let entry = journal.stepResults[key]
        let local = try fetchResult(id, in: context)
        if let local, local.ownerAccountID != accountID {
            summary.foreignCollisions += 1
            return
        }
        let parent = try fetchSession(sessionID, in: context)
        if let parent, parent.ownerAccountID != accountID {
            summary.foreignCollisions += 1
            return
        }
        if parent?.status == .inProgress {
            markConflict(&journal.stepResults, key, entry, server, pulled.changeSeq, now, &summary)
            return
        }
        let localRecord = local.flatMap { Self.record(for: $0, stepTitles: titles) }

        if server.deleted {
            guard let local else {
                journal.stepResults[key] = .init(changeSeq: pulled.changeSeq, acked: server, conflict: nil)
                return
            }
            guard entry?.conflict == nil, let localRecord, entry?.acked == localRecord else {
                markConflict(&journal.stepResults, key, entry, server, pulled.changeSeq, now, &summary)
                return
            }
            context.delete(local)
            try store.confirmDeletion(.stepResult, id, for: accountID, in: context, now: now)
            journal.stepResults[key] = .init(changeSeq: pulled.changeSeq, acked: server, conflict: nil)
            summary.deleted += 1
            return
        }

        guard let local else {
            guard parent != nil else {
                // Its session is not here (not yet pulled, or unrestorable).
                journal.unresolvedStepResults[key] = .init(record: server, changeSeq: pulled.changeSeq, reason: "session")
                return
            }
            guard let values = StepResultValues(server) else {
                journal.unresolvedStepResults[key] = .init(record: server, changeSeq: pulled.changeSeq, reason: "fields")
                return
            }
            let result = StepResult(id: id, sessionId: sessionID, stepId: values.stepId, setIndex: values.setIndex,
                                    done: values.done, ownerAccountID: accountID)
            values.apply(to: result)
            context.insert(result)
            journal.stepResults[key] = .init(changeSeq: pulled.changeSeq, acked: Self.acknowledged(server), conflict: nil)
            summary.created += 1
            return
        }

        if localRecord == server {
            journal.stepResults[key] = .init(changeSeq: pulled.changeSeq, acked: server, conflict: nil)
            return
        }
        guard entry?.conflict == nil, let acked = entry?.acked, acked == localRecord else {
            markConflict(&journal.stepResults, key, entry, server, pulled.changeSeq, now, &summary)
            return
        }
        guard let values = StepResultValues(server), server.sessionId == local.sessionId.uuidString else {
            journal.unresolvedStepResults[key] = .init(record: server, changeSeq: pulled.changeSeq, reason: "fields")
            return
        }
        values.apply(to: local)
        journal.stepResults[key] = .init(changeSeq: pulled.changeSeq, acked: Self.acknowledged(server), conflict: nil)
        summary.updated += 1
    }

    private func markConflict<R>(
        _ entries: inout [String: WorkoutSyncJournal.Entry<R>],
        _ key: String,
        _ entry: WorkoutSyncJournal.Entry<R>?,
        _ server: R,
        _ changeSeq: Int,
        _ now: Date,
        _ summary: inout PullSummary
    ) {
        var updated = entry ?? .init(changeSeq: nil, acked: nil, conflict: nil)
        updated.conflict = .init(server: server, serverChangeSeq: changeSeq, detectedAt: updated.conflict?.detectedAt ?? now)
        entries[key] = updated
        summary.conflicts += 1
    }

    // MARK: - Resolving a conflict

    enum Resolution {
        /// Replace the local record with the server's (or delete it, when the
        /// server's is a tombstone).
        case useServer
        /// Keep the local record and upload it on top of the server's version.
        /// Not possible over a tombstone: a deletion is final on the server.
        case useLocal
    }

    enum ResolveError: Error, Equatable {
        case noConflict
        case serverRecordDeleted
        case cannotRestore
    }

    func resolveSession(_ key: String, _ resolution: Resolution, journal: inout WorkoutSyncJournal, in context: ModelContext, now: Date = Date()) throws {
        guard var entry = journal.sessions[key], let conflict = entry.conflict, let id = UUID(uuidString: key) else {
            throw ResolveError.noConflict
        }
        let local = try fetchSession(id, in: context)
        if let local, local.ownerAccountID != accountID { throw ResolveError.noConflict }
        switch resolution {
        case .useLocal:
            if conflict.server?.deleted == true { throw ResolveError.serverRecordDeleted }
            entry = .init(changeSeq: conflict.serverChangeSeq, acked: conflict.server, conflict: nil)
        case .useServer:
            guard let server = conflict.server else {
                // The server holds nothing: the local record is uploaded new.
                entry = .init(changeSeq: nil, acked: nil, conflict: nil)
                break
            }
            if server.deleted {
                if let local { context.delete(local) }
                try store.confirmDeletion(.session, id, for: accountID, in: context, now: now)
            } else if let local {
                guard let values = SessionValues(server) else { throw ResolveError.cannotRestore }
                values.apply(to: local)
            } else {
                guard let values = SessionValues(server) else { throw ResolveError.cannotRestore }
                context.insert(Session(id: id, routineId: values.routineId, dayDate: values.dayDate,
                                       startedAt: values.startedAt, endedAt: values.endedAt, status: values.status,
                                       totalSeconds: values.totalSeconds, ownerAccountID: accountID))
            }
            entry = .init(changeSeq: conflict.serverChangeSeq, acked: Self.acknowledged(server), conflict: nil)
        }
        journal.sessions[key] = entry
    }

    func resolveStepResult(_ key: String, _ resolution: Resolution, journal: inout WorkoutSyncJournal, in context: ModelContext, now: Date = Date()) throws {
        guard var entry = journal.stepResults[key], let conflict = entry.conflict, let id = UUID(uuidString: key) else {
            throw ResolveError.noConflict
        }
        let local = try fetchResult(id, in: context)
        if let local, local.ownerAccountID != accountID { throw ResolveError.noConflict }
        switch resolution {
        case .useLocal:
            if conflict.server?.deleted == true { throw ResolveError.serverRecordDeleted }
            entry = .init(changeSeq: conflict.serverChangeSeq, acked: conflict.server, conflict: nil)
        case .useServer:
            guard let server = conflict.server else {
                entry = .init(changeSeq: nil, acked: nil, conflict: nil)
                break
            }
            if server.deleted {
                if let local { context.delete(local) }
                try store.confirmDeletion(.stepResult, id, for: accountID, in: context, now: now)
            } else {
                guard let values = StepResultValues(server), let sessionID = UUID(uuidString: server.sessionId),
                      let parent = try fetchSession(sessionID, in: context), parent.ownerAccountID == accountID
                else { throw ResolveError.cannotRestore }
                if let local {
                    guard local.sessionId == sessionID else { throw ResolveError.cannotRestore }
                    values.apply(to: local)
                } else {
                    let result = StepResult(id: id, sessionId: sessionID, stepId: values.stepId, setIndex: values.setIndex,
                                            done: values.done, ownerAccountID: accountID)
                    values.apply(to: result)
                    context.insert(result)
                }
            }
            entry = .init(changeSeq: conflict.serverChangeSeq, acked: Self.acknowledged(server), conflict: nil)
        }
        journal.stepResults[key] = entry
    }

    /// Clears queued upserts of records that are now acknowledged as they
    /// stand (guest adoption queues them; the journal comparison supersedes).
    func clearAcknowledgedUpserts(journal: WorkoutSyncJournal, in context: ModelContext) throws {
        let local = try localState(in: context)
        for item in try store.outboxItems(for: accountID, in: context) where item.mutation == .upsert {
            let key = item.entityID.uuidString
            let clean: Bool
            switch item.entityType {
            case .session: clean = local.sessionRecords[key] != nil && journal.sessions[key]?.acked == local.sessionRecords[key] && journal.sessions[key]?.conflict == nil
            case .stepResult: clean = local.resultRecords[key] != nil && journal.stepResults[key]?.acked == local.resultRecords[key] && journal.stepResults[key]?.conflict == nil
            case .routine: clean = false // routines queue deletes only
            }
            if clean { store.clear(item, in: context) }
        }
    }

    // MARK: - Status

    struct Pending: Equatable {
        var unsynced = 0
        var conflicts = 0
        var unresolved = 0
        /// Owned records that cannot be sent (no name, out-of-range value).
        var unsendable = 0
        /// Acknowledged records missing locally with no delete queued: not
        /// deleted on the server, and not counted as synced.
        var missingLocally = 0
        /// Routines used by several owners before V20: never synced until
        /// settled. Shown, but not this account's to count as unsynced.
        var ownerUndetermined = 0
        /// Remote routine changes held only because a workout in progress
        /// uses the routine. Applied after it ends; not a failure.
        var waitingForWorkout = 0
    }

    func pending(journal: WorkoutSyncJournal, in context: ModelContext) throws -> Pending {
        let plan = try pushPlan(journal: journal, in: context)
        let local = try localState(in: context)
        let queuedDeletes = Set(try store.outboxItems(for: accountID, in: context).filter { $0.mutation == .delete }.map { $0.entityID.uuidString })
        let missingSessions = journal.sessions.filter { key, entry in
            entry.acked?.deleted == false && entry.conflict == nil && local.sessions[key] == nil && !queuedDeletes.contains(key)
        }.count
        let missingResults = journal.stepResults.filter { key, entry in
            entry.acked?.deleted == false && entry.conflict == nil && local.results[key] == nil && !queuedDeletes.contains(key)
                && journal.sessions[entry.acked?.sessionId ?? ""]?.acked?.deleted != true
        }.count
        let routines = try routinePending(journal: journal, in: context)
        let waiting = journal.unresolvedRoutines.values.filter { $0.reason == "inProgress" }.count
        return Pending(
            unsynced: plan.sessions.count + plan.stepResults.count + routines.unsynced,
            conflicts: journal.conflictCount,
            unresolved: journal.unresolvedCount - waiting,
            unsendable: local.unsendable.count + routines.unsendable,
            missingLocally: missingSessions + missingResults + routines.missingLocally,
            ownerUndetermined: routines.undetermined,
            waitingForWorkout: waiting
        )
    }
}

// MARK: - Wire → local

/// A pulled session's values, or nil when one this device needs is missing.
struct SessionValues {
    var routineId: UUID
    var dayDate: Date
    var startedAt: Date
    var endedAt: Date?
    var status: SessionStatus
    var totalSeconds: Int

    init?(_ r: WorkoutSyncSessionRecord) {
        guard let routine = r.routineId.flatMap(UUID.init(uuidString:)),
              let day = r.dayDate,
              let status = r.status.flatMap(SessionStatus.init(rawValue:)), status != .inProgress,
              let total = r.totalSeconds
        else { return nil }
        routineId = routine
        dayDate = Date(timeIntervalSince1970: TimeInterval(day))
        startedAt = Date(timeIntervalSince1970: TimeInterval(r.startedAt))
        endedAt = r.endedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        self.status = status
        totalSeconds = total
    }

    func apply(to session: Session) {
        session.routineId = routineId
        session.dayDate = dayDate
        session.startedAt = startedAt
        session.endedAt = endedAt
        session.status = status
        session.totalSeconds = totalSeconds
    }
}

/// A pulled set's values. Ids that do not parse make the whole record
/// unrestorable rather than silently dropping a link.
struct StepResultValues {
    var stepId: UUID
    var setIndex: Int
    var done: Bool
    var record: WorkoutSyncStepResultRecord
    var dropParent: UUID?
    var supersetGroup: UUID?

    init?(_ r: WorkoutSyncStepResultRecord) {
        guard let step = r.stepId.flatMap(UUID.init(uuidString:)), let index = r.setIndex, let done = r.done else { return nil }
        if let raw = r.dropParentResultId {
            guard let parent = UUID(uuidString: raw) else { return nil }
            dropParent = parent
        }
        if let raw = r.supersetGroupIdAtExecution {
            guard let group = UUID(uuidString: raw) else { return nil }
            supersetGroup = group
        }
        stepId = step
        setIndex = index
        self.done = done
        record = r
    }

    func apply(to result: StepResult) {
        result.stepId = stepId
        result.setIndex = setIndex
        result.done = done
        result.actualReps = record.reps
        result.weightKg = record.weightKg
        result.memo = record.memo
        // Metadata the record does not speak for keeps the local value; a
        // value that is valid but does not fit the set (an RIR on a timed
        // set) is kept as sent and left out where it is read.
        let unspecified = record.unspecifiedMetadata.keys
        if !unspecified.contains(.durationSeconds) { result.actualDurationSeconds = record.durationSeconds }
        if !unspecified.contains(.repsInReserve) { result.repsInReserve = record.repsInReserve }
        // Kept as sent: an unknown kind stays unknown (and reads as working).
        if !unspecified.contains(.setType) { result.setTypeRaw = record.setType }
        // As sent, never re-linked: the app reads an invalid parent as invalid.
        if !unspecified.contains(.dropParentResultId) { result.dropParentResultId = dropParent }
        if !unspecified.contains(.supersetGroupIdAtExecution) { result.supersetGroupIdAtExecution = supersetGroup }
        if !unspecified.contains(.supersetPositionAtExecution) {
            result.supersetPositionAtExecution = record.supersetPositionAtExecution
        }
        result.plannedSetsAtExecution = record.plannedSetsAtExecution
        result.exerciseIdAtExecution = record.exerciseIdAtExecution
        result.exerciseTitleAtExecution = record.exerciseName
    }
}
