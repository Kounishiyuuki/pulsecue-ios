//
//  LocalBackupRestore.swift
//  Pulse Cue
//
//  Making a backup of the current owner's data, and restoring one.
//
//  Restore only ever adds. Every row in the file is matched against the
//  whole store by its id — whoever owns the local row — and
//
//    * an id the store does not have is added, owned by the current scope;
//    * an id the store has with the same content and owner is left alone,
//      which is what makes restoring the same file twice a no-op;
//    * an id the store has with anything different is left alone too and
//      reported as a conflict. Nothing local is ever overwritten — the
//      models' ids are `.unique`, so inserting a known id would silently
//      replace the stored row, and that is exactly what this never does.
//
//  A routine travels with its steps, a workout with its sets and a gym with
//  its machines: when the parent is already here the children are not added
//  piecemeal under it.
//
//  Ownership: a file made by an account restores only into that account; a
//  guest file restores into guest data, or into an account after the person
//  confirms. Another account's file is refused, so it can never be adopted
//  here and later synced to the wrong account.
//
//  A row this account has deleted (a sync tombstone, or a delete still
//  waiting to be sent) is not brought back: the server would refuse it and
//  the two sides would disagree. A workout whose routine is someone else's
//  here, or was itself skipped, is skipped with it.
//
//  The insert runs in its own context and is saved once: it all lands or
//  none of it does. Before that, the current data is written to a safety
//  copy on the device, and the restore does not start if that fails.
//

import Foundation
import SwiftData

// MARK: - Export

@MainActor
enum LocalBackupExporter {

    /// The current scope's records plus the device's gyms and plans. Workouts
    /// still in progress are left out: they resume from the Runner's own state,
    /// which is not part of a backup.
    static func payload(context: ModelContext, scope: WorkoutDataScope, defaults: UserDefaults = .standard) throws -> BackupPayload {
        guard scope != .undetermined else { throw LocalBackupError.scopeUndetermined }
        var payload = BackupPayload()

        let routines = scope.visible(try context.fetch(FetchDescriptor<Routine>()))
        let routineIds = Set(routines.map(\.id))
        payload.routines = routines.map(BackupMapping.routine).sorted { $0.id.uuidString < $1.id.uuidString }
        payload.steps = try context.fetch(FetchDescriptor<Step>())
            .filter { routineIds.contains($0.routineId) }
            .map(BackupMapping.step).sorted { $0.id.uuidString < $1.id.uuidString }

        let sessions = scope.visible(try context.fetch(FetchDescriptor<Session>())).filter { $0.status != .inProgress }
        let sessionIds = Set(sessions.map(\.id))
        payload.sessions = sessions.map(BackupMapping.session).sorted { $0.id.uuidString < $1.id.uuidString }
        payload.setResults = scope.visible(try context.fetch(FetchDescriptor<StepResult>()))
            .filter { sessionIds.contains($0.sessionId) }
            .map(BackupMapping.setResult).sorted { $0.id.uuidString < $1.id.uuidString }

        payload.trainingPlans = try context.fetch(FetchDescriptor<SavedTrainingPlan>()).map(BackupMapping.plan).sorted { $0.id.uuidString < $1.id.uuidString }
        let dayMemory = WeeklyPlanDayMemory(defaults: defaults)
        let remembered = payload.trainingPlans.compactMap { plan -> BackupPlanDayMemory? in
            let ids = dayMemory.remembered(for: plan.id)
            return ids.isEmpty ? nil : BackupPlanDayMemory(planId: plan.id, routineIds: ids.sorted { $0.uuidString < $1.uuidString })
        }
        payload.planDayMemory = remembered.isEmpty ? nil : remembered
        payload.gyms = try context.fetch(FetchDescriptor<Gym>()).map(BackupMapping.gym).sorted { $0.id.uuidString < $1.id.uuidString }
        payload.gymMachines = try context.fetch(FetchDescriptor<GymMachine>()).map(BackupMapping.gymMachine).sorted { $0.id.uuidString < $1.id.uuidString }
        payload.customMachines = try context.fetch(FetchDescriptor<CustomMachine>()).map(BackupMapping.customMachine).sorted { $0.id.uuidString < $1.id.uuidString }

        payload.meals = scope.visible(try context.fetch(FetchDescriptor<MealEntry>())).map(BackupMapping.meal).sorted { $0.id.uuidString < $1.id.uuidString }
        payload.dayLogs = scope.visible(try context.fetch(FetchDescriptor<DayLog>())).map(BackupMapping.dayLog).sorted { $0.date < $1.date }
        payload.profiles = scope.visible(try context.fetch(FetchDescriptor<UserProfile>())).map(BackupMapping.profile).sorted { $0.id.uuidString < $1.id.uuidString }
        payload.settings = BackupSettingsStore.read(scope: scope, defaults: defaults)
        return payload
    }

