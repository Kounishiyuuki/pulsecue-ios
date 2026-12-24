//
//  LocalBackupTests.swift
//  Pulse CueTests
//
//  Backup format, integrity checks, and the restore rules: add only, never
//  overwrite, idempotent, owner-checked, atomic, with a safety copy.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

@MainActor
struct LocalBackupTests {

    static let account = UUID()
    static let other = UUID()

    private func container() throws -> ModelContainer {
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        return try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
    }

    private func defaults() -> UserDefaults {
        let name = "LocalBackupTests-\(UUID().uuidString)"
        return UserDefaults(suiteName: name)!
    }

    private func safetyDirectory() -> URL {
        URL.temporaryDirectory.appending(path: "LocalBackupTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    /// One owner's representative data: a routine with a step, a finished
    /// workout with a warm-up, a working set and a drop, a gym with machines,
    /// a plan, a meal, a day log and a profile.
    @discardableResult
    private func seed(_ context: ModelContext, owner: UUID?) throws -> (session: Session, routine: Routine) {
        let routine = Routine(name: "上半身")
        routine.ownership = owner == nil ? .guest : .account
        routine.ownerAccountID = owner
        context.insert(routine)
        let step = Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: 3, repsTarget: 8, restSeconds: 120, exerciseId: "bench_press")
        step.ownerAccountID = owner
        context.insert(step)
        let start = Date(timeIntervalSinceReferenceDate: 788_000_000.123456)
        let session = Session(routineId: routine.id, dayDate: Calendar.current.startOfDay(for: start), startedAt: start,
                              endedAt: start.addingTimeInterval(1800), status: .completed, totalSeconds: 1800, ownerAccountID: owner)
        context.insert(session)
        let working = StepResult(sessionId: session.id, stepId: step.id, setIndex: 1, done: true, actualReps: 8, memo: "=SUM(A1), \"重い\"",
                                 ownerAccountID: owner, weightKg: 82.5, plannedSetsAtExecution: 3,
                                 exerciseIdAtExecution: "bench_press", exerciseTitleAtExecution: "ベンチプレス", repsInReserve: 1)
        context.insert(StepResult(sessionId: session.id, stepId: step.id, setIndex: 0, done: true, actualReps: 10, ownerAccountID: owner,
                                  weightKg: 40, exerciseIdAtExecution: "bench_press", exerciseTitleAtExecution: "ベンチプレス",
                                  setTypeRaw: WorkoutSetType.warmup.storedRawValue))
        context.insert(working)
        context.insert(StepResult(sessionId: session.id, stepId: step.id, setIndex: 2, done: true, actualReps: 10, ownerAccountID: owner,
                                  weightKg: 60, exerciseIdAtExecution: "bench_press", exerciseTitleAtExecution: "ベンチプレス",
                                  setTypeRaw: WorkoutSetType.drop.storedRawValue, dropParentResultId: working.id))
        let gym = Gym(name: "ホームジム", isActive: true)
        context.insert(gym)
        context.insert(GymMachine(gymId: gym.id, machineId: "lat_pulldown", displayName: "ラットプルダウン"))
        context.insert(CustomMachine(gymId: gym.id, displayName: "自作ベンチ", bodyParts: ["chest"]))
        context.insert(SavedTrainingPlan(name: "週3", goalRaw: "hypertrophy", splitRaw: "fullBody", daysPerWeek: 3))
        context.insert(MealEntry(dayDate: start, slot: .lunch, name: "定食", kcal: 780, proteinGrams: 40, status: .confirmed,
                                 source: .manual, ownerAccountID: owner))
        context.insert(DayLog(date: Calendar.current.startOfDay(for: start), sleepMinutes: 420, weightKg: 72.4, ownerAccountID: owner))
        context.insert(UserProfile(heightCm: 175, ageYears: 30, ownerAccountID: owner))
        try context.save()
        return (session, routine)
    }

    private func backupData(_ container: ModelContainer, scope: WorkoutDataScope, defaults: UserDefaults) throws -> Data {
        try LocalBackupExporter.data(context: ModelContext(container), scope: scope, defaults: defaults,
                                     now: Date(timeIntervalSinceReferenceDate: 789_000_000))
    }

    private func count<T: PersistentModel>(_ type: T.Type, _ container: ModelContainer) throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<T>())
    }

    // MARK: - Format and integrity

    @Test
    func backupRoundTripsExactlyIncludingFractionalDates() throws {
        let source = try container(), d = defaults()
        try seed(ModelContext(source), owner: Self.account)
        let data = try backupData(source, scope: .account(Self.account), defaults: d)
        let envelope = try LocalBackupCodec.decode(data)
        #expect(envelope.formatVersion == BackupEnvelope.currentFormatVersion)
        #expect(envelope.owner == .account(Self.account))
        #expect(envelope.payload.sessions.count == 1)
        #expect(envelope.payload.setResults.count == 3)
        #expect(envelope.payload.sessions.first?.startedAt.timeIntervalSinceReferenceDate == 788_000_000.123456)
        // No row carries an owner, and no credential-like field exists.
        let text = String(decoding: data, as: UTF8.self)
        // The owner appears once, in the envelope.
        #expect(text.components(separatedBy: Self.account.uuidString).count == 2)
        #expect(!text.contains("ownerAccountID"))
        #expect(!text.lowercased().contains("token"))
    }

    @Test
    func anEditedValueFailsTheIntegrityCheck() throws {
        let source = try container(), d = defaults()
        try seed(ModelContext(source), owner: nil)
        var text = String(decoding: try backupData(source, scope: .guest, defaults: d), as: UTF8.self)
        text = text.replacingOccurrences(of: "\"kcal\" : 780", with: "\"kcal\" : 7800")
        #expect(throws: LocalBackupError.integrityMismatch) { try LocalBackupCodec.decode(Data(text.utf8)) }
    }

    @Test
    func foreignTruncatedAndNewerFilesAreRefused() throws {
        #expect(throws: LocalBackupError.notABackup) { try LocalBackupCodec.decode(Data("{\"hello\":1}".utf8)) }
        #expect(throws: LocalBackupError.notABackup) { try LocalBackupCodec.decode(Data("not json".utf8)) }
        let source = try container(), d = defaults()
        try seed(ModelContext(source), owner: nil)
        let data = try backupData(source, scope: .guest, defaults: d)
        #expect(throws: (any Error).self) { try LocalBackupCodec.decode(data.prefix(data.count / 2)) }
        let newer = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\"formatVersion\" : 1", with: "\"formatVersion\" : 99")
        #expect(throws: LocalBackupError.newerVersion(99)) { try LocalBackupCodec.decode(Data(newer.utf8)) }
    }

    @Test
    func danglingReferencesAreRefusedEvenWithAValidHash() throws {
        var payload = BackupPayload()
        payload.setResults = [BackupSetResult(id: UUID(), sessionId: UUID(), stepId: UUID(), setIndex: 0, done: true)]
        let data = try LocalBackupCodec.encode(payload, owner: .guest, createdAt: .now, appVersion: "test")
        #expect(throws: LocalBackupError.corrupted("ワークアウトのないセットがあります")) { try LocalBackupCodec.decode(data) }
    }

    @Test
    func aFileWithoutNewerListsStillReads() throws {
        // A version-1 file written before a list existed decodes it as empty.
        let json = """
        {"routines":[],"sessions":[],"setResults":[],"steps":[]}
        """
        let payload = try JSONDecoder().decode(BackupPayload.self, from: Data(json.utf8))
        #expect(payload.meals.isEmpty && payload.settings.isEmpty)
    }

    // MARK: - Restore

    @Test
    func restoringIntoAnEmptyDeviceBringsEverythingBackOnce() throws {
        let source = try container(), target = try container(), d = defaults()
        try seed(ModelContext(source), owner: Self.account)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: d))

        let result = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                                  defaults: defaults(), safetyDirectory: safetyDirectory())
        #expect(result.counts[.workouts] == 1)
        #expect(result.counts[.sets] == 3)
        #expect(try count(StepResult.self, target) == 3)
        #expect(try count(Gym.self, target) == 1)
        #expect(try count(CustomMachine.self, target) == 1)
        #expect(try count(DayLog.self, target) == 1)
        let restored = try ModelContext(target).fetch(FetchDescriptor<Session>()).first
        #expect(restored?.ownerAccountID == Self.account)
        let routine = try ModelContext(target).fetch(FetchDescriptor<Routine>()).first
        #expect(routine?.ownership == .account)
        #expect(try ModelContext(target).fetch(FetchDescriptor<Gym>()).first?.isActive == false)

        // The same file again adds nothing and changes nothing.
        let again = try LocalBackupRestore.plan(envelope, context: ModelContext(target), scope: .account(Self.account), defaults: defaults())
        #expect(!again.canRestore)
        #expect(again.counts[.workouts] == .init(added: 0, identical: 1, conflicting: 0))
        #expect(again.counts[.dayLogs] == .init(added: 0, identical: 1, conflicting: 0))
        _ = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                         defaults: defaults(), safetyDirectory: safetyDirectory())
        #expect(try count(StepResult.self, target) == 3)
        #expect(try count(Session.self, target) == 1)
    }

    @Test
    func aLocallyChangedRowIsNeverOverwritten() throws {
        let source = try container(), d = defaults()
        try seed(ModelContext(source), owner: nil)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .guest, defaults: d))
        // Restore back into the same store after editing a set and a log.
        let context = ModelContext(source)
        let set = try context.fetch(FetchDescriptor<StepResult>()).first { $0.weightKg == 82.5 }!
        set.weightKg = 85
        try context.save()

        let plan = try LocalBackupRestore.plan(envelope, context: ModelContext(source), scope: .guest, defaults: d)
        #expect(plan.counts[.workouts] == .init(added: 0, identical: 1, conflicting: 0))
        _ = try LocalBackupRestore.apply(envelope, container: source, scope: .guest, defaults: d, safetyDirectory: safetyDirectory())
        let after = try ModelContext(source).fetch(FetchDescriptor<StepResult>())
        #expect(after.contains { $0.weightKg == 85 })
        #expect(!after.contains { $0.weightKg == 82.5 })
    }

    @Test
    func anotherAccountsFileIsRefusedAndAGuestFileNeedsAdoption() throws {
        let source = try container(), target = try container(), d = defaults()
        try seed(ModelContext(source), owner: Self.account)
        let accountFile = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: d))
        for scope in [WorkoutDataScope.account(Self.other), .guest] {
            let plan = try LocalBackupRestore.plan(accountFile, context: ModelContext(target), scope: scope, defaults: d)
            #expect(plan.ownerCheck == .mismatch)
            #expect(!plan.canRestore)
            #expect(throws: LocalBackupRestoreError.ownerMismatch) {
                try LocalBackupRestore.apply(accountFile, container: target, scope: scope, defaults: d, safetyDirectory: safetyDirectory())
            }
        }
        #expect(try count(Session.self, target) == 0)

        let guestSource = try container()
        try seed(ModelContext(guestSource), owner: nil)
        let guestFile = try LocalBackupCodec.decode(try backupData(guestSource, scope: .guest, defaults: d))
        let plan = try LocalBackupRestore.plan(guestFile, context: ModelContext(target), scope: .account(Self.other), defaults: d)
        #expect(plan.ownerCheck == .guestIntoAccount)
        _ = try LocalBackupRestore.apply(guestFile, container: target, scope: .account(Self.other), defaults: d, safetyDirectory: safetyDirectory())
        #expect(try ModelContext(target).fetch(FetchDescriptor<StepResult>()).allSatisfy { $0.ownerAccountID == Self.other })
        #expect(throws: LocalBackupError.scopeUndetermined) {
            try LocalBackupRestore.plan(guestFile, context: ModelContext(target), scope: .undetermined, defaults: d)
        }
    }

    @Test
    func aRowOwnedByAnotherAccountLocallyIsAConflictNotAnAdoption() throws {
        // The same session id exists here, but belongs to someone else.
        let shared = try container(), d = defaults()
        try seed(ModelContext(shared), owner: Self.other)
        let otherFile = try LocalBackupCodec.decode(try backupData(shared, scope: .account(Self.other), defaults: d))
        let relabelled = BackupEnvelope(format: otherFile.format, formatVersion: otherFile.formatVersion, createdAt: otherFile.createdAt,
                                         appVersion: otherFile.appVersion, owner: .account(Self.account),
                                         payloadSHA256: otherFile.payloadSHA256, payload: otherFile.payload)
        let plan = try LocalBackupRestore.plan(relabelled, context: ModelContext(shared), scope: .account(Self.account), defaults: d)
        #expect(plan.counts[.workouts] == .init(added: 0, identical: 0, conflicting: 1))
        #expect(plan.insert.setResults.isEmpty)
    }

    @Test
    func aSafetyCopyIsWrittenBeforeRestoreAndOnlyTheNewestAreKept() throws {
        let source = try container(), target = try container(), d = defaults(), dir = safetyDirectory()
        try seed(ModelContext(source), owner: nil)
        try seed(ModelContext(target), owner: nil)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .guest, defaults: d))
        for minute in 0..<5 {
            _ = try LocalBackupRestore.apply(envelope, container: target, scope: .guest, defaults: d, safetyDirectory: dir,
                                             now: Date(timeIntervalSinceReferenceDate: 790_000_000 + Double(minute) * 60))
        }
        let copies = LocalBackupSafetyCopies.copies(for: .guest, in: dir)
        #expect(copies.count == LocalBackupSafetyCopies.keep)
        #expect(LocalBackupSafetyCopies.copies(for: .account(Self.account), in: dir).isEmpty)
        // A safety copy is itself a valid backup of what was there.
        let saved = try LocalBackupCodec.decode(try Data(contentsOf: copies[0]))
        #expect(saved.payload.sessions.count == 2)
    }

    @Test
    func aFailedSafetyCopyStopsTheRestoreBeforeAnyWrite() throws {
        let source = try container(), target = try container(), d = defaults()
        try seed(ModelContext(source), owner: nil)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .guest, defaults: d))
        // A file where the directory should be: the copy cannot be written.
        let blocked = URL.temporaryDirectory.appending(path: "LocalBackupTests-blocked-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocked)
        #expect(throws: LocalBackupRestoreError.safetyCopyFailed) {
            try LocalBackupRestore.apply(envelope, container: target, scope: .guest, defaults: d, safetyDirectory: blocked)
        }
        #expect(try count(Session.self, target) == 0)
    }

    @Test
    func settingsAreOnlyFilledInWhereTheDeviceHasNone() throws {
        let source = try container(), target = try container()
        let sourceDefaults = defaults(), targetDefaults = defaults()
        sourceDefaults.set("light", forKey: AppearancePreference.storageKey)
        sourceDefaults.set(false, forKey: BackupSettingsStore.soundKey)
        targetDefaults.set(true, forKey: BackupSettingsStore.soundKey)
        try seed(ModelContext(source), owner: nil)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .guest, defaults: sourceDefaults))
        let result = try LocalBackupRestore.apply(envelope, container: target, scope: .guest, defaults: targetDefaults,
                                                  safetyDirectory: safetyDirectory())
        #expect(targetDefaults.string(forKey: AppearancePreference.storageKey) == "light")
        #expect(targetDefaults.bool(forKey: BackupSettingsStore.soundKey) == true)
        #expect(result.settingsApplied == ["外観"])
    }

    @Test
    func anEditedOwnerFailsTheIntegrityCheck() throws {
        let source = try container(), d = defaults()
        try seed(ModelContext(source), owner: Self.account)
        let text = String(decoding: try backupData(source, scope: .account(Self.account), defaults: d), as: UTF8.self)
            .replacingOccurrences(of: Self.account.uuidString, with: Self.other.uuidString)
        #expect(throws: LocalBackupError.integrityMismatch) { try LocalBackupCodec.decode(Data(text.utf8)) }
    }

    // MARK: - Weekly plan Day memory

    /// A plan whose Days were the seeded routine and a routine deleted since,
    /// with a completed workout of the deleted Day last week.
    private func seedPlanWithDeletedDay(_ store: ModelContainer, defaults: UserDefaults) throws -> (plan: UUID, deletedDay: UUID, keptDay: UUID) {
        let (_, routine) = try seed(ModelContext(store), owner: Self.account)
        let context = ModelContext(store)
        let planId = try #require(try context.fetch(FetchDescriptor<SavedTrainingPlan>()).first).id
        let deleted = UUID()
        let lastWeek = Calendar.current.date(byAdding: .day, value: -7, to: .now)!
        context.insert(Session(routineId: deleted, dayDate: Calendar.current.startOfDay(for: lastWeek), startedAt: lastWeek,
                               endedAt: lastWeek.addingTimeInterval(1800), status: .completed, totalSeconds: 1800, ownerAccountID: Self.account))
        try context.save()
        _ = WeeklyPlanDayMemory(defaults: defaults).remember([routine.id, deleted], for: planId)
        return (planId, deleted, routine.id)
    }

    private func lastWeekDays(_ store: ModelContainer, plan: UUID, defaults: UserDefaults) throws -> Int? {
        let sessions = WorkoutDataScope.account(Self.account).visible(try ModelContext(store).fetch(FetchDescriptor<Session>()))
        return WeeklyPlanProgressQuery.make(
            planCreatedAt: Calendar.current.date(byAdding: .day, value: -30, to: .now)!, target: 3,
            dayRoutineIds: WeeklyPlanDayMemory(defaults: defaults).remembered(for: plan), sessions: sessions
        ).pastWeeks.first?.completedDays
    }

    @Test
    func aDeletedDayStillCountsAfterRestoringOnAnotherDevice() throws {
        let source = try container(), target = try container(), d = defaults(), targetDefaults = defaults()
        let seeded = try seedPlanWithDeletedDay(source, defaults: d)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: d))
        #expect(envelope.payload.planDayMemory?.first?.routineIds.contains(seeded.deletedDay) == true)

        _ = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                         defaults: targetDefaults, safetyDirectory: safetyDirectory())
        #expect(WeeklyPlanDayMemory(defaults: targetDefaults).remembered(for: seeded.plan) == [seeded.deletedDay, seeded.keptDay])
        let before = try lastWeekDays(source, plan: seeded.plan, defaults: d)
        #expect(before == 1)
        #expect(try lastWeekDays(target, plan: seeded.plan, defaults: targetDefaults) == before)

        // Restoring again has nothing new to remember.
        let again = try LocalBackupRestore.plan(envelope, context: ModelContext(target), scope: .account(Self.account), defaults: targetDefaults)
        #expect(again.insert.planDayMemory == nil)
    }

    @Test
    func aRestoreThatOnlyLacksTheDayMemoryCanStillRun() throws {
        // As if the app stopped after the save but before the memory was written.
        let source = try container(), d = defaults()
        let seeded = try seedPlanWithDeletedDay(source, defaults: d)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: d))
        WeeklyPlanDayMemory(defaults: d).forget(planId: seeded.plan)
        let plan = try LocalBackupRestore.plan(envelope, context: ModelContext(source), scope: .account(Self.account), defaults: d)
        #expect(plan.canRestore)
        _ = try LocalBackupRestore.apply(envelope, container: source, scope: .account(Self.account),
                                         defaults: d, safetyDirectory: safetyDirectory())
        #expect(WeeklyPlanDayMemory(defaults: d).remembered(for: seeded.plan) == [seeded.deletedDay, seeded.keptDay])
    }

    @Test
    func dayMemoryOfAPlanThatIsNotRestoredIsIgnored() throws {
        let source = try container(), target = try container(), d = defaults(), targetDefaults = defaults()
        let seeded = try seedPlanWithDeletedDay(source, defaults: d)
        var envelope = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: d))
        envelope.payload.trainingPlans = []  // e.g. not inserted; plan() is fed directly, past validation
        let plan = try LocalBackupRestore.plan(envelope, context: ModelContext(target), scope: .account(Self.account), defaults: targetDefaults)
        #expect(plan.insert.planDayMemory == nil)
        #expect(WeeklyPlanDayMemory(defaults: targetDefaults).remembered(for: seeded.plan).isEmpty)
    }

    @Test
    func restoredDayMemoryIsMergedNotReplaced() throws {
        let source = try container(), target = try container(), d = defaults(), targetDefaults = defaults()
        let seeded = try seedPlanWithDeletedDay(source, defaults: d)
        let localOnly = UUID()
        _ = WeeklyPlanDayMemory(defaults: targetDefaults).remember([localOnly, seeded.keptDay], for: seeded.plan)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: d))
        let plan = try LocalBackupRestore.plan(envelope, context: ModelContext(target), scope: .account(Self.account), defaults: targetDefaults)
        #expect(plan.insert.planDayMemory == [BackupPlanDayMemory(planId: seeded.plan, routineIds: [seeded.deletedDay])])
        _ = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                         defaults: targetDefaults, safetyDirectory: safetyDirectory())
        #expect(WeeklyPlanDayMemory(defaults: targetDefaults).remembered(for: seeded.plan) == [localOnly, seeded.keptDay, seeded.deletedDay])
    }

    @Test
    func restoredDayMemoryNeverCountsAnotherAccountsWorkouts() throws {
        let source = try container(), target = try container(), d = defaults(), targetDefaults = defaults()
        let seeded = try seedPlanWithDeletedDay(source, defaults: d)
        // On the target, the deleted Day's id has a workout of another account.
        let lastWeek = Calendar.current.date(byAdding: .day, value: -6, to: .now)!
        let context = ModelContext(target)
        context.insert(Session(routineId: seeded.deletedDay, dayDate: Calendar.current.startOfDay(for: lastWeek), startedAt: lastWeek,
                               endedAt: lastWeek.addingTimeInterval(600), status: .completed, totalSeconds: 600, ownerAccountID: Self.other))
        try context.save()
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: d))
        _ = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                         defaults: targetDefaults, safetyDirectory: safetyDirectory())
        // Only this account's own workout counts, as on the source device.
        #expect(try lastWeekDays(target, plan: seeded.plan, defaults: targetDefaults) == 1)
    }

    @Test
    func aBackupWithoutDayMemoryKeepsItsOldShape() throws {
        let source = try container(), d = defaults()
        try seed(ModelContext(source), owner: nil)
        let data = try backupData(source, scope: .guest, defaults: d)
        #expect(!String(decoding: data, as: UTF8.self).contains("planDayMemory"))
        #expect(try LocalBackupCodec.decode(data).payload.planDayMemory == nil)
    }

    @Test
    func dayMemoryForAPlanNotInTheFileIsRefused() throws {
        var payload = BackupPayload()
        payload.planDayMemory = [BackupPlanDayMemory(planId: UUID(), routineIds: [UUID()])]
        let data = try LocalBackupCodec.encode(payload, owner: .guest, createdAt: .now, appVersion: "test")
        #expect(throws: LocalBackupError.corrupted("週間プランのないDay履歴があります")) { try LocalBackupCodec.decode(data) }
    }

    @Test
    func aWorkoutThisAccountDeletedIsNotBroughtBack() throws {
        let store = try container(), d = defaults()
        let (session, _) = try seed(ModelContext(store), owner: Self.account)
        let envelope = try LocalBackupCodec.decode(try backupData(store, scope: .account(Self.account), defaults: d))
        // Delete it, as sync would remember it.
        let context = ModelContext(store)
        let sessionId = session.id
        for row in try context.fetch(FetchDescriptor<Session>(predicate: #Predicate { $0.id == sessionId })) { context.delete(row) }
        for row in try context.fetch(FetchDescriptor<StepResult>(predicate: #Predicate { $0.sessionId == sessionId })) { context.delete(row) }
        context.insert(SyncTombstone(identity: SyncOutboxItem.identity(accountID: Self.account, entityType: .session, entityID: sessionId),
                                     accountID: Self.account, entityType: .session, entityID: sessionId))
        try context.save()

        let plan = try LocalBackupRestore.plan(envelope, context: ModelContext(store), scope: .account(Self.account), defaults: d)
        #expect(plan.counts[.workouts]?.deleted == 1)
        #expect(plan.insert.sessions.isEmpty && plan.insert.setResults.isEmpty)
    }

    @Test
    func aWorkoutOfSomeoneElsesRoutineIsSkipped() throws {
        let store = try container(), d = defaults()
        let source = try container()
        let (_, routine) = try seed(ModelContext(source), owner: Self.account)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: d))
        // Here the same routine id belongs to another account.
        let other = Routine(id: routine.id, name: "他人のルーティン")
        other.ownership = .account
        other.ownerAccountID = Self.other
        let context = ModelContext(store)
        context.insert(other)
        try context.save()
        let plan = try LocalBackupRestore.plan(envelope, context: ModelContext(store), scope: .account(Self.account), defaults: d)
        #expect(plan.counts[.workouts] == .init(added: 0, identical: 0, conflicting: 1))
        #expect(plan.insert.setResults.isEmpty)
    }

    @Test
    func dayLogsAreMatchedByThisDevicesCalendarDay() throws {
        let store = try container(), d = defaults()
        let today = Calendar.current.startOfDay(for: Date(timeIntervalSinceReferenceDate: 788_000_000))
        let context = ModelContext(store)
        context.insert(DayLog(date: today, weightKg: 70))
        try context.save()
        var payload = BackupPayload()
        // The same day written by a device three hours away, and twice.
        payload.dayLogs = [BackupDayLog(date: today.addingTimeInterval(3 * 3600), weightKg: 71),
                           BackupDayLog(date: today.addingTimeInterval(86_400 + 3600), weightKg: 72),
                           BackupDayLog(date: today.addingTimeInterval(86_400 + 7200), weightKg: 73)]
        let envelope = try LocalBackupCodec.decode(try LocalBackupCodec.encode(payload, owner: .guest, createdAt: .now, appVersion: "t"))
        let plan = try LocalBackupRestore.plan(envelope, context: ModelContext(store), scope: .guest, defaults: d)
        #expect(plan.counts[.dayLogs] == .init(added: 1, identical: 0, conflicting: 2))
        _ = try LocalBackupRestore.apply(envelope, container: store, scope: .guest, defaults: d, safetyDirectory: safetyDirectory())
        let logs = try ModelContext(store).fetch(FetchDescriptor<DayLog>())
        #expect(logs.count == 2)
        #expect(logs.allSatisfy { Calendar.current.startOfDay(for: $0.date) == $0.date })
    }

    @Test
    func aScopeChangeAfterThePreviewStopsTheRestore() throws {
        let source = try container(), target = try container(), d = defaults()
        try seed(ModelContext(source), owner: nil)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .guest, defaults: d))
        let plan = try LocalBackupRestore.plan(envelope, context: ModelContext(target), scope: .account(Self.account), defaults: d)
        #expect(throws: LocalBackupRestoreError.scopeChanged) {
            try LocalBackupRestore.apply(envelope, expecting: plan.target, container: target, scope: .account(Self.other),
                                         defaults: d, safetyDirectory: safetyDirectory())
        }
        #expect(try count(Session.self, target) == 0)
    }

    @Test
    func anAccountsSafetyCopiesGoWithItsLocalData() throws {
        let dir = safetyDirectory()
        _ = try LocalBackupSafetyCopies.write(Data("{}".utf8), owner: .account(Self.account), to: dir, now: .now)
        _ = try LocalBackupSafetyCopies.write(Data("{}".utf8), owner: .account(Self.other), to: dir, now: .now)
        _ = try LocalBackupSafetyCopies.write(Data("{}".utf8), owner: .guest, to: dir, now: .now)
        #expect(LocalBackupSafetyCopies.latest(for: .account(Self.account), in: dir) != nil)
        #expect(LocalBackupSafetyCopies.latest(for: .undetermined, in: dir) == nil)
        LocalBackupSafetyCopies.removeAll(for: Self.account, in: dir)
        #expect(LocalBackupSafetyCopies.copies(for: .account(Self.account), in: dir).isEmpty)
        #expect(LocalBackupSafetyCopies.copies(for: .account(Self.other), in: dir).count == 1)
        #expect(LocalBackupSafetyCopies.copies(for: .guest, in: dir).count == 1)
    }

    @Test
    func temporaryCSVExportsAreCleanedUp() throws {
        let urls = try TrainingCSVExport.writeTemporary([.init(name: "a.csv", data: Data("x".utf8))])
        #expect(FileManager.default.fileExists(atPath: urls[0].path))
        TrainingCSVExport.removeTemporary()
        #expect(!FileManager.default.fileExists(atPath: urls[0].path))
    }

    // MARK: - CSV

    @Test
    func workoutCSVHasOneQuotedRowPerSetAndNeutralisesFormulas() throws {
        let source = try container()
        try seed(ModelContext(source), owner: nil)
        let data = try TrainingCSVExport.workouts(context: ModelContext(source), scope: .guest)
        #expect(data.prefix(3) == Data([0xEF, 0xBB, 0xBF]))
        let lines = String(decoding: data.dropFirst(3), as: UTF8.self).components(separatedBy: "\r\n").filter { !$0.isEmpty }
        #expect(lines.count == 4) // header + warm-up, working, drop
        #expect(lines[1].contains("ウォームアップ"))
        #expect(lines[2].contains("本番") && lines[2].contains(",82.5,8,"))
        #expect(lines[2].hasSuffix("\"'=SUM(A1), \"\"重い\"\"\""))
        #expect(lines[3].contains("ドロップ"))
        // Another owner's sets are not exported.
        #expect(try TrainingCSVExport.workouts(context: ModelContext(source), scope: .account(Self.account)).count < data.count)
    }

    @Test
    func csvQuotingFollowsRFC4180() {
        #expect(CSVTable.quote("abc") == "abc")
        #expect(CSVTable.quote("a,b") == "\"a,b\"")
        #expect(CSVTable.quote("say \"hi\"") == "\"say \"\"hi\"\"\"")
        #expect(CSVTable.quote("-5") == "'-5")
        #expect(CSVTable.quote("\tcmd") == "'\tcmd")
        #expect(CSVTable.quote("@me") == "'@me")
    }

    // MARK: - Restore × workout sync (#334)

    /// Restoring into a reinstalled device of a synced account: the restored
    /// rows go up once on a fresh journal, a repeat restore adds nothing, and
    /// nothing is left to send.
    @Test
    func restoredWorkoutsAreSentOnceAndARepeatRestoreSendsNothing() throws {
        let source = try container(), target = try container()
        try seed(ModelContext(source), owner: Self.account)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: defaults()))
        let d = defaults()
        _ = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                         defaults: d, safetyDirectory: safetyDirectory())

        let context = ModelContext(target)
        let engine = WorkoutSyncEngine(accountID: Self.account)
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let plan = try engine.pushPlan(journal: journal, in: context)
        #expect(plan.sessions.count == 1 && plan.stepResults.count == 3)
        #expect(plan.sessions.allSatisfy { $0.baseChangeSeq == nil })
        try engine.applyUpload(WorkoutSyncTests.accept(plan, seq: 1), sent: WorkoutSyncTests.request(plan), journal: &journal, in: context)

        let again = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                                 defaults: d, safetyDirectory: safetyDirectory())
        #expect(again.counts.values.allSatisfy { $0 == 0 })
        #expect(try engine.pushPlan(journal: journal, in: ModelContext(target)).isEmpty)
        #expect(try count(Session.self, target) == 1 && count(StepResult.self, target) == 3)
    }

    /// A reinstalled device restores its backup, then its first pull brings
    /// the same rows from the server: they are acknowledged, not duplicated
    /// and not reported as conflicts.
    @Test
    func aRestoreThenTheFirstPullOfTheSameRowsAgrees() throws {
        let original = try container()
        try seed(ModelContext(original), owner: Self.account)
        let engine = WorkoutSyncEngine(accountID: Self.account)
        let server = try engine.pushPlan(journal: WorkoutSyncJournal(accountID: Self.account), in: ModelContext(original))
        let envelope = try LocalBackupCodec.decode(try backupData(original, scope: .account(Self.account), defaults: defaults()))

        let target = try container()
        _ = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                         defaults: defaults(), safetyDirectory: safetyDirectory())
        let context = ModelContext(target)
        var journal = WorkoutSyncJournal(accountID: Self.account)
        _ = try engine.applyPull(WorkoutSyncTests.page(seq: 3, sessions: server.sessions.map(\.record),
                                                       results: server.stepResults.map(\.record)),
                                 journal: &journal, in: context)
        #expect(journal.conflictCount == 0)
        #expect(try engine.pushPlan(journal: journal, in: context).isEmpty)
        #expect(try count(Session.self, target) == 1 && count(StepResult.self, target) == 3)
    }

    /// A workout another device deleted, whose tombstone this device has not
    /// pulled yet, may come back from a restore. Sync must not revive it on
    /// the server: the upload conflicts, the row is kept locally for the
    /// user to resolve, and it is not sent again.
    @Test
    func aRestoredWorkoutTheServerAlreadyDeletedIsNotRevived() throws {
        let source = try container(), target = try container()
        let (session, _) = try seed(ModelContext(source), owner: Self.account)
        let envelope = try LocalBackupCodec.decode(try backupData(source, scope: .account(Self.account), defaults: defaults()))
        _ = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                         defaults: defaults(), safetyDirectory: safetyDirectory())
        let context = ModelContext(target)
        let engine = WorkoutSyncEngine(accountID: Self.account)
        var journal = WorkoutSyncJournal(accountID: Self.account)
        let plan = try engine.pushPlan(journal: journal, in: context)
        var deleted = try #require(plan.sessions.first?.record)
        deleted.deleted = true
        let answer = WorkoutSyncUploadResponse(
            changeSeq: 9, setMetadataVersion: 1, revisionVersion: 1,
            accepted: .init(sessions: [], stepResults: []),
            conflicts: .init(sessions: [.init(id: session.id.uuidString, server: .init(record: deleted, changeSeq: 8))],
                             stepResults: plan.stepResults.map { .init(id: $0.record.id, server: nil) }))
        try engine.applyUpload(answer, sent: WorkoutSyncTests.request(plan), journal: &journal, in: context)

        #expect(journal.sessions[session.id.uuidString]?.conflict?.server?.deleted == true)
        #expect(try count(Session.self, target) == 1 && count(StepResult.self, target) == 3)
        #expect(try engine.pushPlan(journal: journal, in: context).isEmpty)
    }

    /// A reinstalled device of a synced account restores its backup, then
    /// pulls its routines: the restored routine must equal the server's copy
    /// (steps' `updatedAt` included) so it is acknowledged, not a conflict
    /// the user has to resolve by hand for every routine.
    @Test
    func aRestoredRoutineMatchesTheServersCopyAfterAReinstall() throws {
        let original = try container()
        let (_, routine) = try seed(ModelContext(original), owner: Self.account)
        let context0 = ModelContext(original)
        let routineId = routine.id
        for step in try context0.fetch(FetchDescriptor<Step>(predicate: #Predicate { $0.routineId == routineId })) {
            step.updatedAt = Date(timeIntervalSince1970: 1_790_000_123.375)   // as stamping sets it in the app
        }
        try context0.save()
        let engine = WorkoutSyncEngine(accountID: Self.account)
        let server = try engine.routinePushPlan(journal: WorkoutSyncJournal(accountID: Self.account), in: ModelContext(original))
        let envelope = try LocalBackupCodec.decode(try backupData(original, scope: .account(Self.account), defaults: defaults()))

        let target = try container()
        // Stamping is live for this store, as the app's install makes it for
        // the app's (the host app's install already owns the shared observer,
        // so this test wires the same `stamp` to its own store): the restore
        // must not let it overwrite the restored edit times.
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: nil, queue: nil) { note in
            guard let saving = note.object as? ModelContext, saving.container === target, Thread.isMainThread else { return }
            MainActor.assumeIsolated { RoutineStamping.stamp(saving, scope: .account(Self.account), now: .now) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        _ = try LocalBackupRestore.apply(envelope, container: target, scope: .account(Self.account),
                                         defaults: defaults(), safetyDirectory: safetyDirectory())
        let context = ModelContext(target)
        let restored = try context.fetch(FetchDescriptor<Step>(predicate: #Predicate { $0.routineId == routineId }))
        #expect(!restored.isEmpty && restored.allSatisfy { $0.updatedAt == Date(timeIntervalSince1970: 1_790_000_123.375) })
        var journal = WorkoutSyncJournal(accountID: Self.account)
        _ = try engine.applyRoutinePull(RoutineSyncTests.page(seq: 4, server.routines.map(\.record)), journal: &journal, in: context)
        #expect(journal.conflictCount == 0)
        #expect(try engine.routinePushPlan(journal: journal, in: context).routines.isEmpty)
    }

    /// Files written before steps carried `updatedAt` stay byte-compatible:
    /// a nil value is omitted, so their digest is unchanged.
    @Test
    func aStepWithoutAnEditTimeIsEncodedWithoutTheKey() throws {
        let step = BackupStep(id: UUID(), routineId: UUID(), order: 0, title: "ベンチ", sets: 3, repsTarget: 8,
                              restSeconds: 90, note: "", isWarmup: false, exerciseId: nil, supersetGroupId: nil)
        let json = try #require(String(data: try JSONEncoder().encode(step), encoding: .utf8))
        #expect(!json.contains("updatedAt"))
        var stamped = step
        stamped.updatedAt = Date(timeIntervalSinceReferenceDate: 5)
        #expect(try JSONDecoder().decode(BackupStep.self, from: try JSONEncoder().encode(stamped)) == stamped)
    }
}
