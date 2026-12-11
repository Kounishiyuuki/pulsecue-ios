//
//  RoutineOwnershipMigrationTests.swift
//  Pulse CueTests
//
//  V19 → V20 (#306): a real V19 store, migrated, then classified by
//  `RoutineOwnershipBackfill` the way the app does at launch.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

@MainActor
struct RoutineOwnershipMigrationTests {

    private static func shape(_ schema: any VersionedSchema.Type, _ entity: String) -> Set<String> {
        let attributes = Schema(versionedSchema: schema).entitiesByName[entity]?.attributes ?? []
        return Set(attributes.map { "\($0.name)|\($0.isOptional)|\($0.isUnique)|\(String(describing: $0.valueType))" })
    }

    private static func storeURL() throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pulsecue-v19to20-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("store.sqlite"))
    }

    private static func openV20(_ url: URL) throws -> ModelContext {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(for: schema, migrationPlan: PulseCueMigrationPlan.self,
                                           configurations: ModelConfiguration(schema: schema, url: url))
        return ModelContext(container)
    }

    @Test("V20 adds exactly the four optional ownership fields and changes nothing else")
    func v20OnlyAddsOwnershipFields() {
        let uuid = String(describing: Optional<UUID>.self)
        let string = String(describing: Optional<String>.self)
        let date = String(describing: Optional<Date>.self)
        #expect(Self.shape(PulseCueSchemaV20.self, "Routine").subtracting(Self.shape(PulseCueSchemaV19.self, "Routine"))
                == ["ownerAccountID|true|false|\(uuid)", "ownershipRaw|true|false|\(string)"])
        #expect(Self.shape(PulseCueSchemaV19.self, "Routine").isSubset(of: Self.shape(PulseCueSchemaV20.self, "Routine")))
        #expect(Self.shape(PulseCueSchemaV20.self, "Step").subtracting(Self.shape(PulseCueSchemaV19.self, "Step"))
                == ["ownerAccountID|true|false|\(uuid)", "updatedAt|true|false|\(date)"])
        #expect(Self.shape(PulseCueSchemaV19.self, "Step").isSubset(of: Self.shape(PulseCueSchemaV20.self, "Step")))
        let names = Set(Schema(versionedSchema: PulseCueSchemaV19.self).entitiesByName.keys)
        #expect(names == Set(Schema(versionedSchema: PulseCueSchemaV20.self).entitiesByName.keys))
        for name in names.subtracting(["Routine", "Step"]) {
            #expect(Self.shape(PulseCueSchemaV19.self, name) == Self.shape(PulseCueSchemaV20.self, name), "\(name)")
        }
    }

    @Test("A real V19 store reaches V20 intact, and each routine's owner comes only from its sessions")
    func v19StoreReachesV20AndIsClassifiedFromSessions() throws {
        let (dir, url) = try Self.storeURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let x = UUID(), y = UUID()
        let mine = UUID(), shared = UUID(), guestUsed = UUID(), unused = UUID(), hidden = UUID(), orphaned = UUID()
        let bench = UUID(), row = UUID(), hiddenStep = UUID(), sharedStep = UUID(), unusedStep = UUID()
        let s1 = UUID(), s2 = UUID(), s3 = UUID(), s4 = UUID(), s5 = UUID()
        let parent = UUID(), drop = UUID(), warm = UUID(), timed = UUID(), partner = UUID()
        let group = UUID()
        let created = Date(timeIntervalSince1970: 1_700_000_000), edited = Date(timeIntervalSince1970: 1_750_000_000)
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            let schema = Schema(versionedSchema: PulseCueSchemaV19.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let c = ModelContext(container)
            c.insert(PulseCueSchemaV11.Routine(id: mine, name: "胸の日", createdAt: created, updatedAt: edited, isPinned: true))
            c.insert(PulseCueSchemaV11.Routine(id: shared, name: "共用", createdAt: created, updatedAt: edited))
            c.insert(PulseCueSchemaV11.Routine(id: guestUsed, name: "ゲスト", createdAt: created, updatedAt: edited))
            c.insert(PulseCueSchemaV11.Routine(id: unused, name: "未使用", createdAt: created, updatedAt: edited, origin: nil))
            c.insert(PulseCueSchemaV11.Routine(id: hidden, name: "フリー", createdAt: created, updatedAt: edited, origin: .freeWorkout))
            c.insert(PulseCueSchemaV11.Routine(id: orphaned, name: "履歴削除済み", createdAt: created, updatedAt: edited, origin: .workoutGenerated))
            c.insert(PulseCueSchemaV19.Step(id: bench, routineId: mine, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 8, restSeconds: 120, note: "n", exerciseId: "bench_press", supersetGroupId: group))
            c.insert(PulseCueSchemaV19.Step(id: row, routineId: mine, order: 1, title: "ロウ", sets: 3, repsTarget: 10, restSeconds: 90, isWarmup: true, supersetGroupId: group))
            c.insert(PulseCueSchemaV19.Step(id: hiddenStep, routineId: hidden, order: 0, title: "プランク", sets: 1, repsTarget: 1, restSeconds: 60, exerciseId: "plank"))
            c.insert(PulseCueSchemaV19.Step(id: sharedStep, routineId: shared, order: 0, title: "スクワット", sets: 5, repsTarget: 5, restSeconds: 180))
            c.insert(PulseCueSchemaV19.Step(id: unusedStep, routineId: unused, order: 0, title: "デッド", sets: 1, repsTarget: 5, restSeconds: 200))
            c.insert(Session(id: s1, routineId: mine, dayDate: day, ownerAccountID: x))
            c.insert(Session(id: s2, routineId: shared, dayDate: day, ownerAccountID: x))
            c.insert(Session(id: s3, routineId: shared, dayDate: day, ownerAccountID: y))
            c.insert(Session(id: s4, routineId: guestUsed, dayDate: day, ownerAccountID: nil))
            c.insert(Session(id: s5, routineId: hidden, dayDate: day, ownerAccountID: x))
            c.insert(StepResult(id: parent, sessionId: s1, stepId: bench, setIndex: 1, done: true, actualReps: 8, memo: "m", ownerAccountID: x, weightKg: 80, plannedSetsAtExecution: 3, exerciseIdAtExecution: "bench_press", exerciseTitleAtExecution: "ベンチプレス", repsInReserve: 2, supersetGroupIdAtExecution: group, supersetPositionAtExecution: 0))
            c.insert(StepResult(id: drop, sessionId: s1, stepId: bench, setIndex: 3, done: true, actualReps: 6, ownerAccountID: x, weightKg: 60, plannedSetsAtExecution: 3, exerciseIdAtExecution: "bench_press", exerciseTitleAtExecution: "ベンチプレス", setTypeRaw: "drop", dropParentResultId: parent, supersetGroupIdAtExecution: group, supersetPositionAtExecution: 0))
            c.insert(StepResult(id: warm, sessionId: s1, stepId: row, setIndex: 0, done: true, actualReps: 12, ownerAccountID: x, weightKg: 30, plannedSetsAtExecution: 3, exerciseTitleAtExecution: "ロウ", setTypeRaw: "warmup", supersetGroupIdAtExecution: group, supersetPositionAtExecution: 1))
            c.insert(StepResult(id: partner, sessionId: s1, stepId: row, setIndex: 1, done: false, ownerAccountID: x, plannedSetsAtExecution: 3, exerciseTitleAtExecution: "ロウ", supersetGroupIdAtExecution: group, supersetPositionAtExecution: 1))
            c.insert(StepResult(id: timed, sessionId: s5, stepId: hiddenStep, setIndex: 0, done: true, ownerAccountID: x, plannedSetsAtExecution: 1, exerciseIdAtExecution: "plank", exerciseTitleAtExecution: "プランク", actualDurationSeconds: 45))
            try c.save()
        }

        do {
            let c = try Self.openV20(url)
            // Migrated, not yet classified: nothing is anyone's yet.
            let routines = try c.fetch(FetchDescriptor<Routine>())
            #expect(Set(routines.map(\.id)) == [mine, shared, guestUsed, unused, hidden, orphaned])
            #expect(routines.allSatisfy { $0.ownership == nil && $0.ownerAccountID == nil })
            #expect(try c.fetch(FetchDescriptor<Step>()).allSatisfy { $0.ownerAccountID == nil && $0.updatedAt == nil })

            let summary = RoutineOwnershipBackfill.run(in: c, defaults: Self.emptyDefaults())
            #expect(summary == .init(account: 2, guest: 0, undetermined: 4))
        }

        let c = try Self.openV20(url)
        func routine(_ id: UUID) throws -> Routine { try #require(try c.fetch(FetchDescriptor<Routine>()).first { $0.id == id }) }
        func step(_ id: UUID) throws -> Step { try #require(try c.fetch(FetchDescriptor<Step>()).first { $0.id == id }) }

        // One owner → that account. Fields as they were.
        let m = try routine(mine)
        #expect(m.ownership == .account && m.ownerAccountID == x)
        #expect(m.name == "胸の日" && m.createdAt == created && m.updatedAt == edited && m.isPinned && m.origin == .userSaved)
        // Two owners → undetermined, nobody's.
        #expect(try routine(shared).ownership == .undetermined && routine(shared).ownerAccountID == nil)
        #expect(try step(sharedStep).ownerAccountID == nil)
        // Used signed out, never used, or its history deleted, on a device
        // accounts have used → undetermined: an account's deleted workout may
        // have used it, so it is never offered to whoever signs in next.
        for id in [guestUsed, unused, orphaned] {
            #expect(try routine(id).ownership == .undetermined && routine(id).ownerAccountID == nil)
        }
        #expect(try routine(unused).origin == .userSaved)
        #expect(try routine(orphaned).origin == .workoutGenerated)
        // Hidden Free Workout routine: its session's owner, still hidden.
        let h = try routine(hidden)
        #expect(h.ownership == .account && h.ownerAccountID == x && h.origin == .freeWorkout)
        #expect(try step(hiddenStep).ownerAccountID == x)

        // Steps follow their routine, every field intact, no invented edit time.
        let b = try step(bench)
        #expect(b.ownerAccountID == x && b.updatedAt == nil)
        #expect(b.routineId == mine && b.order == 0 && b.title == "ベンチプレス" && b.sets == 3 && b.repsTarget == 8)
        #expect(b.restSeconds == 120 && b.note == "n" && b.exerciseId == "bench_press" && b.supersetGroupId == group && !b.isWarmup)
        let r = try step(row)
        #expect(r.isWarmup && r.supersetGroupId == group && r.order == 1 && r.ownerAccountID == x && r.updatedAt == nil)
        #expect(try step(unusedStep).ownerAccountID == nil)

        // Sessions and results exactly as recorded.
        let sessions = try c.fetch(FetchDescriptor<Session>())
        #expect(Set(sessions.map(\.id)) == [s1, s2, s3, s4, s5])
        #expect(sessions.first { $0.id == s4 }?.ownerAccountID == nil && sessions.first { $0.id == s3 }?.ownerAccountID == y)
        let results = try c.fetch(FetchDescriptor<StepResult>())
        #expect(results.count == 5)
        let p = try #require(results.first { $0.id == parent })
        #expect(p.actualReps == 8 && p.weightKg == 80 && p.memo == "m" && p.repsInReserve == 2 && p.setTypeRaw == nil)
        #expect(p.supersetGroupIdAtExecution == group && p.supersetPositionAtExecution == 0 && p.plannedSetsAtExecution == 3)
        #expect(p.exerciseIdAtExecution == "bench_press" && p.exerciseTitleAtExecution == "ベンチプレス" && p.ownerAccountID == x)
        let d = try #require(results.first { $0.id == drop })
        #expect(d.setType == .drop && d.dropParentResultId == parent && d.setIndex == 3 && d.weightKg == 60)
        #expect(results.first { $0.id == warm }?.setType == .warmup)
        #expect(results.first { $0.id == partner }?.supersetPositionAtExecution == 1)
        #expect(results.first { $0.id == timed }?.actualDurationSeconds == 45)

        // A second launch changes nothing, and the store reopens again.
        #expect(RoutineOwnershipBackfill.run(in: c, defaults: Self.emptyDefaults()) == .init())
        let again = try Self.openV20(url)
        #expect(try again.fetch(FetchDescriptor<Routine>()).first { $0.id == shared }?.ownership == .undetermined)
        #expect(try again.fetch(FetchDescriptor<Step>()).first { $0.id == bench }?.updatedAt == nil)
    }

    private static func emptyDefaults() -> UserDefaults {
        let name = "pulsecue-backfill-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("Without any sign of an account, unused and guest-used routines are a guest's; one trace of an account makes them undetermined")
    func guestClassificationNeedsADeviceThatNeverHadAnAccount() throws {
        func classify(_ prepare: (ModelContext, UserDefaults) -> Void) throws -> [RoutineOwnership?] {
            let c = try Self.context()
            let used = Routine(name: "ゲスト使用"), unused = Routine(name: "未使用")
            RoutineStamping.withoutStamping {
                c.insert(used)
                c.insert(unused)
                c.insert(Session(routineId: used.id, dayDate: Date(), ownerAccountID: nil))
            }
            let defaults = Self.emptyDefaults()
            prepare(c, defaults)
            try RoutineStamping.withoutStamping { try c.save() }
            RoutineOwnershipBackfill.run(in: c, defaults: defaults)
            return [used.ownership, unused.ownership]
        }
        #expect(try classify { _, _ in } == [.guest, .guest])
        // Used by a guest and by an account: whose it is cannot be told.
        #expect(try classify { c, _ in
            let used = try! c.fetch(FetchDescriptor<Routine>()).first { $0.name == "ゲスト使用" }!
            c.insert(Session(routineId: used.id, dayDate: Date(), ownerAccountID: UUID()))
        } == [.undetermined, .undetermined])
        // A confirmed sign-in, with every workout of that account since deleted.
        #expect(try classify { _, d in d.set(UUID().uuidString, forKey: WorkoutDataScopeResolver.lastConfirmedAccountKey) }
                == [.undetermined, .undetermined])
        // An account's day log is enough.
        #expect(try classify { c, _ in c.insert(DayLog(date: Date(), ownerAccountID: UUID())) } == [.undetermined, .undetermined])
        // A deletion still being cleaned up.
        #expect(try classify { c, _ in c.insert(PendingAccountLocalCleanup(accountID: UUID())) } == [.undetermined, .undetermined])
    }

    @Test("An older store (V17) reaches V20 through every stage")
    func v17StoreReachesV20() throws {
        let (dir, url) = try Self.storeURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = UUID(), routineID = UUID(), stepID = UUID()
        do {
            let schema = Schema(versionedSchema: PulseCueSchemaV17.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let c = ModelContext(container)
            c.insert(PulseCueSchemaV11.Routine(id: routineID, name: "既存"))
            c.insert(PulseCueSchemaV4.Step(id: stepID, routineId: routineID, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 8, restSeconds: 90))
            c.insert(Session(routineId: routineID, dayDate: Date(), ownerAccountID: owner))
            try c.save()
        }
        let c = try Self.openV20(url)
        RoutineOwnershipBackfill.run(in: c)
        let routine = try #require(try c.fetch(FetchDescriptor<Routine>()).first)
        #expect(routine.id == routineID && routine.ownership == .account && routine.ownerAccountID == owner)
        #expect(try c.fetch(FetchDescriptor<Step>()).first?.ownerAccountID == owner)
    }

    // MARK: - Stamping

    private static func context() throws -> ModelContext {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        return ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)))
    }

    @Test func aNewRoutineAndItsStepsTakeTheScopeTheyWereMadeIn() throws {
        let c = try Self.context()
        let account = UUID(), now = Date(timeIntervalSince1970: 1_900_000_000)
        let routine = Routine(name: "新規")
        c.insert(routine)
        let step = Step(routineId: routine.id, order: 0, title: "ベンチ", sets: 3, repsTarget: 8, restSeconds: 90)
        c.insert(step)
        RoutineStamping.stamp(c, scope: .account(account), now: now)
        #expect(routine.ownership == .account && routine.ownerAccountID == account)
        #expect(step.ownerAccountID == account && step.updatedAt == now)

        let guest = Routine(name: "ゲスト")
        c.insert(guest)
        RoutineStamping.stamp(c, scope: .guest, now: now)
        #expect(guest.ownership == .guest && guest.ownerAccountID == nil)

        let early = Routine(name: "起動直後")
        c.insert(early)
        RoutineStamping.stamp(c, scope: .undetermined, now: now)
        #expect(early.ownership == nil)
    }

    @Test func anEditedStepGetsUpdatedAtAndAStepAddedToAnExistingRoutineItsOwner() throws {
        let c = try Self.context()
        let account = UUID()
        let routine = Routine(name: "既存")
        routine.ownership = .account
        routine.ownerAccountID = account
        let step = Step(routineId: routine.id, order: 0, title: "ベンチ", sets: 3, repsTarget: 8, restSeconds: 90)
        c.insert(routine)
        c.insert(step)
        try RoutineStamping.withoutStamping { try c.save() }
        step.restSeconds = 60
        let added = Step(routineId: routine.id, order: 1, title: "ロウ", sets: 3, repsTarget: 10, restSeconds: 90)
        c.insert(added)
        let later = Date(timeIntervalSince1970: 1_900_000_100)
        // Signed in as someone else now: the step still follows its routine.
        RoutineStamping.stamp(c, scope: .account(UUID()), now: later)
        #expect(step.updatedAt == later)
        #expect(added.ownerAccountID == account && added.updatedAt == later)
        #expect(routine.ownerAccountID == account)
    }

    @Test func suspendedStampingLeavesRowsExactlyAsGiven() throws {
        let c = try Self.context()
        let routine = Routine(name: "同期で受信")
        c.insert(routine)
        RoutineStamping.withoutStamping {
            RoutineStamping.stamp(c, scope: .account(UUID()), now: Date())
        }
        #expect(routine.ownership == nil)
    }

    /// The mechanism the hook relies on: what a `willSave` observer writes is
    /// part of that save.
    @Test func changesMadeInWillSaveArePersisted() throws {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let c = ModelContext(container)
        let account = UUID()
        // Writes directly: the app's own hook may also be installed in this
        // process, and it runs first.
        let token = NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: c, queue: nil) { _ in
            MainActor.assumeIsolated {
                for routine in c.insertedModelsArray.compactMap({ $0 as? Routine }) { routine.ownerAccountID = account }
                for step in c.insertedModelsArray.compactMap({ $0 as? Step }) { step.ownerAccountID = account }
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let routine = Routine(name: "保存時")
        let id = routine.id
        c.insert(routine)
        c.insert(Step(routineId: id, order: 0, title: "ベンチ", sets: 3, repsTarget: 8, restSeconds: 90))
        try c.save()
        let fresh = ModelContext(container)
        let stored = try #require(try fresh.fetch(FetchDescriptor<Routine>(predicate: #Predicate { $0.id == id })).first)
        #expect(stored.ownerAccountID == account)
        #expect(try fresh.fetch(FetchDescriptor<Step>()).first?.ownerAccountID == account)
    }
}