    static func data(context: ModelContext, scope: WorkoutDataScope, defaults: UserDefaults = .standard, now: Date = .now) throws -> Data {
        let payload = try payload(context: context, scope: scope, defaults: defaults)
        return try LocalBackupCodec.encode(payload, owner: try BackupOwner(scope: scope), createdAt: now, appVersion: appVersion)
    }

    static func fileName(now: Date = .now) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "PulseCue-backup-\(formatter.string(from: now)).json"
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}

// MARK: - Plan

/// What a restore would do, worked out before anything is written, so the
/// person can read it and decide.
struct LocalBackupRestorePlan {
    enum OwnerCheck: Equatable {
        /// The file was made by the current owner.
        case sameOwner
        /// A guest's file, into the signed-in account. Needs a yes.
        case guestIntoAccount
        /// Another account's file, or an account's file while signed out.
        case mismatch
    }

    struct Counts: Equatable {
        var added = 0
        var identical = 0
        var conflicting = 0
        /// Deleted here after the backup was made; not brought back.
        var deleted = 0
        var total: Int { added + identical + conflicting + deleted }
    }

    enum Category: String, CaseIterable, Identifiable {
        case workouts, sets, routines, trainingPlans, gyms, meals, dayLogs, profile
        var id: String { rawValue }
        var title: String {
            switch self {
            case .workouts: return "ワークアウト"
            case .sets: return "セット"
            case .routines: return "ルーティン"
            case .trainingPlans: return "週間プラン"
            case .gyms: return "ジム"
            case .meals: return "食事"
            case .dayLogs: return "体重・睡眠などの記録"
            case .profile: return "プロフィール"
            }
        }
    }

    let envelope: BackupEnvelope
    /// Who the rows would belong to. `apply` refuses if the scope changed
    /// since this preview, so a confirmation never carries over to someone else.
    let target: BackupOwner
    let ownerCheck: OwnerCheck
    var counts: [Category: Counts] = [:]
    /// Preferences that would be filled in because this device has none.
    var settingsToApply: [String] = []
    /// Exactly what would be inserted.
    var insert = BackupPayload()

    /// Remembered weekly-plan Days count too, so a restore interrupted after
    /// the save can be finished by restoring the same file again.
    var addsAnything: Bool {
        counts.values.contains { $0.added > 0 } || !settingsToApply.isEmpty || !(insert.planDayMemory ?? []).isEmpty
    }
    var conflictCount: Int { counts.values.reduce(0) { $0 + $1.conflicting } }
    var canRestore: Bool { ownerCheck != .mismatch && addsAnything }
}

struct LocalBackupRestoreResult: Equatable {
    var counts: [LocalBackupRestorePlan.Category: Int]
    var settingsApplied: [String]
    var safetyCopy: URL?
}

@MainActor
enum LocalBackupRestore {

