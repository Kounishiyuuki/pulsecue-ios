//
//  WorkoutSyncEngine+Routines.swift
//  Pulse Cue
//
//  Routines in the same pass, journal and rules as workouts (#306):
//
//  - Only a routine whose `ownership` is `.account` for this account is read,
//    sent or written over. Guest, undetermined and unclassified routines are
//    never sent, and a pulled id that collides with one is never applied.
//  - A routine and its steps are one record. Unsynced = differs from what the
//    server acknowledged; sent on that revision; a conflict keeps the local
//    routine and is not re-sent until resolved.
//  - A routine an in-progress workout runs on is neither sent (it may be a
//    Free Workout draft) nor changed from the server: the pulled version
//    waits as unresolved and is applied on a pass after the workout ends.
//  - Steps are replaced as the server lists them; the history of a step
//    (StepResult and its AtExecution fields) is never touched, even when the
//    step itself is removed.
//  - `savedTrainingPlanId` / `planDayIndex` are this device's and not sent;
//    applying a routine from the server leaves them as they were.
//  - What is written here is saved by the coordinator with `RoutineStamping`
//    suspended, so a step keeps the server's `updatedAt` and a routine the
//    server deleted is not queued to be deleted again.
//

import Foundation
import SwiftData

extension WorkoutSyncEngine {

    // MARK: Local → wire

    static func record(for routine: Routine, steps: [Step]) -> RoutineSyncRecord {
        RoutineSyncRecord(
            id: routine.id.uuidString,
            name: routine.name,
            origin: routine.origin.rawValue,
            isPinned: routine.isPinned,
            createdAt: seconds(routine.createdAt),
            updatedAt: seconds(routine.updatedAt),
            steps: steps
                .sorted { ($0.order, $0.id.uuidString) < ($1.order, $1.id.uuidString) }
                .map {
                    RoutineSyncStepRecord(
                        id: $0.id.uuidString, order: $0.order, title: $0.title, sets: $0.sets,
                        repsTarget: $0.repsTarget, restSeconds: $0.restSeconds, note: $0.note,
                        isWarmup: $0.isWarmup, exerciseId: $0.exerciseId,
                        supersetGroupId: $0.supersetGroupId?.uuidString, updatedAt: $0.updatedAt.map(seconds)
                    )
                },
            deleted: false
        )
    }

    /// The server's validation (`syncRoutines.ts`).
    static func isSendable(_ r: RoutineSyncRecord) -> Bool {
        guard let name = r.name, (1...200).contains(name.count), let steps = r.steps, steps.count <= 200,
              let origin = r.origin, origin.range(of: "^[A-Za-z][A-Za-z0-9_]{0,31}$", options: .regularExpression) != nil
        else { return false }
        return steps.allSatisfy { s in
            (1...200).contains(s.title.count) && (0...10_000).contains(s.order) && (1...100).contains(s.sets)
                && (0...10_000).contains(s.repsTarget) && (0...86_400).contains(s.restSeconds) && s.note.count <= 2000
                && (s.exerciseId.map { (1...200).contains($0.count) } ?? true)
        }
    }

    static func acknowledged(_ r: RoutineSyncRecord) -> RoutineSyncRecord { r }

    struct RoutineState {
        var routines: [String: Routine] = [:]
        var records: [String: RoutineSyncRecord] = [:]
        var unsendable: Set<String> = []
        /// Routines an in-progress workout runs on.
        var inUse: Set<UUID> = []
        /// This account's routines that predate V20 and were used by several owners.
        var undetermined = 0
    }

