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
//  Off until the person turns it on for their account (`WorkoutSyncFeature`).
//  Nothing here runs per set: passes
//  are requested on sign-in, launch, foreground, after a workout ends, and by
//  hand, debounced, with exponential backoff after a failure.
//

import Combine
import Foundation
import StoreKit
import SwiftData

/// Whether this build offers cloud sync at all — the app's release gate.
///
/// Before general availability is approved, only a DEBUG build and an
/// internal install (TestFlight, or one installed from Xcode) offer it; an
/// App Store install shows no switch and never syncs, whatever was chosen
/// before. Flip `generallyReleased` to ship it to everyone.
///
/// This decides what the app offers, not who may sync: that is the server's
/// `SYNC_PAUSED` and allowlist, which hold whatever any build does. Nothing
/// here deletes a choice, a record or a journal.
enum WorkoutSyncAvailability {
    /// The one switch for general availability. Not yet approved.
    static let generallyReleased = false

    enum Channel: Equatable {
        case debug
        /// TestFlight or an Xcode install of a Release build.
        case internalTesting
        case appStore
        /// Not determined yet, or could not be: treated as not offered.
        case unknown
    }

    /// Set once at launch, on the main thread, from `resolveChannel()`.
    /// Read from anywhere; a stale read only delays sync, never starts it.
    nonisolated(unsafe) private(set) static var channel: Channel = {
        #if DEBUG
        .debug
        #else
        .unknown
        #endif
    }()

    static func isAvailable(_ channel: Channel, generallyReleased: Bool = generallyReleased) -> Bool {
        generallyReleased || channel == .debug || channel == .internalTesting
    }

    static var isAvailable: Bool { isAvailable(channel) }

    /// Where this install came from, from the App Store's own signed record.
    /// `.sandbox` is TestFlight, `.xcode` a developer install.
    @MainActor
    static func resolveChannel() async {
        #if DEBUG
        channel = .debug
        #else
        guard let transaction = try? await AppTransaction.shared else { channel = .unknown; return }
        switch transaction.unsafePayloadValue.environment {
        case .sandbox, .xcode: channel = .internalTesting
        case .production: channel = .appStore
        default: channel = .unknown
        }
        #endif
    }
}

enum WorkoutSyncFeature {
    static let enabledKey = "workoutSync.enabled"

    /// DEBUG builds only: the developer-tools switch, saved so a QA run
    /// survives the app being reopened from the home screen (which drops
    /// launch arguments). A separate key, never read by a Release build.
    static let debugOverrideKey = "workoutSync.debugEnabled"

    /// The person's own choice, one key per account, so one account's choice
    /// never applies to another signed in on the same device. Absent means
    /// off: sync starts only after the person turns it on in 設定.
    static let userPreferencePrefix = "workoutSync.userEnabled."

    static func userPreferenceKey(for accountID: UUID) -> String {
        userPreferencePrefix + accountID.uuidString.lowercased()
    }

    static func userPreference(for accountID: UUID?, _ defaults: UserDefaults = .standard) -> Bool {
        guard let accountID else { return false }
        return defaults.bool(forKey: userPreferenceKey(for: accountID))
    }

    static func setUserPreference(_ on: Bool, for accountID: UUID, _ defaults: UserDefaults = .standard) {
        // Off is stored as absent, so a removed account leaves nothing behind
        // and "never chosen" and "turned off" read the same.
        if on {
            defaults.set(true, forKey: userPreferenceKey(for: accountID))
        } else {
            defaults.removeObject(forKey: userPreferenceKey(for: accountID))
        }
    }