    static func plan(
        _ envelope: BackupEnvelope,
        context: ModelContext,
        scope: WorkoutDataScope,
        defaults: UserDefaults = .standard
    ) throws -> LocalBackupRestorePlan {
        let target = try BackupOwner(scope: scope)
        let ownerCheck: LocalBackupRestorePlan.OwnerCheck
        if envelope.owner == target {
            ownerCheck = .sameOwner
        } else if envelope.owner == .guest, target != .guest {
            ownerCheck = .guestIntoAccount
        } else {
            ownerCheck = .mismatch
        }
        var plan = LocalBackupRestorePlan(envelope: envelope, target: target, ownerCheck: ownerCheck)
        guard ownerCheck != .mismatch else { return plan }

        let owner = target.accountID
        let p = envelope.payload
        let deleted = try deletedIds(for: owner, in: context)

        // Routines with their steps.
        let localRoutines = byId(try context.fetch(FetchDescriptor<Routine>()), \.id)
        let localSteps = byId(try context.fetch(FetchDescriptor<Step>()), \.id)
        let stepsByRoutine = Dictionary(grouping: p.steps, by: \.routineId)
        var routineCounts = LocalBackupRestorePlan.Counts()
        var skippedRoutines = Set<UUID>()
        for routine in p.routines {
            if deleted[.routine]?.contains(routine.id) == true {
                routineCounts.deleted += 1; skippedRoutines.insert(routine.id); continue
            }
            if let local = localRoutines[routine.id] {
                if !scope.canAccess(local) { skippedRoutines.insert(routine.id) }
                let same = BackupMapping.routine(local) == routine && local.ownerAccountID == owner
                if same { routineCounts.identical += 1 } else { routineCounts.conflicting += 1 }
                continue
            }
            let steps = stepsByRoutine[routine.id] ?? []
            // A step id already in use belongs to some other routine here.
            guard steps.allSatisfy({ localSteps[$0.id] == nil }) else {
                routineCounts.conflicting += 1; skippedRoutines.insert(routine.id); continue
            }
            routineCounts.added += 1
            plan.insert.routines.append(routine)
            plan.insert.steps.append(contentsOf: steps)
        }
        plan.counts[.routines] = routineCounts

        // Workouts with their sets.
        let localSessions = byId(try context.fetch(FetchDescriptor<Session>()), \.id)
        let localResults = byId(try context.fetch(FetchDescriptor<StepResult>()), \.id)
        let resultsBySession = Dictionary(grouping: p.setResults, by: \.sessionId)
        var sessionCounts = LocalBackupRestorePlan.Counts(), setCounts = LocalBackupRestorePlan.Counts()
        for session in p.sessions {
            let results = resultsBySession[session.id] ?? []
            let deletedHere = deleted[.session]?.contains(session.id) == true
                || results.contains { deleted[.stepResult]?.contains($0.id) == true }
            if deletedHere, localSessions[session.id] == nil {
                sessionCounts.deleted += 1; setCounts.deleted += results.count
                continue
            }
            if let local = localSessions[session.id] {
                let same = BackupMapping.session(local) == session && local.ownerAccountID == owner
                if same { sessionCounts.identical += 1; setCounts.identical += results.count }
                else { sessionCounts.conflicting += 1; setCounts.conflicting += results.count }
                continue
            }
            // A workout of a routine skipped above, or of someone else's
            // routine here, would hang history on a routine that is not this
            // owner's.
            let routineElsewhere = skippedRoutines.contains(session.routineId)
                || localRoutines[session.routineId].map { !scope.canAccess($0) } == true
            guard !routineElsewhere, results.allSatisfy({ localResults[$0.id] == nil }) else {
                sessionCounts.conflicting += 1; setCounts.conflicting += results.count
                continue
            }
            sessionCounts.added += 1
            setCounts.added += results.count
            plan.insert.sessions.append(session)
            plan.insert.setResults.append(contentsOf: results)
        }
        plan.counts[.workouts] = sessionCounts
        plan.counts[.sets] = setCounts

        // Weekly plans (device-wide).
        let localPlans = byId(try context.fetch(FetchDescriptor<SavedTrainingPlan>()), \.id)
        var planCounts = LocalBackupRestorePlan.Counts()
        for item in p.trainingPlans {
            if let local = localPlans[item.id] {
                if BackupMapping.plan(local) == item { planCounts.identical += 1 } else { planCounts.conflicting += 1 }
            } else {
                planCounts.added += 1
                plan.insert.trainingPlans.append(item)
            }
        }
        plan.counts[.trainingPlans] = planCounts
        // Remembered Days are merged, never replaced: only IDs this device
        // does not know yet are added.
        let dayMemory = WeeklyPlanDayMemory(defaults: defaults)
        // Only for plans that exist once this restore is done.
        let restoredPlanIds = Set(localPlans.keys).union(plan.insert.trainingPlans.map(\.id))
        let newDays = (p.planDayMemory ?? []).filter { restoredPlanIds.contains($0.planId) }.compactMap { entry -> BackupPlanDayMemory? in
            let added = Set(entry.routineIds).subtracting(dayMemory.remembered(for: entry.planId))
            return added.isEmpty ? nil : BackupPlanDayMemory(planId: entry.planId, routineIds: added.sorted { $0.uuidString < $1.uuidString })
        }
        plan.insert.planDayMemory = newDays.isEmpty ? nil : newDays

        // Gyms with their machines (device-wide).
        let localGyms = byId(try context.fetch(FetchDescriptor<Gym>()), \.id)
        let localMachines = Set(try context.fetch(FetchDescriptor<GymMachine>()).map(\.id))
        let localCustom = Set(try context.fetch(FetchDescriptor<CustomMachine>()).map(\.id))
        let machinesByGym = Dictionary(grouping: p.gymMachines, by: \.gymId)
        let customByGym = Dictionary(grouping: p.customMachines, by: \.gymId)
        var gymCounts = LocalBackupRestorePlan.Counts()
        for gym in p.gyms {
            if let local = localGyms[gym.id] {
                if BackupMapping.gym(local) == gym { gymCounts.identical += 1 } else { gymCounts.conflicting += 1 }
                continue
            }
            let machines = machinesByGym[gym.id] ?? [], custom = customByGym[gym.id] ?? []
            guard machines.allSatisfy({ !localMachines.contains($0.id) }), custom.allSatisfy({ !localCustom.contains($0.id) }) else {
                gymCounts.conflicting += 1
                continue
            }
            gymCounts.added += 1
            plan.insert.gyms.append(gym)
            plan.insert.gymMachines.append(contentsOf: machines)
            plan.insert.customMachines.append(contentsOf: custom)
        }
        plan.counts[.gyms] = gymCounts

        // Meals.
        let localMeals = byId(try context.fetch(FetchDescriptor<MealEntry>()), \.id)
        var mealCounts = LocalBackupRestorePlan.Counts()
        for meal in p.meals {
            if let local = localMeals[meal.id] {
                let same = BackupMapping.meal(local) == meal && local.ownerAccountID == owner
                if same { mealCounts.identical += 1 } else { mealCounts.conflicting += 1 }
            } else {
                mealCounts.added += 1
                plan.insert.meals.append(meal)
            }
        }
        plan.counts[.meals] = mealCounts

        // Day logs: one per owner and day.
        let localLogs = Dictionary(
            try context.fetch(FetchDescriptor<DayLog>()).compactMap { log in log.scopedDayKey.map { ($0, log) } },
            uniquingKeysWith: { first, _ in first }
        )
        // Keyed by this device's calendar day, as the app writes them: a
        // file from another time zone must not add a second log for one day.
        var logCounts = LocalBackupRestorePlan.Counts()
        var seenDays = Set<String>()
        for original in p.dayLogs {
            var log = original
            log.date = Calendar.current.startOfDay(for: original.date)
            let key = DayLog.scopedDayKey(ownerAccountID: owner, date: log.date)
            if let local = localLogs[key] {
                if BackupMapping.dayLog(local) == log { logCounts.identical += 1 } else { logCounts.conflicting += 1 }
            } else if !seenDays.insert(key).inserted {
                logCounts.conflicting += 1
            } else {
                logCounts.added += 1
                plan.insert.dayLogs.append(log)
            }
        }
        plan.counts[.dayLogs] = logCounts

        // Profile: only when this owner has none.
        let localProfiles = scope.visible(try context.fetch(FetchDescriptor<UserProfile>()))
        let allProfileIds = Set(try context.fetch(FetchDescriptor<UserProfile>()).map(\.id))
        var profileCounts = LocalBackupRestorePlan.Counts()
        if let profile = p.profiles.max(by: { $0.updatedAt < $1.updatedAt }) {
            if let local = localProfiles.first {
                if BackupMapping.profile(local) == profile { profileCounts.identical += 1 } else { profileCounts.conflicting += 1 }
            } else if allProfileIds.contains(profile.id) {
                profileCounts.conflicting += 1
            } else {
                profileCounts.added += 1
                plan.insert.profiles.append(profile)
            }
        }
        plan.counts[.profile] = profileCounts

        plan.insert.settings = BackupSettingsStore.missing(p.settings, scope: scope, defaults: defaults)
        plan.settingsToApply = BackupSettingsStore.names(plan.insert.settings)
        return plan
    }

