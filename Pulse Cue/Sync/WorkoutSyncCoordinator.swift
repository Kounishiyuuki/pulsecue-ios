//
//  WorkoutSyncCoordinator.swift
//  Pulse Cue
//
//  Runs sync passes: one at a time, for the account in scope, and never
//  applying an answer that arrives after the scope has changed.
//
//  A pass: check the account and its grant → probe the server's capabilities
//  (an empty upload) → upload unsynced records in batches → pull pages until
//  caught up. After every await the grant is checked again; a pass that
//  outlived its scope stops and discards what it was holding. Because the
//  grant is a generation, A → B → A cannot revive A's old pass.
//
//  Off by default (`WorkoutSyncFeature`). Nothing here runs per set: passes
//  are requested on sign-in, launch, foreground, after a workout ends, and by
//  hand, debounced, with exponential backoff after a failure.
//

import Combine
import Foundation
import SwiftData

enum WorkoutSyncFeature {
    static let enabledKey = "workoutSync.enabled"

    /// DEBUG builds only: the developer-tools switch, saved so a QA run
    /// survives the app being reopened from the home screen (which drops
    /// launch arguments). A separate key, never read by a Release build.
    static let debugOverrideKey = "workoutSync.debugEnabled"

    /// False unless explicitly turned on. Production has no switch for it yet.
    ///
    /// A launch argument (`-workoutSync.enabled YES|NO`) wins, either way.
    /// Without one, a DEBUG build follows its developer switch; a Release
    /// build is off. Only the argument domain is read for the launch value,
    /// so nothing written to UserDefaults can turn a Release build on.
    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        resolve(launchValue: launchValue(defaults), debugOverride: debugOverride(defaults))
    }

    static func launchValue(_ defaults: UserDefaults = .standard) -> Bool? {
        switch defaults.volatileDomain(forName: UserDefaults.argumentDomain)[enabledKey] {
        case let value as String: return (value as NSString).boolValue
        case let value as Bool: return value
        case let value as NSNumber: return value.boolValue
        default: return nil
        }
    }

    static func debugOverride(_ defaults: UserDefaults = .standard) -> Bool {
        #if DEBUG
        defaults.bool(forKey: debugOverrideKey)
        #else
        false
        #endif
    }

    static func resolve(launchValue: Bool?, debugOverride: Bool) -> Bool {
        if let launchValue { return launchValue }
        #if DEBUG
        return debugOverride
        #else
        return false
        #endif
    }
}

extension Notification.Name {
    /// Posted when a workout is finished or abandoned and saved.
    static let workoutRecordFinished = Notification.Name("PulseCue.workoutRecordFinished")
}

@MainActor
final class WorkoutSyncCoordinator: ObservableObject {

    enum Phase: Equatable {
        case disabled
        case signedOut
        case idle
        case syncing
        case failed(Failure)
    }

    enum Failure: Equatable {
        case offline
        /// 429: too many requests. Retried after `Retry-After` or the
        /// backoff, whichever is longer.
        case rateLimited(retryAfterSeconds: Int?)
        case unauthorized
        /// The server does not yet keep every field or honour revisions.
        case serverNotSupported
        case rejected(String)
        case journalUnreadable
        case saveFailed
    }

    struct Status: Equatable {
        var phase: Phase = .disabled
        var lastSyncedAt: Date?
        var pending = WorkoutSyncEngine.Pending()
        /// The server answered 404 for routines on the last pass: workouts
        /// synced, routines did not, so the account is not "all synced".
        var routinesUnsupported = false

        /// "All synced" is said only when there is provably nothing left of
        /// this account's. Routines whose owner is undetermined are not the
        /// account's until settled; they are shown, not counted.
        var isFullySynced: Bool {
            var counted = pending
            counted.ownerUndetermined = 0
            return phase == .idle && lastSyncedAt != nil && !routinesUnsupported && counted == WorkoutSyncEngine.Pending()
        }
    }

    enum Outcome: Equatable {
        case skipped
        case completed
        case scopeChanged
        case failed(Failure)
    }

    @Published private(set) var status = Status()