    /// Whether sync runs for `accountID`.
    ///
    /// A launch argument (`-workoutSync.enabled YES|NO`) wins, either way.
    /// Without one: the person's choice for that account, in every build;
    /// a DEBUG build may also force it on with its developer switch. Only the
    /// argument domain is read for the launch value, so the old gate key
    /// written to UserDefaults turns nothing on.
    static func isEnabled(_ defaults: UserDefaults = .standard, accountID: UUID? = nil,
                          available: Bool = WorkoutSyncAvailability.isAvailable) -> Bool {
        resolve(launchValue: launchValue(defaults), debugOverride: debugOverride(defaults),
                userPreference: userPreference(for: accountID, defaults), available: available)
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

    /// Not offered (`available` false): off, whatever was chosen or passed.
    static func resolve(launchValue: Bool?, debugOverride: Bool, userPreference: Bool = false,
                        available: Bool = true) -> Bool {
        guard available else { return false }
        if let launchValue { return launchValue }
        #if DEBUG
        return debugOverride || userPreference
        #else
        return userPreference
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
        /// The server is turned off for sync for now (or not yet open to this
        /// account). Nothing was sent; retried later.
        case serverPaused(retryAfterSeconds: Int?)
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
    /// Who is signed in, for views: whether there is anything to switch on.
    @Published private(set) var accountInScope: UUID?
    /// Whether this build offers sync (`WorkoutSyncAvailability`). The
    /// settings show nothing about sync while it is false.
    @Published private(set) var isOffered: Bool
    private let isAvailable: () -> Bool

    let container: ModelContainer
    private let api: any WorkoutSyncAPI
    private let token: () -> String?
    let authority: WorkoutScopeAuthority
    let journals: WorkoutSyncJournalStore
    private let isEnabled: () -> Bool
    private let debounce: Duration
    private let now: () -> Date

    private(set) var running = false
    private var rerun = false
    private var scheduled: Task<Void, Never>?
    private var failures = 0

    init(
        container: ModelContainer,
        api: any WorkoutSyncAPI,
        token: @escaping () -> String?,
        authority: WorkoutScopeAuthority,
        journals: WorkoutSyncJournalStore = .default(),
        isEnabled: (() -> Bool)? = nil,
        isAvailable: @escaping () -> Bool = { WorkoutSyncAvailability.isAvailable },
        debounce: Duration = .seconds(3),
        now: @escaping () -> Date = Date.init
    ) {
        self.container = container
        self.api = api
        self.token = token
        self.authority = authority
        self.journals = journals
        // By default, the choice of whoever is in scope when asked: account
        // A's choice is never read while B is signed in.
        self.isEnabled = isEnabled ?? { [authority] in
            guard case let .account(id) = authority.scope else { return WorkoutSyncFeature.isEnabled(available: isAvailable()) }
            return WorkoutSyncFeature.isEnabled(accountID: id, available: isAvailable())
        }
        self.isAvailable = isAvailable
        self.isOffered = isAvailable()
        self.debounce = debounce
        self.now = now
        accountInScope = Self.accountID(of: authority.scope)
        authority.addObserver { [weak self] scope in
            Task { @MainActor in
                guard let self else { return }
                let account = Self.accountID(of: scope)
                if account != self.accountInScope {
                    // What is on screen was the previous account's: cleared
                    // before anything else can show it, then recounted for
                    // the new one. A pass it was running stops at its next
                    // check and writes no status.
                    self.status = Status()
                    if account != nil, self.isEnabled() {
                        self.status.phase = .idle
                        self.refreshPending()
                    }
                }
                self.accountInScope = account
                self.requestSync()
            }
        }
    }

    /// Debounced. Coalesces bursts (sign-in + foreground + workout end).
    func requestSync(after delay: Duration? = nil) {
        guard isEnabled() else { showDisabled(); return }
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
        guard isEnabled() else { showDisabled(); return .skipped }
        guard !running else { rerun = true; return .skipped }
        running = true
        defer { running = false }
        var outcome = await pass()
        while rerun, outcome == .completed {
            rerun = false
            outcome = await pass()
        }
        rerun = false
        // Turned off while the pass ran: it stopped at its next check.
        guard isEnabled() else { showDisabled(); return outcome }
        scheduleRetryIfNeeded(outcome)
        return outcome
    }

    /// Off, or off for whoever is now in scope. What was shown belonged to
    /// the account that had it on, so none of it stays on screen.
    private func showDisabled() {
        scheduled?.cancel()
        scheduled = nil
        failures = 0
        status = Status()
    }

    /// After the build's channel is known (once, at launch): shows or hides
    /// the switch, and starts or stops sync to match.
    func refreshAvailability() {
        isOffered = isAvailable()
        requestSync()
    }

    // MARK: - The person's choice

    /// The account sync would run for, or nil when nobody is signed in.
    var currentAccountID: UUID? { Self.accountID(of: authority.scope) }

    private static func accountID(of scope: WorkoutDataScope) -> UUID? {
        guard case let .account(id) = scope else { return nil }
        return id
    }

    /// Whether the person turned sync on for the account in scope.
    var isTurnedOnForCurrentAccount: Bool {
        WorkoutSyncFeature.userPreference(for: currentAccountID)
    }

    /// Turns sync on or off for the account in scope, and only for it.
    /// Turning it off keeps every record on this device and what this device
    /// knows about the server; turning it back on continues from there.
    func setTurnedOn(_ on: Bool, defaults: UserDefaults = .standard) {
        guard let accountID = currentAccountID else { return }
        WorkoutSyncFeature.setUserPreference(on, for: accountID, defaults)
        if isEnabled() {
            requestSync(after: .zero)
        } else {
            showDisabled()
        }
    }

    private func scheduleRetryIfNeeded(_ outcome: Outcome) {
        switch outcome {
        case .failed(.offline):
            failures += 1
            requestSync(after: .seconds(Self.backoffSeconds(failures: failures)))
        case let .failed(.rateLimited(retryAfter)), let .failed(.serverPaused(retryAfter)):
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
            status = Status()
            status.phase = .signedOut
            return .skipped
        }
        // Signed out, another account, or sync turned off: the pass stops at
        // its next check and applies nothing it was still holding.
        let alive = { [authority, isEnabled] in authority.isValid(grant, forOwner: accountID) && isEnabled() }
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
        // This account's own counts from the start, never the previous one's.
        status.pending = (try? engine.pending(journal: journal, in: context)) ?? WorkoutSyncEngine.Pending()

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
            case let .paused(retryAfter): return fail(.serverPaused(retryAfterSeconds: retryAfter), journal: journal, engine: engine, context: context)
            case .unauthorized: return fail(.unauthorized, journal: journal, engine: engine, context: context)
            case .notConfigured: return fail(.rejected("not_configured"))
            case let .rejected(_, code): return fail(.rejected(code ?? "rejected"), journal: journal, engine: engine, context: context)
            }
        } catch {
            // A pass that outlived its account says nothing about the next.
            guard alive() else { return .scopeChanged }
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

    /// Recounts what is left for the account in scope, after a change made
    /// outside a pass (a routine given an owner).
    func refreshPending() {
        guard case let .account(accountID) = authority.scope else { return }
        let journal: WorkoutSyncJournal
        switch journals.load(for: accountID) {
        case let .loaded(loaded): journal = loaded
        case .missing: journal = WorkoutSyncJournal(accountID: accountID)
        case .unreadable: return
        }
        guard let pending = try? WorkoutSyncEngine(accountID: accountID).pending(journal: journal, in: container.mainContext) else { return }
        status.pending = pending
    }
}

// MARK: - Review: one record at a time
//
// What the person decides about sync, one record at a time: an open conflict
// (keep this device's copy or the cloud's), and a routine whose owner was
// never determined (make it this account's).
//
// Reading never decides anything. Both lists are built from the journal and
// the store as they are; only `resolveConflict` and `claimRoutine` change
// them, and each re-checks its preconditions at the moment it runs. The rules
// stay where they were: the engine refuses to keep a local copy over a server
// deletion, and a routine is claimed only while it is still undetermined and
// someone is signed in.

/// One row of a record as the person is shown it: a label, a value, and
/// whether the other side differs.
struct SyncReviewField: Equatable, Identifiable {
    var label: String
    var value: String
    var id: String { label }
}

struct SyncConflictItem: Equatable, Identifiable {
    enum Kind: Equatable { case workout, set, routine }

    /// "s:" session, "r:" set, "t:" routine, then the record's id: the key
    /// `resolveAllConflicts(shown:)` takes.
    var id: String
    var kind: Kind
    var title: String
    var subtitle: String?
    /// nil: not on this device (deleted here, or never pulled).
    var local: [SyncReviewField]?
    /// nil: the cloud holds nothing for this record.
    var server: [SyncReviewField]?
    var serverDeleted: Bool
    var detectedAt: Date
    /// The account this was read under. Resolving it under another is refused.
    var accountID: UUID

    /// A server deletion cannot be undone from here, and a copy that is not
    /// on this device cannot be kept.
    var canKeepLocal: Bool { local != nil && !serverDeleted }
    /// With nothing in the cloud, "use the cloud's" would mean "send this
    /// one" — the same as keeping it — so only one choice is offered.
    var canUseServer: Bool { server != nil || serverDeleted }
}

struct UndeterminedRoutineItem: Equatable, Identifiable {
    var id: UUID
    var name: String
    var stepCount: Int
    var lastUsed: Date?
}

enum SyncConflictResolveOutcome: Equatable {
    case resolved
    /// A pass is running; it holds the journal and would overwrite this.
    case busy
    /// The engine refused (a server deletion cannot keep the local copy) or
    /// the conflict is no longer there.
    case refused
}

extension WorkoutSyncCoordinator {

    // MARK: - Conflicts

    /// The open conflicts of the account in scope, newest first.
    func conflictItems() -> [SyncConflictItem] {
        guard let accountID = currentAccountID,
              case let .loaded(journal) = journals.load(for: accountID)
        else { return [] }
        let context = container.mainContext
        var items: [SyncConflictItem] = []

        for (key, entry) in journal.sessions {
            guard let conflict = entry.conflict, let id = UUID(uuidString: key) else { continue }
            let local = Self.fetchOwned(Session.self, id: id, accountID: accountID, in: context).map(WorkoutSyncEngine.record(for:))
            let shown = local ?? conflict.server
            items.append(SyncConflictItem(
                id: "s:" + key, kind: .workout,
                title: SyncReviewFormat.workoutTitle(shown),
                subtitle: shown.map { SyncReviewFormat.date($0.startedAt) },
                local: local.map(SyncReviewFormat.fields),
                server: conflict.server.flatMap { $0.deleted ? nil : SyncReviewFormat.fields($0) },
                serverDeleted: conflict.server?.deleted == true,
                detectedAt: conflict.detectedAt, accountID: accountID))
        }
        for (key, entry) in journal.stepResults {
            guard let conflict = entry.conflict, let id = UUID(uuidString: key) else { continue }
            let local = Self.fetchOwned(StepResult.self, id: id, accountID: accountID, in: context).flatMap { result in
                WorkoutSyncEngine.record(for: result, stepTitles: Self.stepTitle(result.stepId, in: context))
            }
            let shown = local ?? conflict.server
            items.append(SyncConflictItem(
                id: "r:" + key, kind: .set,
                title: shown.map { $0.exerciseName.isEmpty ? "セット" : $0.exerciseName } ?? "セット",
                subtitle: shown.flatMap { $0.setIndex.map { "\($0 + 1)セット目" } },
                local: local.map(SyncReviewFormat.fields),
                server: conflict.server.flatMap { $0.deleted ? nil : SyncReviewFormat.fields($0) },
                serverDeleted: conflict.server?.deleted == true,
                detectedAt: conflict.detectedAt, accountID: accountID))
        }
        for (key, entry) in journal.routines {
            guard let conflict = entry.conflict, let id = UUID(uuidString: key) else { continue }
            let local = Self.ownedRoutineRecord(id, accountID: accountID, in: context)
            let shown = local ?? conflict.server
            items.append(SyncConflictItem(
                id: "t:" + key, kind: .routine,
                title: shown?.name.flatMap { $0.isEmpty ? nil : $0 } ?? "ルーティン",
                subtitle: nil,
                local: local.map(SyncReviewFormat.fields),
                server: conflict.server.flatMap { $0.deleted ? nil : SyncReviewFormat.fields($0) },
                serverDeleted: conflict.server?.deleted == true,
                detectedAt: conflict.detectedAt, accountID: accountID))
        }
        return items.sorted { ($0.detectedAt, $0.id) > ($1.detectedAt, $1.id) }
    }

    /// Resolves this one conflict and no other — and only for the account it
    /// was shown under, so a screen left open across a switch decides nothing.
    func resolveConflict(_ id: String, _ resolution: WorkoutSyncEngine.Resolution,
                         shownFor account: UUID? = nil) -> SyncConflictResolveOutcome {
        if let account, account != currentAccountID { return .refused }
        guard openConflicts().contains(id) else { return .refused }
        let refused = resolveAllConflicts(resolution, shown: [id])
        if refused < 0 { return .busy }
        return refused == 0 && !openConflicts().contains(id) ? .resolved : .refused
    }

    // MARK: - Routines with no determined owner

    /// Routines used by more than one owner before V20, or left from a time
    /// an account may have used them. Shown to whoever is signed in; never
    /// counted, synced or assigned without the person's say.
    func undeterminedRoutines() -> [UndeterminedRoutineItem] {
        guard currentAccountID != nil else { return [] }
        let context = container.mainContext
        guard context.hasRoutineOwnership,
              let routines = try? context.fetch(FetchDescriptor<Routine>())
        else { return [] }
        let undetermined = routines.filter { $0.ownership == .undetermined }
        guard !undetermined.isEmpty else { return [] }
        let ids = Set(undetermined.map(\.id))
        let steps = (try? context.fetch(FetchDescriptor<Step>())) ?? []
        let stepCounts = Dictionary(grouping: steps.filter { ids.contains($0.routineId) }, by: \.routineId).mapValues(\.count)
        let sessions = (try? context.fetch(FetchDescriptor<Session>())) ?? []
        var lastUsed: [UUID: Date] = [:]
        for session in sessions where ids.contains(session.routineId) {
            lastUsed[session.routineId] = max(lastUsed[session.routineId] ?? .distantPast, session.startedAt)
        }
        return undetermined
            .map { UndeterminedRoutineItem(id: $0.id, name: $0.name, stepCount: stepCounts[$0.id] ?? 0, lastUsed: lastUsed[$0.id]) }
            .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
    }

    /// Makes one undetermined routine the signed-in account's. Its id, its
    /// steps' ids and every session that used it stay as they are; only the
    /// routine's and its steps' owner change. It is sent on the next pass.
    @discardableResult
    func claimRoutine(_ id: UUID) -> Bool {
        guard let accountID = currentAccountID, !running else { return false }
        do {
            guard try RoutineOwnershipClaim.claim(id, for: accountID, in: container.mainContext) else { return false }
        } catch {
            // Not "already changed": the save failed. Kept apart in the log.
            print("[WorkoutSync] claiming routine failed to save: \(error)")
            return false
        }
        refreshPending()
        requestSync()
        return true
    }

    // MARK: - Fetching

    private static func fetchOwned(_: Session.Type, id: UUID, accountID: UUID, in context: ModelContext) -> Session? {
        let found = try? context.fetch(FetchDescriptor<Session>(predicate: #Predicate { $0.id == id })).first
        return found?.ownerAccountID == accountID ? found : nil
    }

    private static func fetchOwned(_: StepResult.Type, id: UUID, accountID: UUID, in context: ModelContext) -> StepResult? {
        let found = try? context.fetch(FetchDescriptor<StepResult>(predicate: #Predicate { $0.id == id })).first
        return found?.ownerAccountID == accountID ? found : nil
    }

    private static func stepTitle(_ stepID: UUID, in context: ModelContext) -> [UUID: String] {
        guard let step = try? context.fetch(FetchDescriptor<Step>(predicate: #Predicate { $0.id == stepID })).first else { return [:] }
        return [stepID: step.title]
    }

    private static func ownedRoutineRecord(_ id: UUID, accountID: UUID, in context: ModelContext) -> RoutineSyncRecord? {
        guard let routine = try? context.fetch(FetchDescriptor<Routine>(predicate: #Predicate { $0.id == id })).first,
              routine.ownership == .account, routine.ownerAccountID == accountID
        else { return nil }
        let steps = (try? context.fetch(FetchDescriptor<Step>(predicate: #Predicate { $0.routineId == id }))) ?? []
        return WorkoutSyncEngine.record(for: routine, steps: steps)
    }
}

@MainActor
enum RoutineOwnershipClaim {

    /// True when the routine was undetermined and is now `accountID`'s.
    /// Anything else — already owned, a guest's, gone — is left untouched.
    /// Saved without stamping: a step's `updatedAt` is its last edit, and an
    /// owner change is not one.
    static func claim(_ routineID: UUID, for accountID: UUID, in context: ModelContext) throws -> Bool {
        guard context.hasRoutineOwnership,
              let routine = try context.fetch(FetchDescriptor<Routine>(predicate: #Predicate { $0.id == routineID })).first,
              routine.ownership == .undetermined
        else { return false }
        let steps = try context.fetch(FetchDescriptor<Step>(predicate: #Predicate { $0.routineId == routineID }))
        routine.ownership = .account
        routine.ownerAccountID = accountID
        for step in steps { step.ownerAccountID = accountID }
        do {
            try RoutineStamping.withoutStamping { try context.save() }
        } catch {
            // Per row, never rollback(): other unsaved work in the shared
            // context is not this action's to discard.
            routine.ownership = .undetermined
            routine.ownerAccountID = nil
            for step in steps { step.ownerAccountID = nil }
            throw error
        }
        return true
    }
}

/// Plain words for what a record holds. No ids, revisions or field names.
enum SyncReviewFormat {

    static func date(_ seconds: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .abbreviated, time: .shortened)
    }

    static func workoutTitle(_ record: WorkoutSyncSessionRecord?) -> String {
        guard let title = record?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return "トレーニング" }
        return title
    }

    static func status(_ raw: String?) -> String {
        switch raw.flatMap(SessionStatus.init(rawValue:)) {
        case .completed: "完了"
        case .abandoned: "途中で終了"
        case .inProgress: "記録中"
        case nil: "–"
        }
    }

    static func duration(_ seconds: Int?) -> String {
        guard let seconds, seconds >= 0 else { return "–" }
        return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    static func fields(_ r: WorkoutSyncSessionRecord) -> [SyncReviewField] {
        [
            .init(label: "名前", value: workoutTitle(r)),
            .init(label: "開始", value: date(r.startedAt)),
            .init(label: "状態", value: status(r.status)),
            .init(label: "時間", value: duration(r.totalSeconds)),
        ]
    }

    static func fields(_ r: WorkoutSyncStepResultRecord) -> [SyncReviewField] {
        var rows: [SyncReviewField] = [
            .init(label: "記録", value: r.done == false ? "スキップ" : (r.done == true ? "完了" : "–")),
            .init(label: "回数", value: r.reps.map { "\($0)回" } ?? "–"),
            .init(label: "重量", value: r.weightKg.map { "\($0.formatted(.number.precision(.fractionLength(0...2))))kg" } ?? "–"),
        ]
        if let seconds = r.durationSeconds { rows.append(.init(label: "時間", value: duration(seconds))) }
        // An RIR the app cannot record is not shown as one (#323).
        rows.append(.init(label: "RIR", value: r.repsInReserve.flatMap { RepsInReserve.isValid($0) ? "\($0)" : nil } ?? "–"))
        if let memo = r.memo?.trimmingCharacters(in: .whitespacesAndNewlines), !memo.isEmpty {
            rows.append(.init(label: "メモ", value: memo))
        }
        return rows
    }

    static func fields(_ r: RoutineSyncRecord) -> [SyncReviewField] {
        let steps = r.steps ?? []
        var rows: [SyncReviewField] = [
            .init(label: "名前", value: r.name.flatMap { $0.isEmpty ? nil : $0 } ?? "–"),
            .init(label: "種目数", value: "\(steps.count)"),
        ]
        let titles = steps.sorted { $0.order < $1.order }.map(\.title).filter { !$0.isEmpty }
        if !titles.isEmpty { rows.append(.init(label: "種目", value: titles.joined(separator: "、"))) }
        if let updated = r.updatedAt { rows.append(.init(label: "更新", value: date(updated))) }
        return rows
    }
}