    /// Ids this account has deleted: tombstoned on the server, or a delete
    /// still in the outbox. Guest data has neither.
    private static func deletedIds(for owner: UUID?, in context: ModelContext) throws -> [SyncEntityType: Set<UUID>] {
        guard let owner else { return [:] }
        var out: [SyncEntityType: Set<UUID>] = [:]
        for tombstone in try context.fetch(FetchDescriptor<SyncTombstone>(predicate: #Predicate { $0.accountID == owner })) {
            out[tombstone.entityType, default: []].insert(tombstone.entityID)
        }
        for item in try context.fetch(FetchDescriptor<SyncOutboxItem>(predicate: #Predicate { $0.accountID == owner }))
        where item.mutation == .delete {
            out[item.entityType, default: []].insert(item.entityID)
        }
        return out
    }

    /// Writes a safety copy of the current data, then adds the plan's rows in
    /// one save. Re-plans against the store first, so a row that appeared
    /// since the preview is skipped rather than overwritten.
    static func apply(
        _ envelope: BackupEnvelope,
        expecting previewed: BackupOwner? = nil,
        container: ModelContainer,
        scope: WorkoutDataScope,
        defaults: UserDefaults = .standard,
        safetyDirectory: URL = LocalBackupSafetyCopies.directory,
        now: Date = .now
    ) throws -> LocalBackupRestoreResult {
        let work = ModelContext(container)
        work.autosaveEnabled = false
        let plan = try plan(envelope, context: work, scope: scope, defaults: defaults)
        guard plan.ownerCheck != .mismatch else { throw LocalBackupRestoreError.ownerMismatch }
        if let previewed, previewed != plan.target { throw LocalBackupRestoreError.scopeChanged }

        let safety = try LocalBackupSafetyCopies.write(
            try LocalBackupExporter.data(context: work, scope: scope, defaults: defaults, now: now),
            owner: plan.target, to: safetyDirectory, now: now
        )

        let owner = try BackupOwner(scope: scope).accountID
        let insert = plan.insert
        for item in insert.routines {
            let routine = BackupMapping.makeRoutine(item)
            routine.ownership = owner == nil ? .guest : .account
            routine.ownerAccountID = owner
            work.insert(routine)
        }
        for item in insert.steps {
            let step = BackupMapping.makeStep(item)
            step.ownerAccountID = owner
            work.insert(step)
        }
        for item in insert.sessions { work.insert(BackupMapping.makeSession(item, owner: owner)) }
        for item in insert.setResults { work.insert(BackupMapping.makeSetResult(item, owner: owner)) }
        for item in insert.trainingPlans { work.insert(BackupMapping.makePlan(item)) }
        for item in insert.gyms { work.insert(BackupMapping.makeGym(item)) }
        for item in insert.gymMachines { work.insert(BackupMapping.makeGymMachine(item)) }
        for item in insert.customMachines { work.insert(BackupMapping.makeCustomMachine(item)) }
        for item in insert.meals { work.insert(BackupMapping.makeMeal(item, owner: owner)) }
        for item in insert.dayLogs { work.insert(BackupMapping.makeDayLog(item, owner: owner)) }
        for item in insert.profiles { work.insert(BackupMapping.makeProfile(item, owner: owner)) }

        do {
            // Owners are set above. Stamping would overwrite the restored
            // steps' `updatedAt` with now and make every restored routine
            // differ from the server's copy, as sync's own writes avoid too.
            try RoutineStamping.withoutStamping { try work.save() }
        } catch {
            work.rollback()
            throw LocalBackupRestoreError.saveFailed
        }
        BackupSettingsStore.apply(insert.settings, scope: scope, defaults: defaults)
        let dayMemory = WeeklyPlanDayMemory(defaults: defaults)
        for entry in insert.planDayMemory ?? [] { _ = dayMemory.remember(Set(entry.routineIds), for: entry.planId) }

        var counts: [LocalBackupRestorePlan.Category: Int] = [:]
        for (category, value) in plan.counts { counts[category] = value.added }
        return LocalBackupRestoreResult(counts: counts, settingsApplied: plan.settingsToApply, safetyCopy: safety)
    }

    private static func byId<T>(_ items: [T], _ id: (T) -> UUID) -> [UUID: T] {
        Dictionary(items.map { (id($0), $0) }, uniquingKeysWith: { first, _ in first })
    }
}

enum LocalBackupRestoreError: LocalizedError, Equatable {
    case ownerMismatch
    case scopeChanged
    case saveFailed
    case safetyCopyFailed

    var errorDescription: String? {
        switch self {
        case .ownerMismatch:
            return "このバックアップは別のアカウントで作成されています。作成したアカウントでサインインしてから復元してください。"
        case .scopeChanged:
            return "確認のあとにサインインの状態が変わったため、復元を中止しました。もう一度ファイルを選んでください。"
        case .saveFailed:
            return "復元を保存できませんでした。記録は変更されていません。"
        case .safetyCopyFailed:
            return "復元前の安全のためのコピーを保存できなかったため、復元を中止しました。端末の空き容量を確認してください。"
        }
    }
}

// MARK: - Safety copies

/// The automatic copy of the current data taken before every restore, kept in
/// the app's own storage, protected while the phone is locked. Named by owner,
/// so each person sees only their own, the newest few per owner are kept, and
/// an account's copies go when its local data is cleaned up.
enum LocalBackupSafetyCopies {
    static let keep = 3

    static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "PulseCue/RestoreSafetyCopies", directoryHint: .isDirectory)
    }

    static func prefix(for owner: BackupOwner) -> String {
        switch owner {
        case .guest: return "before-restore-guest-"
        case let .account(id): return "before-restore-account-\(id.uuidString)-"
        }
    }

    static func write(_ data: Data, owner: BackupOwner, to directory: URL, now: Date) throws -> URL {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: prefix(for: owner) + LocalBackupExporter.fileName(now: now))
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            for old in copies(for: owner, in: directory).dropFirst(keep) { try? FileManager.default.removeItem(at: old) }
            return url
        } catch {
            throw LocalBackupRestoreError.safetyCopyFailed
        }
    }

    /// The newest copy of `scope`'s data, if any.
    static func latest(for scope: WorkoutDataScope, in directory: URL = directory) -> URL? {
        guard let owner = try? BackupOwner(scope: scope) else { return nil }
        return copies(for: owner, in: directory).first
    }

    /// Newest first.
    static func copies(for owner: BackupOwner, in directory: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return urls.filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix(prefix(for: owner)) }.sorted { lhs, rhs in
            let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return l != r ? l > r : lhs.lastPathComponent > rhs.lastPathComponent
        }
    }

    /// Called with the rest of an account's local data cleanup.
    static func removeAll(for accountID: UUID, in directory: URL = directory) {
        for url in copies(for: .account(accountID), in: directory) { try? FileManager.default.removeItem(at: url) }
    }
}