    func routineState(in context: ModelContext) throws -> RoutineState {
        var state = RoutineState()
        guard context.hasRoutineOwnership else { return state }
        state.inUse = try Self.routinesInUse(in: context)
        let account = accountID
        let owned = try context.fetch(FetchDescriptor<Routine>(predicate: #Predicate { $0.ownerAccountID == account }))
            .filter { $0.ownership == .account }
        let ids = Set(owned.map(\.id))
        let steps = Dictionary(grouping: try context.fetch(FetchDescriptor<Step>()).filter { ids.contains($0.routineId) }, by: \.routineId)
        for routine in owned where !state.inUse.contains(routine.id) {
            let key = routine.id.uuidString
            state.routines[key] = routine
            let record = Self.record(for: routine, steps: steps[routine.id] ?? [])
            if Self.isSendable(record) { state.records[key] = record } else { state.unsendable.insert(key) }
        }
        return state
    }

    // MARK: Push

    struct RoutinePushPlan {
        var routines: [WorkoutSyncConditional<RoutineSyncRecord>] = []
        var localOnlyDeletes: [SyncOutboxItem] = []

        func batches(limit: Int = RoutineSyncLimits.maxRoutinesPerUpload) -> [RoutineSyncUploadRequest] {
            stride(from: 0, to: routines.count, by: limit).map {
                RoutineSyncUploadRequest(routines: Array(routines[$0..<min($0 + limit, routines.count)]))
            }
        }
    }

    func routinePushPlan(journal: WorkoutSyncJournal, in context: ModelContext) throws -> RoutinePushPlan {
        let local = try routineState(in: context)
        var plan = RoutinePushPlan()
        var deleted = Set<String>()
        for item in try store.outboxItems(for: accountID, in: context) where item.mutation == .delete && item.entityType == .routine {
            let key = item.entityID.uuidString
            guard let entry = journal.routines[key], entry.conflict == nil else {
                if journal.routines[key] == nil { plan.localOnlyDeletes.append(item) }
                continue
            }
            guard var record = entry.acked else { plan.localOnlyDeletes.append(item); continue }
            deleted.insert(key)
            if record.deleted { continue }
            record = RoutineSyncRecord(id: record.id, name: nil, origin: nil, isPinned: nil, createdAt: nil,
                                       updatedAt: nil, steps: nil, deleted: true)
            plan.routines.append(.init(record: record, baseChangeSeq: entry.changeSeq))
        }
        for (key, record) in local.records.sorted(by: { $0.key < $1.key }) where !deleted.contains(key) {
            let entry = journal.routines[key]
            guard entry?.conflict == nil, entry?.acked != record else { continue }
            plan.routines.append(.init(record: record, baseChangeSeq: entry?.changeSeq))
        }
        return plan
    }

    @discardableResult
    func applyRoutineUpload(
        _ response: RoutineSyncUploadResponse,
        sent: RoutineSyncUploadRequest,
        journal: inout WorkoutSyncJournal,
        in context: ModelContext,
        now: Date = Date()
    ) throws -> Bool {
        guard RoutineSyncCapability.isSupported(routineSyncVersion: response.routineSyncVersion, revisionVersion: response.revisionVersion),
              let accepted = response.accepted, let conflicts = response.conflicts
        else { return false }
        let sentRecords = Dictionary(sent.routines.map { ($0.record.id, $0.record) }, uniquingKeysWith: { a, _ in a })
        for ack in accepted {
            guard let record = sentRecords[ack.id] else { continue }
            journal.routines[ack.id] = .init(changeSeq: ack.changeSeq, acked: record, conflict: nil)
            if record.deleted, let id = UUID(uuidString: ack.id) {
                try store.confirmDeletion(.routine, id, for: accountID, in: context, now: now)
            }
        }
        for conflict in conflicts where sentRecords[conflict.id] != nil {
            var entry = journal.routines[conflict.id] ?? .init(changeSeq: nil, acked: nil, conflict: nil)
            entry.conflict = .init(server: conflict.server?.record, serverChangeSeq: conflict.server?.changeSeq, detectedAt: now)
            journal.routines[conflict.id] = entry
        }
        return true
    }

    // MARK: Pull

    private func fetchRoutine(_ id: UUID, in context: ModelContext) throws -> Routine? {
        try context.fetch(FetchDescriptor<Routine>(predicate: #Predicate { $0.id == id })).first
    }

    private func steps(of routineID: UUID, in context: ModelContext) throws -> [Step] {
        try context.fetch(FetchDescriptor<Step>(predicate: #Predicate { $0.routineId == routineID }))
    }

    /// Applies one page (not saved). Unresolved routines from earlier pages
    /// are tried again first, so one deferred while a workout ran lands now.
    func applyRoutinePull(
        _ page: RoutineSyncPullResponse,
        journal: inout WorkoutSyncJournal,
        in context: ModelContext,
        now: Date = Date()
    ) throws -> PullSummary {
        var summary = PullSummary()
        let retry = journal.unresolvedRoutines.values.map { WorkoutSyncPulled(record: $0.record, changeSeq: $0.changeSeq) }
        journal.unresolvedRoutines = [:]
        let inUse = try Self.routinesInUse(in: context)
        // Newest revision of each id wins when a retry and the page both hold it.
        var latest: [String: WorkoutSyncPulled<RoutineSyncRecord>] = [:]
        for pulled in retry + page.routines where (latest[pulled.record.id]?.changeSeq ?? -1) <= pulled.changeSeq {
            latest[pulled.record.id] = pulled
        }
        for pulled in latest.values.sorted(by: { $0.changeSeq < $1.changeSeq }) {
            try applyRoutine(pulled, inUse: inUse, journal: &journal, in: context, now: now, summary: &summary)
        }
        summary.unresolved = journal.unresolvedCount
        return summary
    }

    private func applyRoutine(
        _ pulled: WorkoutSyncPulled<RoutineSyncRecord>,
        inUse: Set<UUID>,
        journal: inout WorkoutSyncJournal,
        in context: ModelContext,
        now: Date,
        summary: inout PullSummary
    ) throws {
        let server = pulled.record
        let key = server.id
        func hold(_ reason: String) {
            journal.unresolvedRoutines[key] = .init(record: server, changeSeq: pulled.changeSeq, reason: reason)
        }
        guard let id = UUID(uuidString: key) else { return hold("id") }
        // Already acknowledged at this revision or later (a page pulled again).
        if let seen = journal.routines[key]?.changeSeq, seen >= pulled.changeSeq, journal.routines[key]?.conflict == nil { return }
        let entry = journal.routines[key]
        let local = try fetchRoutine(id, in: context)
        if let local, local.ownership != .account || local.ownerAccountID != accountID {
            summary.foreignCollisions += 1
            return
        }
        if inUse.contains(id) { return hold("inProgress") }
        let localRecord = try local.map { Self.record(for: $0, steps: try steps(of: $0.id, in: context)) }

        if server.deleted {
            guard let local else {
                journal.routines[key] = .init(changeSeq: pulled.changeSeq, acked: server, conflict: nil)
                return
            }
            guard entry?.conflict == nil, let localRecord, entry?.acked == localRecord else {
                markRoutineConflict(&journal, key, entry, server, pulled.changeSeq, now, &summary)
                return
            }
            for step in try steps(of: id, in: context) { context.delete(step) }
            context.delete(local)
            try store.confirmDeletion(.routine, id, for: accountID, in: context, now: now)
            journal.routines[key] = .init(changeSeq: pulled.changeSeq, acked: server, conflict: nil)
            summary.deleted += 1
            return
        }

        guard let values = RoutineValues(server) else { return hold("fields") }
        if let local, let localRecord {
            if localRecord == server {
                journal.routines[key] = .init(changeSeq: pulled.changeSeq, acked: server, conflict: nil)
                return
            }
            guard entry?.conflict == nil, let acked = entry?.acked, acked == localRecord else {
                markRoutineConflict(&journal, key, entry, server, pulled.changeSeq, now, &summary)
                return
            }
            guard try write(values, to: local, in: context) else { return hold("stepCollision") }
            summary.updated += 1
        } else {
            if try store.isTombstoned(.routine, id, for: accountID, in: context) { return }
            let routine = Routine(id: id, name: values.name, createdAt: values.createdAt, updatedAt: values.updatedAt,
                                  isPinned: values.isPinned, origin: values.origin)
            routine.ownership = .account
            routine.ownerAccountID = accountID
            guard try stepsAreFree(values, for: id, in: context) else { return hold("stepCollision") }
            context.insert(routine)
            _ = try write(values, to: routine, in: context)
            summary.created += 1
        }
        journal.routines[key] = .init(changeSeq: pulled.changeSeq, acked: Self.acknowledged(server), conflict: nil)
    }

    /// A step id the server lists must not already belong to another routine
    /// here; moving it would rewrite that routine without its owner knowing.
    private func stepsAreFree(_ values: RoutineValues, for routineID: UUID, in context: ModelContext) throws -> Bool {
        for step in values.steps {
            let stepID = step.id
            if let existing = try context.fetch(FetchDescriptor<Step>(predicate: #Predicate { $0.id == stepID })).first,
               existing.routineId != routineID {
                return false
            }
        }
        return true
    }

    /// Replaces the routine's fields and steps with the server's. Steps not
    /// listed are removed; their recorded sets are left exactly as they are.
    private func write(_ values: RoutineValues, to routine: Routine, in context: ModelContext) throws -> Bool {
        guard try stepsAreFree(values, for: routine.id, in: context) else { return false }
        routine.name = values.name
        routine.origin = values.origin
        routine.isPinned = values.isPinned
        routine.createdAt = values.createdAt
        routine.updatedAt = values.updatedAt
        let existing = Dictionary(try steps(of: routine.id, in: context).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let listed = Set(values.steps.map(\.id))
        for (id, step) in existing where !listed.contains(id) { context.delete(step) }
        for value in values.steps {
            let step = existing[value.id] ?? {
                let created = Step(id: value.id, routineId: routine.id, order: value.order, title: value.title,
                                   sets: value.sets, repsTarget: value.repsTarget, restSeconds: value.restSeconds)
                context.insert(created)
                return created
            }()
            step.order = value.order
            step.title = value.title
            step.sets = value.sets
            step.repsTarget = value.repsTarget
            step.restSeconds = value.restSeconds
            step.note = value.note
            step.isWarmup = value.isWarmup
            step.exerciseId = value.exerciseId
            step.supersetGroupId = value.supersetGroupId
            step.ownerAccountID = accountID
            step.updatedAt = value.updatedAt
        }
        return true
    }

    private func markRoutineConflict(
        _ journal: inout WorkoutSyncJournal, _ key: String, _ entry: WorkoutSyncJournal.Entry<RoutineSyncRecord>?,
        _ server: RoutineSyncRecord, _ changeSeq: Int, _ now: Date, _ summary: inout PullSummary
    ) {
        var updated = entry ?? .init(changeSeq: nil, acked: nil, conflict: nil)
        updated.conflict = .init(server: server, serverChangeSeq: changeSeq, detectedAt: updated.conflict?.detectedAt ?? now)
        journal.routines[key] = updated
        summary.conflicts += 1
    }

    // MARK: Resolve

    func resolveRoutine(_ key: String, _ resolution: Resolution, journal: inout WorkoutSyncJournal, in context: ModelContext, now: Date = Date()) throws {
        guard var entry = journal.routines[key], let conflict = entry.conflict, let id = UUID(uuidString: key) else {
            throw ResolveError.noConflict
        }
        let local = try fetchRoutine(id, in: context)
        if let local, local.ownership != .account || local.ownerAccountID != accountID { throw ResolveError.noConflict }
        switch resolution {
        case .useLocal:
            if conflict.server?.deleted == true { throw ResolveError.serverRecordDeleted }
            entry = .init(changeSeq: conflict.serverChangeSeq, acked: conflict.server, conflict: nil)
        case .useServer:
            guard let server = conflict.server else {
                entry = .init(changeSeq: nil, acked: nil, conflict: nil)
                break
            }
            if try Self.routinesInUse(in: context).contains(id) {
                throw ResolveError.cannotRestore
            }
            if server.deleted {
                if let local {
                    for step in try steps(of: id, in: context) { context.delete(step) }
                    context.delete(local)
                }
                try store.confirmDeletion(.routine, id, for: accountID, in: context, now: now)
            } else {
                guard let values = RoutineValues(server) else { throw ResolveError.cannotRestore }
                let routine = local ?? {
                    let created = Routine(id: id, name: values.name, origin: values.origin)
                    created.ownership = .account
                    created.ownerAccountID = accountID
                    context.insert(created)
                    return created
                }()
                guard try write(values, to: routine, in: context) else { throw ResolveError.cannotRestore }
            }
            entry = .init(changeSeq: conflict.serverChangeSeq, acked: server, conflict: nil)
        }
        journal.routines[key] = entry
    }

    /// Routines an in-progress workout is using. Narrowed in the store to
    /// sessions with no end yet — a running workout never has one — and then
    /// checked by status in memory: predicates over the Codable status enum
    /// are not reliable in SwiftData.
    static func routinesInUse(in context: ModelContext) throws -> Set<UUID> {
        let open = try context.fetch(FetchDescriptor<Session>(predicate: #Predicate { $0.endedAt == nil }))
        return Set(open.filter { $0.status == .inProgress }.map(\.routineId))
    }

    // MARK: Status

    func routinePending(journal: WorkoutSyncJournal, in context: ModelContext) throws -> (unsynced: Int, unsendable: Int, missingLocally: Int, undetermined: Int) {
        let plan = try routinePushPlan(journal: journal, in: context)
        let local = try routineState(in: context)
        let queued = Set(try store.outboxItems(for: accountID, in: context).filter { $0.mutation == .delete && $0.entityType == .routine }.map { $0.entityID.uuidString })
        let inUse = Set(local.inUse.map(\.uuidString))
        let missing = journal.routines.filter { key, entry in
            entry.acked?.deleted == false && entry.conflict == nil && local.routines[key] == nil && !queued.contains(key) && !inUse.contains(key)
        }.count
        let undetermined = RoutineOwnership.undetermined.rawValue
        let unclear = context.hasRoutineOwnership
            ? try context.fetchCount(FetchDescriptor<Routine>(predicate: #Predicate { $0.ownershipRaw == undetermined })) : 0
        return (plan.routines.count, local.unsendable.count, missing, unclear)
    }
}

/// A pulled routine's values, or nil when one this device needs is missing
/// or not understood (an origin a newer app added).
struct RoutineValues {
    struct StepValues {
        var id: UUID
        var order: Int
        var title: String
        var sets: Int
        var repsTarget: Int
        var restSeconds: Int
        var note: String
        var isWarmup: Bool
        var exerciseId: String?
        var supersetGroupId: UUID?
        var updatedAt: Date?
    }

    var name: String
    var origin: RoutineOrigin
    var isPinned: Bool
    var createdAt: Date
    var updatedAt: Date
    var steps: [StepValues]

    init?(_ r: RoutineSyncRecord) {
        guard !r.deleted, let name = r.name, let originRaw = r.origin, let origin = RoutineOrigin(rawValue: originRaw),
              let isPinned = r.isPinned, let created = r.createdAt, let updated = r.updatedAt, let steps = r.steps
        else { return nil }
        var values: [StepValues] = []
        for s in steps {
            guard let id = UUID(uuidString: s.id) else { return nil }
            var group: UUID?
            if let raw = s.supersetGroupId {
                guard let parsed = UUID(uuidString: raw) else { return nil }
                group = parsed
            }
            values.append(StepValues(id: id, order: s.order, title: s.title, sets: s.sets, repsTarget: s.repsTarget,
                                     restSeconds: s.restSeconds, note: s.note, isWarmup: s.isWarmup, exerciseId: s.exerciseId,
                                     supersetGroupId: group, updatedAt: s.updatedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }))
        }
        guard Set(values.map(\.id)).count == values.count else { return nil }
        self.name = name
        self.origin = origin
        self.isPinned = isPinned
        self.createdAt = Date(timeIntervalSince1970: TimeInterval(created))
        self.updatedAt = Date(timeIntervalSince1970: TimeInterval(updated))
        self.steps = values
    }
}
