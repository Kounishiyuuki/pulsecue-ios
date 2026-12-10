//
//  RoutineOwnership.swift
//  Pulse Cue
//
//  Who a routine and its steps belong to (V20), and when a step last changed.
//
//  Two writers, and only these:
//
//  - `RoutineOwnershipBackfill` classifies pre-V20 rows once, from the
//    sessions that used each routine. It never looks at who is signed in:
//    a routine one account used is that account's; one only guests used, or
//    nobody used, is a guest's (offered through adoption, never assumed); one
//    used by more than one owner is `undetermined`, kept for local use and
//    never synced or adopted. Step ids, routine ids and every other field are
//    left as they are.
//
//  - `RoutineStamping`, on every save of any context: a routine or step
//    inserted without ownership takes the scope it was made in, a step
//    inserted or changed gets `updatedAt`, and an account's routine that is
//    deleted queues its deletion for sync. One hook instead of one line in
//    each of the many places routines are created and edited, so a new
//    editing path cannot forget it.
//

import Foundation
import SwiftData

extension ModelContext {
    /// Whether this store's `Routine` has V20's ownership. Only an older
    /// schema opened directly (migration tests) lacks it; querying the field
    /// there would throw from inside Core Data.
    var hasRoutineOwnership: Bool {
        container.schema.entitiesByName["Routine"]?.attributes.contains { $0.name == "ownershipRaw" } ?? false
    }
}

@MainActor
enum RoutineOwnershipBackfill {

    struct Summary: Equatable {
        var account = 0
        var guest = 0
        var undetermined = 0
    }

    /// Idempotent: only routines with no ownership yet are touched. Never
    /// fatal: a failed pass leaves them unclassified (not synced) and the next
    /// launch tries again.
    @discardableResult
    static func run(in context: ModelContext) -> Summary {
        (try? classify(in: context)) ?? Summary()
    }

    static func classify(in context: ModelContext) throws -> Summary {
        guard context.hasRoutineOwnership else { return Summary() }
        let unclassified = try context.fetch(FetchDescriptor<Routine>(predicate: #Predicate { $0.ownershipRaw == nil }))
        guard !unclassified.isEmpty else { return Summary() }

        var owners: [UUID: Set<UUID?>] = [:]
        for session in try context.fetch(FetchDescriptor<Session>()) {
            owners[session.routineId, default: []].insert(session.ownerAccountID)
        }
        let ids = Set(unclassified.map(\.id))
        let steps = try context.fetch(FetchDescriptor<Step>()).filter { ids.contains($0.routineId) }
        let stepsByRoutine = Dictionary(grouping: steps, by: \.routineId)

        var summary = Summary()
        RoutineStamping.withoutStamping {
            for routine in unclassified {
                let used = owners[routine.id] ?? []
                let owner: UUID?
                if used.count > 1 {
                    routine.ownership = .undetermined
                    owner = nil
                    summary.undetermined += 1
                } else if let only = used.first, let account = only {
                    routine.ownership = .account
                    owner = account
                    summary.account += 1
                } else {
                    // Used only signed out, or never used (its sessions may
                    // have been deleted): a guest's, adopted only on request.
                    routine.ownership = .guest
                    owner = nil
                    summary.guest += 1
                }
                routine.ownerAccountID = owner
                for step in stepsByRoutine[routine.id] ?? [] {
                    step.ownerAccountID = owner
                }
            }
        }
        try RoutineStamping.withoutStamping { try context.save() }
        return summary
    }
}

@MainActor
enum RoutineStamping {

    /// While positive, saves are not stamped: the backfill and sync write
    /// ownership and remote values that must stay exactly as given.
    private static var suspended = 0
    private static var observer: NSObjectProtocol?

    /// Once per process. `scope` is read at save time.
    static func install(scope: @escaping @MainActor () -> WorkoutDataScope, now: @escaping () -> Date = Date.init) {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: nil, queue: nil) { note in
            // The app writes routines on the main context only. A save on
            // another thread is left unstamped rather than crossing actors.
            guard Thread.isMainThread, let context = note.object as? ModelContext else { return }
            MainActor.assumeIsolated {
                stamp(context, scope: scope(), now: now())
            }
        }
    }

    static func withoutStamping<T>(_ body: () throws -> T) rethrows -> T {
        suspended += 1
        defer { suspended -= 1 }
        return try body()
    }

    /// What one save adds. Exposed for tests.
    static func stamp(_ context: ModelContext, scope: WorkoutDataScope, now: Date) {
        guard suspended == 0 else { return }
        let inserted = context.insertedModelsArray
        let newRoutines = inserted.compactMap { $0 as? Routine }
        for routine in newRoutines where routine.ownership == nil {
            switch scope {
            case let .account(id):
                routine.ownership = .account
                routine.ownerAccountID = id
            case .guest:
                routine.ownership = .guest
                routine.ownerAccountID = nil
            case .undetermined:
                // Scope not known yet: left for the backfill, which decides
                // from the sessions, never from whoever signs in next.
                break
            }
        }
        let routinesByID = Dictionary(newRoutines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for step in inserted.compactMap({ $0 as? Step }) {
            let routineID = step.routineId
            let routine = routinesByID[routineID]
                ?? (try? context.fetch(FetchDescriptor<Routine>(predicate: #Predicate { $0.id == routineID })).first)
            step.ownerAccountID = routine?.ownerAccountID
            step.updatedAt = now
        }
        for step in context.changedModelsArray.compactMap({ $0 as? Step }) {
            step.updatedAt = now
        }
        // A deleted routine of the account is told to the server, in this
        // same save. Whatever screen deleted it, none has to remember to.
        for routine in context.deletedModelsArray.compactMap({ $0 as? Routine }) {
            try? AccountScopedSyncStore().recordRoutineDeletion(routine, in: context, now: now)
        }
    }
}