// MARK: - Settings

/// The preferences a backup carries, and the rule for restoring them: a
/// value is only written where the device has none, so a restore never
/// changes a setting the person already chose here.
enum BackupSettingsStore {
    static let appearanceKey = AppearancePreference.storageKey
    static let soundKey = "settings.soundEnabled"
    static let hapticsKey = "settings.hapticsEnabled"
    static let notificationsKey = "settings.notificationsEnabled"
    static let plateKey = PlateCalculatorSettings.defaultsKey

    static func read(scope: WorkoutDataScope, defaults: UserDefaults) -> BackupSettings {
        BackupSettings(
            appearance: defaults.string(forKey: appearanceKey),
            soundEnabled: defaults.object(forKey: soundKey) as? Bool,
            hapticsEnabled: defaults.object(forKey: hapticsKey) as? Bool,
            restNotificationsEnabled: defaults.object(forKey: notificationsKey) as? Bool,
            plateCalculator: defaults.data(forKey: plateKey),
            favoriteMealTemplates: HealthScopedDefaults.key(FavoriteMealTemplateStore.defaultStorageKey, for: scope).flatMap(defaults.data(forKey:)),
            healthTargets: HealthScopedDefaults.key(HealthTargetStore.defaultStorageKey, for: scope).flatMap(defaults.data(forKey:))
        )
    }