    private let container: ModelContainer
    private let api: any WorkoutSyncAPI
    private let token: () -> String?
    private let authority: WorkoutScopeAuthority
    private let journals: WorkoutSyncJournalStore
    private let isEnabled: () -> Bool
    private let debounce: Duration
    private let now: () -> Date

    private var running = false
    private var rerun = false
    private var scheduled: Task<Void, Never>?
    private var failures = 0

    init(
        container: ModelContainer,
        api: any WorkoutSyncAPI,
        token: @escaping () -> String?,
        authority: WorkoutScopeAuthority,
        journals: WorkoutSyncJournalStore = .default(),
        isEnabled: @escaping () -> Bool = { WorkoutSyncFeature.isEnabled() },
        debounce: Duration = .seconds(3),
        now: @escaping () -> Date = Date.init
    ) {
        self.container = container
        self.api = api
        self.token = token
        self.authority = authority
        self.journals = journals
        self.isEnabled = isEnabled
        self.debounce = debounce
        self.now = now
        authority.addObserver { [weak self] _ in
            Task { @MainActor in self?.requestSync() }
        }
    }

    /// Debounced. Coalesces bursts (sign-in + foreground + workout end).
    func requestSync(after delay: Duration? = nil) {
        guard isEnabled() else { status.phase = .disabled; return }
        scheduled?.cancel()
        let wait = delay ?? debounce
        scheduled = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    /// One pass now, or a note to run again if one is already running.
    @discardableResult
    func syncNow() async -> Outcome {
        guard isEnabled() else { status.phase = .disabled; return .skipped }
        guard !running else { rerun = true; return .skipped }
        running = true
        defer { running = false }
        var outcome = await pass()
        while rerun, outcome == .completed {
            rerun = false
            outcome = await pass()
        }
        rerun = false
        scheduleRetryIfNeeded(outcome)
        return outcome
    }

    private func scheduleRetryIfNeeded(_ outcome: Outcome) {
        switch outcome {
        case .failed(.offline):
            failures += 1
            requestSync(after: .seconds(Self.backoffSeconds(failures: failures)))
        case let .failed(.rateLimited(retryAfter)):
            // Never sooner than the backoff, so a server sending 0 cannot make
            // this a tight loop; a long Retry-After is capped at an hour.
            failures += 1
            requestSync(after: .seconds(max(Self.backoffSeconds(failures: failures), min(retryAfter ?? 0, 3600))))
        case .completed:
            failures = 0
        default:
            // Unauthorized, rejected, unsupported, unreadable: retrying the
            // same thing cannot help. The next trigger tries again.
            break
        }
    }

    static func backoffSeconds(failures: Int) -> Int {
        min(30 * Int(pow(2.0, Double(min(max(failures, 1) - 1, 6)))), 1800)
    }

    // MARK: - One pass

    private func pass() async -> Outcome {
        guard case let .account(accountID) = authority.scope,
              let grant = authority.grant(forOwner: accountID),
              let token = token()
        else {
            status.phase = .signedOut
            return .skipped
        }
        let alive = { [authority] in authority.isValid(grant, forOwner: accountID) }
        let engine = WorkoutSyncEngine(accountID: accountID)
        var journal: WorkoutSyncJournal
        do { journal = try journals.journalForSync(accountID: accountID) } catch {
            return fail(.journalUnreadable)
        }
        // The app's own context, not a private one: a row the Runner, History
        // or a view already holds is updated in place. A separate context
        // saves to the store while the main context keeps — and can later
        // write back — the stale copy.
        let context = container.mainContext
        status.phase = .syncing
        status.lastSyncedAt = journal.lastSyncedAt

        do {
            // 1. Capabilities, before anything is sent: an older server would
            //    take a conditional write as an unconditional one.
            let probe = try await api.upload(WorkoutSyncUploadRequest(sessions: [], stepResults: []), sessionToken: token)
            guard alive() else { return .scopeChanged }
            guard WorkoutSyncCapability.isSupported(setMetadataVersion: probe.setMetadataVersion, revisionVersion: probe.revisionVersion) else {
                return fail(.serverNotSupported, journal: journal, engine: engine, context: context)
            }

            // 2. Routines, before workouts, so a session pulled below finds
            //    its routine. Pulled first: the page (a GET, not rate
            //    limited like uploads) says whether the server has routine
            //    sync, and a local edit meeting a newer server version
            //    becomes a conflict here instead of an upload. A server
            //    without routine sync answers 404 and workouts go on alone.
            do {
                var moreRoutines = true
                while moreRoutines {
                    let page = try await api.pullRoutines(since: journal.routineCursor, sessionToken: token)
                    guard alive() else { return .scopeChanged }
                    guard RoutineSyncCapability.isSupported(routineSyncVersion: page.routineSyncVersion,
                                                            revisionVersion: page.revisionVersion) else {
                        return fail(.serverNotSupported, journal: journal, engine: engine, context: context)
                    }
                    guard page.changeSeq >= journal.routineCursor else { return fail(.rejected("cursor")) }
                    var next = journal
                    _ = try engine.applyRoutinePull(page, journal: &next, in: context, now: now())
                    next.routineCursor = page.changeSeq
                    guard commit(context, next) else { return fail(.saveFailed) }
                    journal = next
                    moreRoutines = page.hasMore
                }
                let routinePlan = try engine.routinePushPlan(journal: journal, in: context)
                for item in routinePlan.localOnlyDeletes {
                    try engine.store.confirmDeletion(.routine, item.entityID, for: accountID, in: context, now: now())
                }
                for batch in routinePlan.batches() {
                    let response = try await api.uploadRoutines(batch, sessionToken: token)
                    guard alive() else { return .scopeChanged }
                    guard try engine.applyRoutineUpload(response, sent: batch, journal: &journal, in: context, now: now()) else {
                        return fail(.serverNotSupported, journal: journal, engine: engine, context: context)
                    }
                    guard commit(context, journal) else { return fail(.saveFailed) }
                }
                status.routinesUnsupported = false
            } catch let WorkoutSyncAPIError.rejected(status, _) where status == 404 {
                guard alive() else { return .scopeChanged }
                self.status.routinesUnsupported = true
            }

            // 3. Upload workouts.
            let plan = try engine.pushPlan(journal: journal, in: context)
            for item in plan.localOnlyDeletes {
                // Never acknowledged by the server: nothing to tell it.
                try engine.store.confirmDeletion(item.entityType, item.entityID, for: accountID, in: context, now: now())
            }
            for batch in plan.batches() {
                let response = try await api.upload(batch, sessionToken: token)
                guard alive() else { return .scopeChanged }
                guard try engine.applyUpload(response, sent: batch, journal: &journal, in: context, now: now()) else {
                    return fail(.serverNotSupported, journal: journal, engine: engine, context: context)
                }
                guard commit(context, journal) else { return fail(.saveFailed) }
            }

            // 4. Pull until caught up. The cursor moves only after the page
            //    is saved; a failed save leaves it where it was.
            var more = true
            while more {
                let page = try await api.pull(since: journal.cursor, sessionToken: token)
                guard alive() else { return .scopeChanged }
                guard WorkoutSyncCapability.isSupported(setMetadataVersion: page.setMetadataVersion, revisionVersion: page.revisionVersion) else {
                    return fail(.serverNotSupported, journal: journal, engine: engine, context: context)
                }
                guard page.changeSeq >= journal.cursor else { return fail(.rejected("cursor")) }
                var next = journal
                _ = try engine.applyPull(page, journal: &next, in: context, now: now())
                next.cursor = page.changeSeq
                guard commit(context, next) else { return fail(.saveFailed) }
                journal = next
                more = page.hasMore
            }

            try engine.clearAcknowledgedUpserts(journal: journal, in: context)
            journal.lastSyncedAt = now()
            guard commit(context, journal) else { return fail(.saveFailed) }
            status.lastSyncedAt = journal.lastSyncedAt
            status.pending = (try? engine.pending(journal: journal, in: context)) ?? status.pending
            status.phase = .idle
            return .completed
        } catch let error as WorkoutSyncAPIError {
            guard alive() else { return .scopeChanged }
            switch error {
            case .unavailable, .malformedResponse: return fail(.offline, journal: journal, engine: engine, context: context)
            case let .rateLimited(retryAfter): return fail(.rateLimited(retryAfterSeconds: retryAfter), journal: journal, engine: engine, context: context)
            case .unauthorized: return fail(.unauthorized, journal: journal, engine: engine, context: context)
            case .notConfigured: return fail(.rejected("not_configured"))
            case let .rejected(_, code): return fail(.rejected(code ?? "rejected"), journal: journal, engine: engine, context: context)
            }
        } catch {
            return fail(.saveFailed)
        }
    }

    /// Context first, then the journal: a crash between them re-pulls or
    /// re-sends, and both are recognised by content.
    ///
    /// No rollback on failure: it would discard every unsaved change in the
    /// main context, the user's included. What sync applied and could not
    /// record is recognised by content on the next pass.
    ///
    /// Saved with `RoutineStamping` suspended: what sync wrote is the
    /// server's, so a step keeps its `updatedAt` and a routine the server
    /// deleted is not queued for deletion again.
    private func commit(_ context: ModelContext, _ journal: WorkoutSyncJournal) -> Bool {
        do {
            if context.hasChanges { try RoutineStamping.withoutStamping { try context.save() } }
            try journals.save(journal)
            return true
        } catch {
            return false
        }
    }

    private func fail(_ failure: Failure, journal: WorkoutSyncJournal? = nil, engine: WorkoutSyncEngine? = nil, context: ModelContext? = nil) -> Outcome {
        if let journal, let engine, let context, let pending = try? engine.pending(journal: journal, in: context) {
            status.pending = pending
        }
        status.phase = .failed(failure)
        return .failed(failure)
    }

    // MARK: - Conflicts

    /// The open conflicts as the user is shown them ("s:" session, "r:" set,
    /// "t:" routine).
    func openConflicts() -> Set<String> {
        guard case let .account(accountID) = authority.scope,
              case let .loaded(journal) = journals.load(for: accountID)
        else { return [] }
        return Set(journal.sessions.filter { $0.value.conflict != nil }.keys.map { "s:" + $0 })
            .union(journal.stepResults.filter { $0.value.conflict != nil }.keys.map { "r:" + $0 })
            .union(journal.routines.filter { $0.value.conflict != nil }.keys.map { "t:" + $0 })
    }

    /// Resolves the open conflicts the same way — only those in `shown` when
    /// given, so one that appeared after the user confirmed is left for them
    /// to see. Returns how many could not be (a tombstone cannot take the
    /// local copy; a record that cannot be restored keeps its conflict).
    @discardableResult
    func resolveAllConflicts(_ resolution: WorkoutSyncEngine.Resolution, shown: Set<String>? = nil) -> Int {
        // A running pass holds its own copy of the journal and would write it
        // over this resolution. Refused; the button is disabled meanwhile.
        guard !running else { return -1 }
        guard case let .account(accountID) = authority.scope,
              case let .loaded(loaded) = journals.load(for: accountID)
        else { return 0 }
        var journal = loaded
        let engine = WorkoutSyncEngine(accountID: accountID)
        let context = container.mainContext
        var refused = 0
        for key in journal.sessions.filter({ $0.value.conflict != nil }).keys where shown?.contains("s:" + key) ?? true {
            do { try engine.resolveSession(key, resolution, journal: &journal, in: context, now: now()) } catch { refused += 1 }
        }
        for key in journal.stepResults.filter({ $0.value.conflict != nil }).keys where shown?.contains("r:" + key) ?? true {
            do { try engine.resolveStepResult(key, resolution, journal: &journal, in: context, now: now()) } catch { refused += 1 }
        }
        for key in journal.routines.filter({ $0.value.conflict != nil }).keys where shown?.contains("t:" + key) ?? true {
            do { try engine.resolveRoutine(key, resolution, journal: &journal, in: context, now: now()) } catch { refused += 1 }
        }
        guard commit(context, journal) else { status.phase = .failed(.saveFailed); return refused }
        status.pending = (try? engine.pending(journal: journal, in: context)) ?? status.pending
        requestSync()
        return refused
    }
}