    /// The part of `settings` this device has no value for.
    static func missing(_ settings: BackupSettings, scope: WorkoutDataScope, defaults: UserDefaults) -> BackupSettings {
        func absent(_ key: String?) -> Bool { key.map { defaults.object(forKey: $0) == nil } ?? false }
        let favoritesKey = HealthScopedDefaults.key(FavoriteMealTemplateStore.defaultStorageKey, for: scope)
        let targetsKey = HealthScopedDefaults.key(HealthTargetStore.defaultStorageKey, for: scope)
        return BackupSettings(
            appearance: absent(appearanceKey) ? settings.appearance : nil,
            soundEnabled: absent(soundKey) ? settings.soundEnabled : nil,
            hapticsEnabled: absent(hapticsKey) ? settings.hapticsEnabled : nil,
            restNotificationsEnabled: absent(notificationsKey) ? settings.restNotificationsEnabled : nil,
            plateCalculator: absent(plateKey) ? settings.plateCalculator : nil,
            favoriteMealTemplates: absent(favoritesKey) ? settings.favoriteMealTemplates : nil,
            healthTargets: absent(targetsKey) ? settings.healthTargets : nil
        )
    }

    static func names(_ settings: BackupSettings) -> [String] {
        var names: [String] = []
        if settings.appearance != nil { names.append("外観") }
        if settings.soundEnabled != nil || settings.hapticsEnabled != nil { names.append("サウンドと触覚") }
        if settings.restNotificationsEnabled != nil { names.append("休憩終了の通知") }
        if settings.plateCalculator != nil { names.append("プレート計算機") }
        if settings.favoriteMealTemplates != nil { names.append("よく食べる食事") }
        if settings.healthTargets != nil { names.append("栄養と体重の目標") }
        return names
    }

    static func apply(_ settings: BackupSettings, scope: WorkoutDataScope, defaults: UserDefaults) {
        if let value = settings.appearance, AppearancePreference(rawValue: value) != nil { defaults.set(value, forKey: appearanceKey) }
        if let value = settings.soundEnabled { defaults.set(value, forKey: soundKey) }
        if let value = settings.hapticsEnabled { defaults.set(value, forKey: hapticsKey) }
        if let value = settings.restNotificationsEnabled { defaults.set(value, forKey: notificationsKey) }
        if let value = settings.plateCalculator { defaults.set(value, forKey: plateKey) }
        if let value = settings.favoriteMealTemplates,
           let key = HealthScopedDefaults.key(FavoriteMealTemplateStore.defaultStorageKey, for: scope) { defaults.set(value, forKey: key) }
        if let value = settings.healthTargets,
           let key = HealthScopedDefaults.key(HealthTargetStore.defaultStorageKey, for: scope) { defaults.set(value, forKey: key) }
    }
}

// MARK: - Mapping

/// Model ⇄ backup row. Owners are never read from or written to a row here;
/// the restore passes the owner it decided.
enum BackupMapping {
    static func routine(_ m: Routine) -> BackupRoutine {
        BackupRoutine(id: m.id, name: m.name, createdAt: m.createdAt, updatedAt: m.updatedAt, isPinned: m.isPinned,
                      origin: m.storedOrigin?.rawValue, savedTrainingPlanId: m.savedTrainingPlanId, planDayIndex: m.planDayIndex)
    }
    static func makeRoutine(_ b: BackupRoutine) -> Routine {
        let m = Routine(id: b.id, name: b.name, createdAt: b.createdAt, updatedAt: b.updatedAt, isPinned: b.isPinned,
                        origin: b.origin.flatMap(RoutineOrigin.init(rawValue:)) ?? .userSaved)
        m.storedOrigin = b.origin.flatMap(RoutineOrigin.init(rawValue:))
        m.savedTrainingPlanId = b.savedTrainingPlanId
        m.planDayIndex = b.planDayIndex
        return m
    }

    static func step(_ m: Step) -> BackupStep {
        BackupStep(id: m.id, routineId: m.routineId, order: m.order, title: m.title, sets: m.sets, repsTarget: m.repsTarget,
                   restSeconds: m.restSeconds, note: m.note, isWarmup: m.isWarmup, exerciseId: m.exerciseId, supersetGroupId: m.supersetGroupId,
                   updatedAt: m.updatedAt)
    }
    static func makeStep(_ b: BackupStep) -> Step {
        let step = Step(id: b.id, routineId: b.routineId, order: b.order, title: b.title, sets: b.sets, repsTarget: b.repsTarget,
                        restSeconds: b.restSeconds, note: b.note, isWarmup: b.isWarmup, exerciseId: b.exerciseId, supersetGroupId: b.supersetGroupId)
        step.updatedAt = b.updatedAt
        return step
    }

    static func session(_ m: Session) -> BackupSession {
        BackupSession(id: m.id, routineId: m.routineId, dayDate: m.dayDate, startedAt: m.startedAt, endedAt: m.endedAt,
                      status: m.status.rawValue, totalSeconds: m.totalSeconds)
    }
    static func makeSession(_ b: BackupSession, owner: UUID?) -> Session {
        Session(id: b.id, routineId: b.routineId, dayDate: b.dayDate, startedAt: b.startedAt, endedAt: b.endedAt,
                status: SessionStatus(rawValue: b.status) ?? .completed, totalSeconds: b.totalSeconds, ownerAccountID: owner)
    }

    static func setResult(_ m: StepResult) -> BackupSetResult {
        BackupSetResult(id: m.id, sessionId: m.sessionId, stepId: m.stepId, setIndex: m.setIndex, done: m.done,
                        actualReps: m.actualReps, memo: m.memo, weightKg: m.weightKg, plannedSetsAtExecution: m.plannedSetsAtExecution,
                        exerciseIdAtExecution: m.exerciseIdAtExecution, exerciseTitleAtExecution: m.exerciseTitleAtExecution,
                        actualDurationSeconds: m.actualDurationSeconds, repsInReserve: m.repsInReserve, setTypeRaw: m.setTypeRaw,
                        dropParentResultId: m.dropParentResultId, supersetGroupIdAtExecution: m.supersetGroupIdAtExecution,
                        supersetPositionAtExecution: m.supersetPositionAtExecution)
    }
    static func makeSetResult(_ b: BackupSetResult, owner: UUID?) -> StepResult {
        StepResult(id: b.id, sessionId: b.sessionId, stepId: b.stepId, setIndex: b.setIndex, done: b.done, actualReps: b.actualReps,
                   memo: b.memo, ownerAccountID: owner, weightKg: b.weightKg, plannedSetsAtExecution: b.plannedSetsAtExecution,
                   exerciseIdAtExecution: b.exerciseIdAtExecution, exerciseTitleAtExecution: b.exerciseTitleAtExecution,
                   actualDurationSeconds: b.actualDurationSeconds, repsInReserve: b.repsInReserve, setTypeRaw: b.setTypeRaw,
                   dropParentResultId: b.dropParentResultId, supersetGroupIdAtExecution: b.supersetGroupIdAtExecution,
                   supersetPositionAtExecution: b.supersetPositionAtExecution)
    }

    static func plan(_ m: SavedTrainingPlan) -> BackupTrainingPlan {
        BackupTrainingPlan(id: m.id, name: m.name, goalRaw: m.goalRaw, splitRaw: m.splitRaw, daysPerWeek: m.daysPerWeek,
                           createdAt: m.createdAt, updatedAt: m.updatedAt)
    }
    static func makePlan(_ b: BackupTrainingPlan) -> SavedTrainingPlan {
        SavedTrainingPlan(id: b.id, name: b.name, goalRaw: b.goalRaw, splitRaw: b.splitRaw, daysPerWeek: b.daysPerWeek,
                          createdAt: b.createdAt, updatedAt: b.updatedAt)
    }

    static func gym(_ m: Gym) -> BackupGym {
        BackupGym(id: m.id, name: m.name, officialUrl: m.officialUrl, isActive: m.isActive, createdAt: m.createdAt, updatedAt: m.updatedAt)
    }
    /// A restored gym is never made the active one: that is this device's
    /// current choice, not something a file should change.
    static func makeGym(_ b: BackupGym) -> Gym {
        Gym(id: b.id, name: b.name, officialUrl: b.officialUrl, isActive: false, createdAt: b.createdAt, updatedAt: b.updatedAt)
    }

    static func gymMachine(_ m: GymMachine) -> BackupGymMachine {
        BackupGymMachine(id: m.id, gymId: m.gymId, machineId: m.machineId, displayName: m.displayName, isAvailable: m.isAvailable, addedAt: m.addedAt)
    }
    static func makeGymMachine(_ b: BackupGymMachine) -> GymMachine {
        GymMachine(id: b.id, gymId: b.gymId, machineId: b.machineId, displayName: b.displayName, isAvailable: b.isAvailable, addedAt: b.addedAt)
    }

    static func customMachine(_ m: CustomMachine) -> BackupCustomMachine {
        BackupCustomMachine(id: m.id, gymId: m.gymId, displayName: m.displayName, bodyParts: m.bodyParts, equipmentType: m.equipmentType,
                            notes: m.notes, isAvailable: m.isAvailable, createdAt: m.createdAt, updatedAt: m.updatedAt)
    }
    static func makeCustomMachine(_ b: BackupCustomMachine) -> CustomMachine {
        CustomMachine(id: b.id, gymId: b.gymId, displayName: b.displayName, bodyParts: b.bodyParts, equipmentType: b.equipmentType,
                      notes: b.notes, isAvailable: b.isAvailable, createdAt: b.createdAt, updatedAt: b.updatedAt)
    }

    static func meal(_ m: MealEntry) -> BackupMeal {
        BackupMeal(id: m.id, dayDate: m.dayDate, slotRaw: m.slotRaw, name: m.name, kcal: m.kcal, proteinGrams: m.proteinGrams,
                   carbGrams: m.carbGrams, fatGrams: m.fatGrams, statusRaw: m.statusRaw, sourceRaw: m.sourceRaw, note: m.note, createdAt: m.createdAt)
    }
    static func makeMeal(_ b: BackupMeal, owner: UUID?) -> MealEntry {
        let m = MealEntry(id: b.id, dayDate: b.dayDate, slot: MealSlot(rawValue: b.slotRaw) ?? .snack, name: b.name, kcal: b.kcal,
                          proteinGrams: b.proteinGrams, carbGrams: b.carbGrams, fatGrams: b.fatGrams,
                          status: MealStatus(rawValue: b.statusRaw) ?? .confirmed, source: .manual, note: b.note,
                          createdAt: b.createdAt, ownerAccountID: owner)
        m.slotRaw = b.slotRaw
        m.statusRaw = b.statusRaw
        m.sourceRaw = b.sourceRaw
        return m
    }

    static func dayLog(_ m: DayLog) -> BackupDayLog {
        BackupDayLog(date: m.date, intakeCalories: m.intakeCalories, exerciseCalories: m.exerciseCalories,
                     sleepMinutes: m.sleepMinutes, weightKg: m.weightKg, note: m.note)
    }
    static func makeDayLog(_ b: BackupDayLog, owner: UUID?) -> DayLog {
        DayLog(date: b.date, intakeCalories: b.intakeCalories, exerciseCalories: b.exerciseCalories, sleepMinutes: b.sleepMinutes,
               weightKg: b.weightKg, note: b.note, ownerAccountID: owner)
    }

    static func profile(_ m: UserProfile) -> BackupProfile {
        BackupProfile(id: m.id, heightCm: m.heightCm, ageYears: m.ageYears, biologicalSexRaw: m.biologicalSexRaw,
                      activityFactorRaw: m.activityFactorRaw, goalWeightKg: m.goalWeightKg, weeklyChangeKg: m.weeklyChangeKg,
                      updatedAt: m.updatedAt, trainingGoalRaw: m.trainingGoalRaw, experienceLevelRaw: m.experienceLevelRaw,
                      trainingDaysPerWeek: m.trainingDaysPerWeek, preferredSessionMinutes: m.preferredSessionMinutes,
                      profileOnboardingCompletedAt: m.profileOnboardingCompletedAt)
    }
    static func makeProfile(_ b: BackupProfile, owner: UUID?) -> UserProfile {
        let m = UserProfile(id: b.id, heightCm: b.heightCm, ageYears: b.ageYears, goalWeightKg: b.goalWeightKg,
                            weeklyChangeKg: b.weeklyChangeKg, updatedAt: b.updatedAt, ownerAccountID: owner)
        m.biologicalSexRaw = b.biologicalSexRaw
        m.activityFactorRaw = b.activityFactorRaw
        m.trainingGoalRaw = b.trainingGoalRaw
        m.experienceLevelRaw = b.experienceLevelRaw
        m.trainingDaysPerWeek = b.trainingDaysPerWeek
        m.preferredSessionMinutes = b.preferredSessionMinutes
        m.profileOnboardingCompletedAt = b.profileOnboardingCompletedAt
        return m
    }
}
