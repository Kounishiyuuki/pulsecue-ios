//
//  RunnerPresenter.swift
//  Pulse Cue
//
//  UI-presentation state for the Runner full-screen cover, kept *separate*
//  from the workout's domain state (`RunnerViewModel.isRunning`).
//
//  Contract:
//   - The workout itself is owned solely by RunnerViewModel. This type never
//     starts, ends, or mutates a session — it only decides whether the cover
//     is on screen.
//   - `syncPresentation(shouldPresent:)` mirrors the domain state: a workout
//     becoming active presents the cover; it stays presented while a finished
//     workout's Completion summary is still showing, and is dismissed once
//     neither holds. ContentView calls this on every
//     `RunnerViewModel.shouldPresentRunner` change and once at launch (so a
//     session recovered from disk re-presents its Runner).
//   - `resume(isRunning:)` is the explicit "ワークアウトを再開" path: it
//     re-presents the cover for an *already active* workout WITHOUT touching
//     domain state, so no new Session is ever created. When nothing is
//     running it is a no-op (never presents an empty Runner).
//
//  Because the cover is bound to `isRunnerCovered` and marked
//  `.interactiveDismissDisabled` while active, presentation cannot silently
//  desync from an active workout.
//

import Foundation
import Combine
import SwiftData
import UIKit
import UserNotifications
import os

@MainActor
final class RunnerPresenter: ObservableObject {
    /// Whether the Runner full-screen cover is currently shown.
    @Published var isRunnerCovered: Bool = false

    /// Mirror the authoritative workout state onto presentation.
    func syncPresentation(shouldPresent: Bool) {
        isRunnerCovered = shouldPresent
    }

    /// Explicit user-initiated resume. Only re-presents an existing active
    /// workout; creates/mutates nothing. No-op when nothing is running.
    func resume(isRunning: Bool) {
        guard isRunning else { return }
        isRunnerCovered = true
    }

    /// Hides the Runner while its workout keeps running; the session bar
    /// brings it back. Presentation only: no workout state is touched.
    func minimize() {
        isRunnerCovered = false
    }
}

// MARK: - Free Workout
//
// Kept in this file only because a new file would need a project.pbxproj
// change; they belong in their own FreeWorkout*.swift files.

/// Home / Training's Free Workout entry: start, or resume / discard what is
/// already in progress. Every decision is the domain's
/// (`FreeWorkoutSession.start`, `FreeWorkoutRecovery`); this holds UI state.
@MainActor
final class FreeWorkoutLauncher: ObservableObject {

    enum Notice: Equatable {
        /// The data scope is not known yet, so nothing may start.
        case scopeUndetermined
        /// The workout was finished with nothing performed: not saved.
        case nothingSaved
        /// A routine workout is running (possibly minimized): one at a time.
        case routineWorkoutRunning
    }

    @Published private(set) var candidates: [FreeWorkoutRecovery.Candidate] = []
    /// The open workout screen, when there is one.
    @Published var presented: FreeWorkoutViewModel?
    @Published var notice: Notice?
    /// Set while an action runs, so its button can be disabled. Not what
    /// makes it safe — the domain refuses doubles on its own.
    @Published private(set) var isBusy = false

    private var context: ModelContext?
    private var scope: WorkoutDataScope = .undetermined
    /// The app's scope authority. Read for the scope at the moment of an
    /// action, since `configure` only arrives after SwiftUI's next update.
    private var authority: WorkoutScopeAuthority?
    private let drafts: FreeWorkoutDraftStore
    private let restTimers: RestTimerStore

    /// `drafts` and `restTimers` are shared by Home's and Training's cards so
    /// a workout left from one and resumed from the other keeps its typed
    /// values and its rest.
    init(drafts: FreeWorkoutDraftStore? = nil, restTimers: RestTimerStore? = nil,
         routineWorkoutIsRunning: (@MainActor () -> Bool)? = nil) {
        self.drafts = drafts ?? .shared
        self.restTimers = restTimers ?? .shared
        self.routineWorkoutIsRunning = routineWorkoutIsRunning ?? { Self.routineWorkoutIsRunningDefault() }
    }

    /// A new scope revokes the open workout's session (domain), so nothing
    /// held from it — this screen, its rows' actions, the object itself —
    /// writes again, and closes the screen. Revoking is not discarding: the
    /// workout stays in the store, resumable by its owner. Re-stating the
    /// same scope keeps it.
    func configure(context: ModelContext, scope: WorkoutDataScope, authority: WorkoutScopeAuthority? = nil) {
        self.context = context
        if let authority { self.authority = authority }
        if let model = presented, scope != self.scope || !model.session.isAuthorized {
            model.session.revoke()
            presented = nil
        }
        self.scope = scope
        // A rest the new scope may not see — or one from before a scope
        // change, even back to the same account — ends here.
        restTimers.revalidate(scope: currentScope)
        refresh()
    }

    /// The scope an action runs in: the authority's when there is one.
    private var currentScope: WorkoutDataScope { authority?.scope ?? scope }

    func refresh() {
        guard let context else { return }
        candidates = FreeWorkoutRecovery.candidates(in: context, scope: currentScope)
        // Drafts of this scope's workouts that are no longer in progress —
        // finished or discarded elsewhere — are dropped; the open one always
        // stays, and other owners' drafts are not this scope's to judge.
        drafts.prune(in: currentScope, keeping: Set(candidates.map(\.id)).union(presented.map { [$0.id] } ?? []))
    }

    /// Whether a routine workout is running. The Runner is app-wide and
    /// in memory only, so the app wires the default once (`AppRuntime.wire`);
    /// tests pass their own to the initializer instead.
    static var routineWorkoutIsRunningDefault: @MainActor () -> Bool = { false }
    private let routineWorkoutIsRunning: @MainActor () -> Bool

    func start(now: Date = Date()) {
        guard let context, !isBusy else { return }
        guard !routineWorkoutIsRunning() else {
            notice = .routineWorkoutRunning
            return
        }
        isBusy = true
        defer { isBusy = false }
        switch FreeWorkoutSession.start(in: context, scope: currentScope, authority: authority, now: now) {
        case let .started(session):
            try? context.save()
            open(session, context: context)
        case let .activeWorkoutExists(existing):
            // Nothing created: the card now offers 再開 / 破棄 for these.
            candidates = existing
        case .scopeUndetermined:
            notice = .scopeUndetermined
        }
    }

    func resume(_ candidate: FreeWorkoutRecovery.Candidate) {
        guard let context, !isBusy else { return }
        guard !routineWorkoutIsRunning() else {
            notice = .routineWorkoutRunning
            return
        }
        isBusy = true
        defer { isBusy = false }
        if let session = FreeWorkoutRecovery.resume(candidate, in: context, scope: currentScope, authority: authority) {
            open(session, context: context)
        }
        refresh()
    }

    /// Home's rest pill, tapped. `shown` is the rest the pill was drawn for;
    /// it opens its workout only while that very rest is still the running
    /// one in this scope — not after it ended, was replaced, or the scope
    /// moved on — and only through the same lookup as 再開.
    @discardableResult
    func resumeRest(_ shown: RestTimerStore.Rest) -> Bool {
        guard let current = restTimers.currentRest(),
              current.token == shown.token, current.sessionId == shown.sessionId
        else { return false }
        return resume(sessionId: shown.sessionId)
    }

    /// History's 進行中 row. The row only knows a session id it listed some
    /// time ago, so the candidate is looked up afresh in the current scope:
    /// a workout finished, discarded or owned by someone else since then is
    /// simply not found. False when nothing was opened.
    @discardableResult
    func resume(sessionId: UUID) -> Bool {
        guard context != nil, !isBusy else { return false }
        refresh()
        guard let candidate = candidates.first(where: { $0.id == sessionId }),
              candidate.isResumable
        else { return false }
        resume(candidate)
        return presented?.id == sessionId
    }

    func discard(_ candidate: FreeWorkoutRecovery.Candidate) {
        guard let context, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        if FreeWorkoutRecovery.discard(candidate, in: context, scope: currentScope, authority: authority) {
            drafts.clear(candidate.id)
            restTimers.endRest(of: candidate.id)
            try? context.save()
        }
        refresh()
    }

    /// The workout screen closed — finished, discarded or just left.
    /// `model` is the screen that is closing, captured when it was shown. It
    /// is matched by object, not by session id: resuming the same workout
    /// opens a new screen with the same id, and a late close from the screen
    /// it replaced (after a scope change, or a close and resume) must not
    /// close it. Such a close does nothing.
    func workoutScreenClosed(_ model: FreeWorkoutViewModel) {
        guard presented === model else { return }
        // A closed screen writes nothing more, even to the same workout:
        // resuming it opens a new screen on a new session object, and an
        // action still held by this one (a menu left open, a late closure)
        // must not reach the new screen's drafts or sets. Revoking is not
        // discarding; the workout stays resumable.
        model.session.revoke()
        if model.finishOutcome == .discarded { notice = .nothingSaved }
        presented = nil
        refresh()
    }

    private func open(_ session: FreeWorkoutSession, context: ModelContext) {
        // Whatever screen this replaces stops writing (see `workoutScreenClosed`).
        if let replaced = presented, replaced.session !== session { replaced.session.revoke() }
        presented = FreeWorkoutViewModel(session: session, context: context, drafts: drafts, restTimers: restTimers)
    }
}

// MARK: - Rest timer

/// One rest's countdown, measured against a deadline: nothing ticks and
/// nothing is counted down, so a late tick, the app in the background or the
/// device asleep never makes it wrong — every read is `deadline - now`. Pure:
/// `now` is always passed in. Like the Runner's rest, it is wall-clock based,
/// so changing the device clock moves it.
struct RestCountdown: Equatable {
    /// The longest rest it holds, the same ceiling as `Step.clampRest`.
    static let maximumSeconds: TimeInterval = 600

    let startedAt: Date
    /// The rest as it started (the step's rest), for display.
    let initialDuration: TimeInterval
    private(set) var deadline: Date

    /// Nil for a non-positive, non-finite or out-of-range duration: no rest.
    init?(seconds: Int, now: Date) {
        guard seconds > 0 else { return nil }
        let duration = min(TimeInterval(seconds), Self.maximumSeconds)
        startedAt = now
        initialDuration = duration
        deadline = now.addingTimeInterval(duration)
    }

    /// A countdown as it was saved. Nil unless every value is one a running
    /// countdown can hold: finite dates, a starting duration within
    /// 0<…≤`maximumSeconds`, and a deadline after the start. The deadline may
    /// be more than `maximumSeconds` after the start, since +15 caps only
    /// what is left, so that is not checked here.
    init?(startedAt: Date, initialDuration: TimeInterval, deadline: Date) {
        let start = startedAt.timeIntervalSinceReferenceDate, end = deadline.timeIntervalSinceReferenceDate
        guard start.isFinite, end.isFinite, initialDuration.isFinite,
              initialDuration > 0, initialDuration <= Self.maximumSeconds, end > start
        else { return nil }
        self.startedAt = startedAt
        self.initialDuration = initialDuration
        self.deadline = deadline
    }

    func remaining(now: Date) -> TimeInterval {
        let value = deadline.timeIntervalSince(now)
        return value.isFinite ? max(0, value) : 0
    }

    /// Whole seconds left, rounded up: "0:01" until it is really over.
    func remainingSeconds(now: Date) -> Int {
        Int(remaining(now: now).rounded(.up))
    }

    func isExpired(now: Date) -> Bool { remaining(now: now) <= 0 }

    /// The arc's share still to run, 0...1: what is left over the rest as it
    /// now stands (start to the current deadline), so +15 / −15 never push it
    /// past full or below empty.
    func fractionRemaining(now: Date) -> Double {
        let total = deadline.timeIntervalSince(startedAt)
        guard total.isFinite, total > 0 else { return 0 }
        return min(1, max(0, remaining(now: now) / total))
    }

    /// Moves the deadline by `seconds`, keeping what is left within
    /// 0...`maximumSeconds`. An expired countdown stays expired: a late +15
    /// never brings a finished rest back.
    func adjusted(by seconds: Int, now: Date) -> RestCountdown {
        guard !isExpired(now: now) else { return self }
        var copy = self
        let left = min(Self.maximumSeconds, max(0, remaining(now: now) + TimeInterval(seconds)))
        copy.deadline = now.addingTimeInterval(left)
        return copy
    }
}

/// What `RestTimerStore` keeps across a relaunch: the running rest and the
/// rests that ended at their deadline whose notification was left for the
/// system. Values only — no grant, revision, task or model object; a
/// restored rest takes a new grant from the scope it is restored under.
struct FreeWorkoutRestSnapshot: Codable, Equatable {
    static let currentVersion = 1

    struct Entry: Codable, Equatable {
        let sessionId: UUID
        let ownerAccountID: UUID?
        let token: UUID
        let startedAt: Date
        let initialDuration: TimeInterval
        let deadline: Date
        /// For the Home pill; never put in a notification or a log.
        let exerciseTitle: String
    }

    var version = Self.currentVersion
    var active: Entry?
    /// One per workout, in no particular order.
    var lingering: [Entry] = []

    /// One entry per workout across both: what the store itself writes.
    var isConsistent: Bool {
        let ids = lingering.map(\.sessionId) + (active.map { [$0.sessionId] } ?? [])
        return Set(ids).count == ids.count
    }

    var sessionIds: [UUID] { (active.map { [$0.sessionId] } ?? []) + lingering.map(\.sessionId) }
}

/// Where the snapshot's bytes live. Every failure is thrown, never
/// swallowed: the store decides what an unreadable or unwritable snapshot
/// means.
protocol RestSnapshotStorage: AnyObject {
    /// Nil when there is no snapshot.
    func read() throws -> Data?
    func write(_ data: Data) throws
    /// No error when there is nothing to remove.
    func remove() throws
}

/// The production storage: one file in its own directory in Application
/// Support, replaced atomically on every write. Readable after the first
/// unlock (a rest can end while the phone is locked), and kept out of
/// backups — a rest belongs to this device's moment, not to a restored phone.
///
/// The backup exclusion is on the directory, not the file: an atomic write
/// replaces the file, but the directory and its flag stay, so every version
/// of the file is inside an excluded directory. The flag is confirmed before
/// each write; when it cannot be, nothing is written.
final class FileRestSnapshotStorage: RestSnapshotStorage {
    /// The directory could not be kept out of backups, so nothing was written.
    struct BackupExclusionFailed: Error { let underlying: any Error }

    let url: URL
    private let excludeFromBackup: (URL) throws -> Void

    init(url: URL, excludeFromBackup: @escaping (URL) throws -> Void = FileRestSnapshotStorage.excludeFromBackup) {
        self.url = url
        self.excludeFromBackup = excludeFromBackup
    }

    /// `directory` is the snapshot's own folder; Free Workout drafts use
    /// the same file handling as the rest in a folder of their own.
    static func applicationSupport(directory name: String = "FreeWorkoutRest") -> FileRestSnapshotStorage? {
        guard let directory = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) else { return nil }
        return FileRestSnapshotStorage(url: directory.appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("snapshot.json"))
    }

    /// Sets the flag only when it is not already set, so a directory already
    /// excluded never blocks a write.
    static func excludeFromBackup(_ directory: URL) throws {
        if try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true { return }
        var target = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    func read() throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    func write(_ data: Data) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try excludeFromBackup(directory)
        } catch {
            throw BackupExclusionFailed(underlying: error)
        }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func remove() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}

/// The app's one rest timer: the rest after the last set completed in a Free
/// Workout. It belongs to the workout, not to a screen — closing the screen
/// leaves it running, and the reopened screen shows it — but it is never a
/// way around authorization:
/// - it starts only from a screen whose session may write (the caller checks
///   `FreeWorkoutSession.isActive`), and keeps that session's scope grant, so
///   any scope change (A → B → A included) ends it for good;
/// - each rest has its own token; +15 / −15 / 終了 must name the session and
///   the token they were shown for, so an action for an older rest is a no-op;
/// - finish, discard and a scope change end it; ending names the session, so
///   an older workout's cleanup never ends a newer one's rest.
///
/// Kept across a relaunch in a `FreeWorkoutRestSnapshot`, written on each
/// change (never per second) before the notification is touched. A saved
/// rest comes back only once the scope is known, for a workout that is still
/// in progress and still that owner's, with its own token and deadline —
/// see `observe(_:isRestorable:)`. The Runner keeps its own rest.
@MainActor
final class RestTimerStore: ObservableObject {
    static let shared = RestTimerStore(storage: FileRestSnapshotStorage.applicationSupport())

    struct Rest: Equatable {
        let sessionId: UUID
        let ownerAccountID: UUID?
        /// New for every rest, even in the same workout.
        let token: UUID
        var countdown: RestCountdown
        /// The exercise whose set started it, for the Home pill and the
        /// expanded timer. Never put in the notification.
        let exerciseTitle: String
        fileprivate let grant: WorkoutScopeAuthority.Grant?

        static func == (lhs: Rest, rhs: Rest) -> Bool {
            lhs.sessionId == rhs.sessionId && lhs.ownerAccountID == rhs.ownerAccountID
                && lhs.token == rhs.token && lhs.countdown == rhs.countdown
                && lhs.exerciseTitle == rhs.exerciseTitle
        }

        fileprivate var isAuthorized: Bool {
            guard let grant else { return true }
            return grant.authority.isValid(grant, forOwner: ownerAccountID)
        }
    }

    /// Changes only when a rest starts, is adjusted or ends — never per
    /// second; the bar computes the time left itself.
    @Published private(set) var rest: Rest?

    private let notifications: any RunnerNotificationManaging
    private let notificationsEnabled: () -> Bool
    private let now: () -> Date
    private let expiryFeedback: () -> Void
    private let scheduleExpiry: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    /// Bumped by every schedule / cancel, so an answer that comes back for an
    /// older one is dropped.
    private var notificationRevision = 0
    /// When the app last became active, nil while it is not. A rest sounds
    /// only if the app was active from before its deadline: the state at the
    /// moment the expiry runs says nothing about where the deadline passed.
    private var activeSince: Date?
    private var lifecycleObservers: [AnyCancellable] = []
    /// The rest that sounded last, so one rest never sounds twice.
    private var soundedToken: UUID?
    /// Rests that ended at their deadline, one per workout: each one's
    /// notification was left for the system to deliver, but is still this
    /// store's to take back if the scope changes or its workout ends. Kept
    /// past the deadline, since that is not when the system delivers; a
    /// workout's next rest replaces its entry and its end removes it.
    private var lingering: [UUID: Rest] = [:]
    private weak var observedAuthority: WorkoutScopeAuthority?
    /// Nil: nothing is kept across a relaunch (tests, previews).
    private let storage: (any RestSnapshotStorage)?
    /// Called, synchronously, when the snapshot on disk may now be older than
    /// this store: a remove failed, or a write and the stale removal after it
    /// both did. The timer itself still comes back from it as before (#278);
    /// what may not is a Live Activity button bound to it (#281).
    var onUntrustedSnapshot: (() -> Void)?
    /// Read at launch, applied once when the scope is first known.
    private var savedSnapshot: FreeWorkoutRestSnapshot?
    /// Sessions named by a saved snapshot that could not be trusted: their
    /// notifications go once the scope is known.
    private var untrustedSessionIds: [UUID] = []
    /// A snapshot of a version this build does not know: left as it is, and
    /// nothing is written over it.
    private var persistenceSuspended = false
    /// The snapshot could not be read (an I/O error, or the file is still
    /// protected): its version is unknown, so nothing is written over it until
    /// a later read succeeds — see `retryUnreadSnapshot()`.
    private var snapshotUnread = false
    /// This process changed the rest state while the snapshot was unread:
    /// the snapshot is then older than memory and never restored.
    private var changedWhileUnread = false
    /// The scope generation the saved snapshot was (or would have been)
    /// applied under. A snapshot read only after a later scope change was
    /// revoked by it and is not restored.
    private var restoreGeneration: Int?
    /// The pending-list read in flight, and the state it was started in.
    /// A newer read makes an older one's answer moot; a change to the state
    /// makes its own answer moot.
    private var reconcileSerial = 0
    private var reconcileInFlight: (serial: Int, stamp: ReconcileStamp)?
    /// Consecutive adds the center answered with an error, for the latest
    /// request of one rest at one deadline. Only a real add failure counts:
    /// notifications off, authorization denied or undetermined, and a
    /// request superseded before its answer never reach the center's verdict.
    /// A success, a new rest or deadline, and turning notifications on start
    /// it over. One slot, so it never grows with the number of rests.
    private var addFailures: (key: RecoveryKey, count: Int, capLogged: Bool)?
    /// The revision whose schedule is waiting for the authorization answer:
    /// asked for, not yet handed to the center as an add.
    private var authorizationInFlight: Int?
    /// Re-adds by the reconciliation stop after this many consecutive
    /// failures of the same rest's request.
    static let maximumAddFailures = 3
    private var isRestorable: (UUID, UUID?) -> Bool = { _, _ in false }
    private static let log = Logger(subsystem: "com.kounishiyuuki.pulsecue", category: "RestTimer")

    /// How late the expiry may run and still sound. A rest that ran out while
    /// the app was suspended was announced by the notification; the app
    /// coming back minutes later must not beep for it.
    static let expiryFeedbackTolerance: TimeInterval = 2

    init(
        notifications: (any RunnerNotificationManaging)? = nil,
        notificationsEnabled: (() -> Bool)? = nil,
        now: @escaping () -> Date = Date.init,
        lifecycle: NotificationCenter = .default,
        initiallyActive: Bool? = nil,
        expiryFeedback: (() -> Void)? = nil,
        scheduleExpiry: ((TimeInterval, @escaping @MainActor () -> Void) -> Void)? = nil,
        storage: (any RestSnapshotStorage)? = nil
    ) {
        self.storage = storage
        self.notifications = notifications ?? NotificationManager.shared
        self.notificationsEnabled = notificationsEnabled ?? { UserDefaults.standard.bool(forKey: "settings.notificationsEnabled") }
        self.now = now
        let active = initiallyActive ?? (UIApplication.shared.applicationState == .active)
        self.activeSince = active ? now() : nil
        self.expiryFeedback = expiryFeedback ?? Self.playExpiryFeedback
        self.scheduleExpiry = scheduleExpiry ?? { delay, fire in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(max(0, delay)))
                fire()
            }
        }
        lifecycleObservers = [
            lifecycle.publisher(for: UIApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.activeSince = self?.now()
                        self?.retryUnreadSnapshot()
                        self?.reconcileNotifications()
                    }
                },
            lifecycle.publisher(for: UIApplication.willResignActiveNotification)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.activeSince = nil } },
            lifecycle.publisher(for: .restNotificationPreferenceDidChange)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.notificationPreferenceDidChange() } },
            lifecycle.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.retryUnreadSnapshot() } },
        ]
        loadSnapshot()
    }

    /// Ends the rest on every scope change the authority makes — each one,
    /// even A → B → A within one update that SwiftUI would see as nothing.
    /// The authority only calls back; it knows nothing of this store.
    ///
    /// `isRestorable(sessionId, ownerAccountID)` says whether a saved rest's
    /// workout is still an in-progress Free Workout of that owner. The saved
    /// snapshot is applied once, when the scope is first known — now, if it
    /// already is, or on the first change away from `.undetermined`.
    func observe(_ authority: WorkoutScopeAuthority, isRestorable: ((UUID, UUID?) -> Bool)? = nil) {
        guard observedAuthority !== authority else { return }
        observedAuthority = authority
        if let isRestorable { self.isRestorable = isRestorable }
        authority.addObserver { [weak self, weak authority] scope in
            guard let self else { return }
            if let authority { self.restoreSnapshot(from: authority) }
            self.revalidate(scope: scope)
        }
        restoreSnapshot(from: authority)
    }

    /// The sound and haptic the Settings switches allow — the same ones, and
    /// the same switches, as the Runner's.
    private static func playExpiryFeedback() {
        let defaults = UserDefaults.standard
        SoundHapticManager.playRestEndFeedback(
            soundEnabled: defaults.object(forKey: "settings.soundEnabled") as? Bool ?? true,
            hapticsEnabled: defaults.object(forKey: "settings.hapticsEnabled") as? Bool ?? true)
    }

    /// The running rest of `sessionId`, if it is still authorized and not
    /// over. Reading never changes anything.
    func activeRest(for sessionId: UUID) -> Rest? {
        guard let rest, rest.sessionId == sessionId else { return nil }
        return currentRest()
    }

    /// The running rest, whichever workout it belongs to, if it is still
    /// authorized and not over: what Home's pill shows.
    func currentRest() -> Rest? {
        guard let rest, rest.isAuthorized, !rest.countdown.isExpired(now: now()) else { return nil }
        return rest
    }

    /// Starts a new rest for `sessionId`, replacing any other (one rest at a
    /// time). Nil when `grant` is not valid for `ownerAccountID` — nothing
    /// changes — or when the set has no rest (`seconds <= 0`): the previous
    /// rest ends then too, since the set it followed is no longer the last.
    @discardableResult
    func start(sessionId: UUID, ownerAccountID: UUID?, grant: WorkoutScopeAuthority.Grant?, seconds: Int, exerciseTitle: String = "") -> UUID? {
        if let grant, !grant.authority.isValid(grant, forOwner: ownerAccountID) { return nil }
        guard let countdown = RestCountdown(seconds: seconds, now: now()) else {
            end()
            return nil
        }
        return begin(sessionId: sessionId, ownerAccountID: ownerAccountID, grant: grant, countdown: countdown,
                     exerciseTitle: exerciseTitle)
    }

    /// Brings back a rest the workout set aside (a drop added after the set,
    /// then removed): the same deadline, so the time left is not restarted,
    /// under a new token — nothing made for the ended rest (its notification,
    /// its Activity's buttons) acts on this one. Nil, and nothing changes,
    /// unless `grant` is still valid, no rest is running anywhere and the
    /// deadline is still ahead.
    @discardableResult
    func resume(sessionId: UUID, ownerAccountID: UUID?, grant: WorkoutScopeAuthority.Grant?, countdown: RestCountdown,
                exerciseTitle: String) -> UUID? {
        if let grant, !grant.authority.isValid(grant, forOwner: ownerAccountID) { return nil }
        guard rest == nil, !countdown.isExpired(now: now()) else { return nil }
        return begin(sessionId: sessionId, ownerAccountID: ownerAccountID, grant: grant, countdown: countdown,
                     exerciseTitle: exerciseTitle)
    }

    private func begin(sessionId: UUID, ownerAccountID: UUID?, grant: WorkoutScopeAuthority.Grant?,
                       countdown: RestCountdown, exerciseTitle: String) -> UUID {
        let old = rest
        // The new rest's notification takes the identifier over.
        lingering[sessionId] = nil
        let token = UUID()
        rest = Rest(sessionId: sessionId, ownerAccountID: ownerAccountID, token: token, countdown: countdown,
                    exerciseTitle: exerciseTitle, grant: grant)
        persist()
        if let old, old.sessionId != sessionId { cancelNotification(for: old.sessionId) }
        scheduleNotification()
        armExpiry()
        return token
    }

    /// Ends the rest at its deadline even with no timer view on screen. Each
    /// arming is for one token and one deadline; an older one finds the rest
    /// changed and does nothing.
    private func armExpiry() {
        guard let rest else { return }
        let token = rest.token
        let deadline = rest.countdown.deadline
        scheduleExpiry(deadline.timeIntervalSince(now())) { [weak self] in
            self?.expire(token: token, deadline: deadline)
        }
    }

    private func expire(token: UUID, deadline: Date) {
        guard let rest, rest.token == token, rest.countdown.deadline == deadline else { return }
        guard rest.countdown.isExpired(now: now()) else {
            armExpiry()
            return
        }
        let onTime = now().timeIntervalSince(deadline) <= Self.expiryFeedbackTolerance
        let activeAcrossDeadline = activeSince.map { $0 <= deadline } ?? false
        retire()
        // In the foreground the system shows no notification (the app has no
        // `willPresent` delegate), so the app sounds instead. A deadline that
        // passed in the background or while inactive was the notification's,
        // even if the app is active again by the time this runs.
        guard onTime, activeAcrossDeadline, soundedToken != token else { return }
        soundedToken = token
        expiryFeedback()
    }

    /// The natural end: the rest and its token go, late answers about it are
    /// dropped, but its notification is not taken back — the system may not
    /// have delivered it yet, and taking it back could lose it.
    /// One snapshot write moves it from running to lingering.
    private func retire(persisting: Bool = true) {
        guard let old = rest else { return }
        rest = nil
        notificationRevision &+= 1
        lingering[old.sessionId] = old
        if persisting { persist() }
    }

    /// +15 / −15 for the rest shown as (`sessionId`, `token`). Reaching 0 ends
    /// it. False, and nothing changed, for any other or a finished rest.
    @discardableResult
    func adjust(by seconds: Int, sessionId: UUID, token: UUID) -> Bool {
        guard var current = activeRest(for: sessionId), current.token == token else { return false }
        current.countdown = current.countdown.adjusted(by: seconds, now: now())
        if current.countdown.isExpired(now: now()) {
            end()
        } else {
            rest = current
            persist()
            scheduleNotification()
            armExpiry()
        }
        return true
    }

    /// 休憩終了 for the rest shown as (`sessionId`, `token`).
    @discardableResult
    func finish(sessionId: UUID, token: UUID) -> Bool {
        guard let current = activeRest(for: sessionId), current.token == token else { return false }
        end()
        return true
    }

    /// The workout `sessionId` ended (finished or discarded): its rest goes.
    /// Another workout's rest is left alone.
    func endRest(of sessionId: UUID) {
        let hadLingering = lingering.removeValue(forKey: sessionId) != nil
        let hadRest = rest?.sessionId == sessionId
        guard hadLingering || hadRest else { return }
        if hadRest { rest = nil }
        persist()
        cancelNotification(for: sessionId)
    }

    /// Drops a rest that is over, or that `scope` may no longer see: called
    /// on a scope change and when the app comes back to the foreground. The
    /// same scope again keeps a valid rest.
    func revalidate(scope: WorkoutDataScope) {
        // Notifications left after a natural end go with their scope.
        var cancelled: [UUID] = []
        for left in lingering.values where !scope.matches(ownerAccountID: left.ownerAccountID) || !left.isAuthorized {
            lingering[left.sessionId] = nil
            cancelled.append(left.sessionId)
        }
        var changed = !cancelled.isEmpty
        if let rest {
            if !scope.matches(ownerAccountID: rest.ownerAccountID) || !rest.isAuthorized {
                self.rest = nil
                cancelled.append(rest.sessionId)
                changed = true
            } else if rest.countdown.isExpired(now: now()) {
                retire(persisting: false)
                changed = true
            }
        }
        // Saved first, so a relaunch never brings back what this dropped.
        if changed { persist() }
        for sessionId in cancelled { cancelNotification(for: sessionId) }
    }

    /// Every end but the natural one: the notification goes too.
    private func end() {
        guard let old = rest else { return }
        rest = nil
        persist()
        cancelNotification(for: old.sessionId)
    }

    // MARK: Kept across a relaunch

    private func entry(_ rest: Rest) -> FreeWorkoutRestSnapshot.Entry {
        .init(sessionId: rest.sessionId, ownerAccountID: rest.ownerAccountID, token: rest.token,
              startedAt: rest.countdown.startedAt, initialDuration: rest.countdown.initialDuration,
              deadline: rest.countdown.deadline, exerciseTitle: rest.exerciseTitle)
    }

    /// Writes what the store holds now. A failed write removes the file
    /// instead, so an older snapshot never outlives the change it missed;
    /// the rest itself carries on in memory either way.
    ///
    /// The three failures are told apart in the log: encoding, the backup
    /// exclusion (nothing was written — a file that might be backed up is
    /// never left), and the write itself. Each leaves no snapshot on disk,
    /// and the next change tries again.
    private func persist() {
        guard let storage, !persistenceSuspended else { return }
        if snapshotUnread {
            // Saved by the retry once the version is known to be this build's.
            changedWhileUnread = true
            retryUnreadSnapshot()
            return
        }
        let snapshot = FreeWorkoutRestSnapshot(
            active: rest.map(entry),
            lingering: lingering.values.sorted { $0.sessionId.uuidString < $1.sessionId.uuidString }.map(entry)
        )
        do {
            if snapshot.active == nil && snapshot.lingering.isEmpty {
                try storage.remove()
                return
            }
        } catch {
            Self.log.error("Removing the rest failed: \(String(describing: type(of: error)), privacy: .public)")
            onUntrustedSnapshot?()
            return
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(snapshot)
        } catch {
            Self.log.error("Encoding the rest failed: \(String(describing: type(of: error)), privacy: .public)")
            removeStaleSnapshot(storage)
            return
        }
        do {
            try storage.write(data)
        } catch let error as FileRestSnapshotStorage.BackupExclusionFailed {
            Self.log.error("Keeping the rest out of backups failed; not saved: \(String(describing: type(of: error.underlying)), privacy: .public)")
            removeStaleSnapshot(storage)
        } catch {
            Self.log.error("Writing the rest failed: \(String(describing: type(of: error)), privacy: .public)")
            removeStaleSnapshot(storage)
        }
    }

    /// An older snapshot must not outlive the change it missed.
    private func removeStaleSnapshot(_ storage: any RestSnapshotStorage) {
        do {
            try storage.remove()
        } catch {
            Self.log.error("Removing the stale rest failed: \(String(describing: type(of: error)), privacy: .public)")
            onUntrustedSnapshot?()
        }
    }

    /// Reads a snapshot that could not be read before, once storage may be
    /// back (a change to save, the app becoming active, protected data
    /// becoming available). Its version is checked first: another build's is
    /// left alone for good. A readable one of this version is restored only
    /// if this process has changed nothing and no scope change came since the
    /// scope was first known; otherwise memory wins, the snapshot's workouts'
    /// notifications go, and memory is what gets saved.
    private func retryUnreadSnapshot() {
        guard snapshotUnread, !persistenceSuspended else { return }
        loadSnapshot()
        guard !snapshotUnread else { return }
        // Readable now: what was held back can be reconciled.
        defer { reconcileNotifications() }
        guard !persistenceSuspended else { return }
        let superseded = changedWhileUnread
            || (restoreGeneration != nil && observedAuthority.map { $0.generation != restoreGeneration } ?? true)
        changedWhileUnread = false
        if superseded {
            let stale = (savedSnapshot?.sessionIds ?? []) + untrustedSessionIds
            savedSnapshot = nil
            untrustedSessionIds = []
            for sessionId in stale where rest?.sessionId != sessionId && lingering[sessionId] == nil {
                cancelNotification(for: sessionId)
            }
            persist()
        } else if let authority = observedAuthority {
            restoreSnapshot(from: authority)
        }
    }

    /// Reads the saved snapshot at launch (and again by
    /// `retryUnreadSnapshot()`). Nothing is shown or scheduled from it yet:
    /// that waits for the scope.
    ///
    /// No file: nothing to restore. Unreadable (an I/O error, or still
    /// protected before the first unlock): left in place, not written over,
    /// read again later. Damaged JSON: removed. Another version: left alone,
    /// never written over. Readable but naming one workout twice: not
    /// trusted, its notifications go. Impossible values in an entry are
    /// dropped when the snapshot is applied.
    private func loadSnapshot() {
        guard let storage else { return }
        struct Header: Decodable { let version: Int }
        let data: Data
        do {
            snapshotUnread = false
            guard let read = try storage.read() else { return }
            data = read
        } catch {
            let protected = (error as NSError).domain == NSCocoaErrorDomain
                && (error as NSError).code == NSFileReadNoPermissionError
            Self.log.error("Reading the rest failed (\(protected ? "protected" : "I/O", privacy: .public)): \(String(describing: type(of: error)), privacy: .public)")
            snapshotUnread = true
            return
        }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else {
            Self.log.error("The saved rest is damaged; dropped")
            try? storage.remove()
            return
        }
        guard header.version == FreeWorkoutRestSnapshot.currentVersion else {
            // Written by another build: never read as this one's, never overwritten.
            persistenceSuspended = true
            return
        }
        guard let snapshot = try? JSONDecoder().decode(FreeWorkoutRestSnapshot.self, from: data) else {
            Self.log.error("The saved rest is damaged; dropped")
            try? storage.remove()
            return
        }
        if snapshot.isConsistent {
            savedSnapshot = snapshot
        } else {
            untrustedSessionIds = snapshot.sessionIds
        }
    }

    /// Applies the saved snapshot under the first known scope, once. A rest
    /// comes back only for an in-progress Free Workout of an owner this scope
    /// matches, with a grant taken now, its own token and its deadline. One
    /// already past its deadline comes back as a lingering notification —
    /// never as a timer, never sounding. Anything else is dropped, and its
    /// workout's notification with it. State this process made since launch
    /// wins over the snapshot.
    private func restoreSnapshot(from authority: WorkoutScopeAuthority) {
        let scope = authority.scope
        guard scope != .undetermined else { return }
        let isFirstKnownScope = restoreGeneration == nil
        if isFirstKnownScope { restoreGeneration = authority.generation }
        guard savedSnapshot != nil || !untrustedSessionIds.isEmpty else {
            // Startup reconciliation, with nothing saved to apply first.
            if isFirstKnownScope { reconcileNotifications() }
            return
        }
        let snapshot = savedSnapshot
        savedSnapshot = nil
        var dropped = untrustedSessionIds
        untrustedSessionIds = []
        let now = now()
        func restored(_ entry: FreeWorkoutRestSnapshot.Entry) -> Rest? {
            guard scope.matches(ownerAccountID: entry.ownerAccountID),
                  let grant = authority.grant(forOwner: entry.ownerAccountID),
                  isRestorable(entry.sessionId, entry.ownerAccountID),
                  let countdown = RestCountdown(startedAt: entry.startedAt, initialDuration: entry.initialDuration,
                                                deadline: entry.deadline),
                  // A deadline further away than a rest can be: the clock went back.
                  countdown.remaining(now: now) <= RestCountdown.maximumSeconds
            else { return nil }
            return Rest(sessionId: entry.sessionId, ownerAccountID: entry.ownerAccountID, token: entry.token,
                        countdown: countdown, exerciseTitle: entry.exerciseTitle, grant: grant)
        }
        func isNewer(_ sessionId: UUID) -> Bool { rest?.sessionId == sessionId || lingering[sessionId] != nil }
        var resumed: Rest?
        for entry in snapshot?.lingering ?? [] where !isNewer(entry.sessionId) {
            if let left = restored(entry) { lingering[entry.sessionId] = left } else { dropped.append(entry.sessionId) }
        }
        if let entry = snapshot?.active, !isNewer(entry.sessionId) {
            if rest != nil {
                dropped.append(entry.sessionId)                 // replaced since launch
            } else if let saved = restored(entry) {
                if saved.countdown.isExpired(now: now) {
                    lingering[entry.sessionId] = saved
                } else {
                    resumed = saved
                }
            } else {
                dropped.append(entry.sessionId)
            }
        }
        if let resumed { rest = resumed }
        persist()
        for sessionId in dropped where !isNewer(sessionId) { cancelNotification(for: sessionId) }
        if resumed != nil { armExpiry() }
        // Startup reconciliation, after the snapshot is applied and checked:
        // a restored rest keeps a pending request already at its deadline,
        // and gets one only when the center has none.
        reconcileNotifications()
    }

    // MARK: Reconciling with the notification center

    /// What a pending-list read was started against. If any of it has
    /// changed by the time the list comes back, the list may predate a
    /// schedule, an adjustment, an end or a scope change, and is not used.
    struct ReconcileStamp: Equatable {
        let revision: Int
        let scopeGeneration: Int
        let rest: RecoveryKey?
        /// Lingering entries by session, as their tokens.
        let lingering: [UUID: UUID]
    }

    struct RecoveryKey: Equatable {
        let token: UUID
        let deadline: Date
    }

    private func reconcileStamp(_ authority: WorkoutScopeAuthority) -> ReconcileStamp {
        ReconcileStamp(revision: notificationRevision, scopeGeneration: authority.generation,
                       rest: rest.map { RecoveryKey(token: $0.token, deadline: $0.countdown.deadline) },
                       lingering: lingering.mapValues(\.token))
    }

    /// Brings the center's `freeWorkoutRest.*` requests in line with the
    /// store: at launch once the snapshot is applied under a known scope, and
    /// whenever the app becomes active. One read of the pending list, never
    /// per second; a call while an identical read is in flight joins it.
    ///
    /// Nothing happens while the scope is undetermined or the snapshot is
    /// unreadable: until then the store cannot tell a stale request from one
    /// it is about to restore.
    func reconcileNotifications() {
        guard let authority = observedAuthority, authority.scope != .undetermined,
              restoreGeneration != nil, !snapshotUnread
        else { return }
        let stamp = reconcileStamp(authority)
        if let inFlight = reconcileInFlight, inFlight.stamp == stamp { return }
        reconcileSerial &+= 1
        let serial = reconcileSerial
        reconcileInFlight = (serial, stamp)
        notifications.fetchPendingRequests { [weak self] requests in
            Task { @MainActor [weak self] in
                self?.applyPendingRequests(requests, serial: serial, stamp: stamp)
            }
        }
    }

    /// The reconciliation rules. Only `freeWorkoutRest.*` is looked at — the
    /// Runner's `rest.*` and anything else are never touched — and nothing is
    /// removed while an add for it is still on its way.
    private func applyPendingRequests(_ requests: [UNNotificationRequest]?, serial: Int, stamp: ReconcileStamp) {
        guard serial == reconcileSerial else { return }                  // a newer read answers instead
        reconcileInFlight = nil
        guard let requests, let authority = observedAuthority else { return }
        guard stamp == reconcileStamp(authority) else {
            reconcileNotifications()                                       // read again, against what is now
            return
        }
        // An owner, grant or scope that no longer holds, and a rest past its
        // deadline: the existing rules first.
        revalidate(scope: authority.scope)
        var unclaimed: [String: UNNotificationRequest] = [:]
        for request in requests where request.identifier.hasPrefix(Self.notificationPrefix) {
            unclaimed[request.identifier] = request
        }
        if let rest {
            let identifier = Self.notificationIdentifier(for: rest.sessionId)
            let pending = unclaimed.removeValue(forKey: identifier)
            if rest.countdown.isExpired(now: now()) {
                // Ending at its deadline right now: its request is the one to deliver.
            } else if !notificationsEnabled() {
                // Off: no request, but the timer, token and deadline stay.
                if pending != nil { cancelNotification(for: rest.sessionId) }
            } else if let pending, Self.trigger(of: pending, matches: rest.countdown.deadline) {
                // Already right: nothing to do.
            } else if authorizationInFlight == notificationRevision || notifications.hasAddInFlight(identifier: identifier) {
                // A schedule is on its way (asking authorization, or added
                // and unanswered); its own answer settles the request.
            } else if mayRetryAdd(for: rest) {
                // Missing, or at an older deadline: the current one, added over it.
                scheduleNotification(replacing: false)
            }
        }
        var pruned = false
        for (sessionId, left) in lingering {
            let identifier = Self.notificationIdentifier(for: sessionId)
            // Still pending: the system has yet to deliver it, so it stays.
            if unclaimed.removeValue(forKey: identifier) != nil { continue }
            // Gone from the center, with nothing on its way, and the very
            // entry the read started with: delivered or removed — either
            // way there is nothing left to track or take back.
            guard stamp.lingering[sessionId] == left.token,
                  !notifications.hasAddInFlight(identifier: identifier)
            else { continue }
            lingering[sessionId] = nil
            pruned = true
        }
        if pruned { persist() }
        // Requests no rest of this store accounts for. Held back while a
        // snapshot another build wrote, or one not yet applied, might name them.
        guard !persistenceSuspended, savedSnapshot == nil, untrustedSessionIds.isEmpty else { return }
        for identifier in unclaimed.keys.sorted() where !notifications.hasAddInFlight(identifier: identifier) {
            notificationRevision &+= 1
            notifications.removeNotification(identifier: identifier)
        }
    }

    /// Whether the reconciliation may add this rest's request once more:
    /// until its latest adds have failed `maximumAddFailures` times in a row.
    /// Each retry is one reconciliation (launch, a foreground, the setting
    /// turned on), never a loop, and the timer itself is never affected.
    private func mayRetryAdd(for rest: Rest) -> Bool {
        let key = RecoveryKey(token: rest.token, deadline: rest.countdown.deadline)
        guard let failures = addFailures, failures.key == key,
              failures.count >= Self.maximumAddFailures
        else { return true }
        if !failures.capLogged {
            Self.log.error("Not re-adding the rest notification: \(failures.count, privacy: .public) adds failed")
            addFailures?.capLogged = true
        }
        return false
    }

    /// The center's answer to the latest add of `key`'s request.
    private func recordAddResult(_ error: Error?, for key: RecoveryKey) {
        guard error != nil else {
            if addFailures?.key == key { addFailures = nil }
            return
        }
        let count = addFailures?.key == key ? addFailures?.count ?? 0 : 0
        addFailures = (key, count + 1, addFailures?.key == key ? addFailures?.capLogged ?? false : false)
    }

    /// The notification setting changed. Whatever was started under the old
    /// setting is moot: the revision moves, so an authorization or add
    /// answer from before is dropped — even if the setting is back on by the
    /// time it arrives. The rest itself, its token, deadline and start, and
    /// the snapshot are left exactly as they are.
    ///
    /// Off takes the running rest's request back. On adds it again at the
    /// current deadline, with a fresh failure count: the person asked for it.
    /// A rest past its deadline, and a naturally ended (lingering) one, get
    /// nothing.
    func notificationPreferenceDidChange() {
        notificationRevision &+= 1
        authorizationInFlight = nil
        guard let rest else { return }
        if notificationsEnabled() {
            guard !rest.countdown.isExpired(now: now()) else { return }
            addFailures = nil
            scheduleNotification(replacing: false)
        } else {
            cancelNotification(for: rest.sessionId)
        }
    }

    /// Whether `request` fires at `deadline`, to the second, as
    /// `NotificationManager` builds the trigger: the same calendar components,
    /// so a fraction of a second never counts as a difference, and a time zone
    /// change (which moves what those components mean) does. A trigger of any
    /// other kind never matches.
    static func trigger(of request: UNNotificationRequest, matches deadline: Date) -> Bool {
        guard let trigger = request.trigger as? UNCalendarNotificationTrigger else { return false }
        let wanted = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: deadline)
        let have = trigger.dateComponents
        return have.year == wanted.year && have.month == wanted.month && have.day == wanted.day
            && have.hour == wanted.hour && have.minute == wanted.minute && have.second == wanted.second
    }

    static let notificationPrefix = "freeWorkoutRest."

    static func notificationIdentifier(for sessionId: UUID) -> String {
        // Not the Runner's "rest.<id>": the two never cancel each other's.
        notificationPrefix + sessionId.uuidString
    }

    private func cancelNotification(for sessionId: UUID) {
        notificationRevision &+= 1
        notifications.removeNotification(identifier: Self.notificationIdentifier(for: sessionId))
    }

    /// Replaces the pending notification with one at the current deadline.
    /// Authorization is asked asynchronously; the answer is used only if it
    /// is still about this very rest at this very deadline.
    /// `replacing: false` (a restored rest) adds over the pending request
    /// rather than removing it first: the system replaces a request with the
    /// same identifier, and a failed add then leaves the one already there.
    private func scheduleNotification(replacing: Bool = true) {
        guard let current = rest else { return }
        if replacing {
            cancelNotification(for: current.sessionId)
        } else {
            notificationRevision &+= 1
        }
        guard notificationsEnabled() else { return }
        let revision = notificationRevision
        let identifier = Self.notificationIdentifier(for: current.sessionId)
        authorizationInFlight = revision
        notifications.getAuthorizationStatus { [weak self] status in
            Task { @MainActor [weak self] in
                if self?.authorizationInFlight == revision { self?.authorizationInFlight = nil }
                guard let self, revision == self.notificationRevision,
                      let rest = self.rest, rest.token == current.token,
                      rest.countdown.deadline == current.countdown.deadline,
                      !rest.countdown.isExpired(now: self.now()),
                      // Settings may have turned notifications off while
                      // authorization was being read.
                      self.notificationsEnabled(),
                      status == .authorized || status == .provisional
                else { return }
                let key = RecoveryKey(token: rest.token, deadline: rest.countdown.deadline)
                self.notifications.scheduleRestNotification(deadline: rest.countdown.deadline, identifier: identifier) { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        guard revision != self.notificationRevision else {
                            // Still the latest request: its answer is the one that counts.
                            self.recordAddResult(error, for: key)
                            return
                        }
                        // The rest ended at its deadline: this notification
                        // is the one the system should deliver, even if
                        // another workout's rest has started since.
                        if let left = self.lingering[current.sessionId], left.token == current.token,
                           left.countdown.deadline == current.countdown.deadline { return }
                        // Superseded while it was being added: take it back,
                        // and put the current rest's back if this removed it.
                        self.notifications.removeNotification(identifier: identifier)
                        if let rest = self.rest, rest.sessionId == current.sessionId, !rest.countdown.isExpired(now: self.now()) {
                            self.scheduleNotification()
                        }
                    }
                }
            }
        }
    }
}

/// What `FreeWorkoutDraftStore` keeps across a relaunch: each workout's open
/// rows, values only. A drop's group is its position (the working row above
/// it), so the key and kind carry it. No scope generation: a restored draft
/// is matched to its workout's owner when the workout is opened again.
struct FreeWorkoutDraftSnapshot: Codable, Equatable {
    static let currentVersion = 1

    struct Row: Codable, Equatable {
        let stepId: UUID
        let setIndex: Int
        let rowId: UUID
        let weightKg: Double?
        let reps: Int
        let edited: Bool
        let weightEdited: Bool
        let repsEdited: Bool
        let durationMinutes: String
        let durationSeconds: String
        /// `WorkoutSetType.rawValue`; a row with an unknown kind is dropped.
        let setType: String
        /// The step's row count when this was saved. Rows are keyed by
        /// position, so a file that missed a row being added or removed
        /// (the process ended between the model save and this write) would
        /// put its values on the wrong rows: such a step's drafts are
        /// dropped instead. Nil in files written before it was kept: such a
        /// row cannot be checked and is dropped when its workout opens.
        var stepSets: Int? = nil
        /// `Draft.carried`; nil when none, and in older files.
        var carriedReps: Int? = nil
        var carriedWeightKg: Double? = nil
    }

    /// A superset round's rest that has started (#295): the round is the
    /// one this logged set belongs to now, so it follows the set when rows
    /// are added or removed and never lands on another round.
    struct RestedSet: Codable, Hashable {
        let groupId: UUID
        let resultId: UUID
    }

    struct Session: Codable, Equatable {
        let sessionId: UUID
        let ownerAccountID: UUID?
        let rows: [Row]
        /// Nil in files written before it was kept, and read as none.
        /// Another build of version 1 ignores it.
        var rested: [RestedSet]? = nil
    }

    var version = Self.currentVersion
    var sessions: [Session] = []
}

/// Values typed into set rows not yet logged, per workout.
///
/// Closing the workout screen and resuming it keeps them, and so does a
/// relaunch (#289): with storage, every change is saved — coalesced to one
/// write per main-queue turn, and written at once when the app resigns
/// active — so a killed process loses at most the change made in that turn.
/// Drafts read back from disk are only a hint: the workout's owner and its
/// logged sets decide what survives (`claim`). The row count and logged sets
/// always come back from the store. Keyed by session so two leftover
/// workouts never share a draft.
@MainActor
final class FreeWorkoutDraftStore {
    static let shared = FreeWorkoutDraftStore(storage: FileRestSnapshotStorage.applicationSupport(
        directory: "FreeWorkoutDraft"
    ), observesLifecycle: true)
    private static let log = Logger(subsystem: "com.kounishiyuuki.pulsecue", category: "FreeWorkoutDraft")

    struct Draft: Equatable {
        /// This open row's identity while it exists. A row has no
        /// `StepResult` until it is logged, and its `setIndex` shifts when a
        /// row above is removed, so an action made for the row carries this
        /// to make sure it still lands on the same row — never on the row
        /// that moved into its place or a new one added at its position.
        let rowId: UUID
        var weightKg: Double?
        var reps: Int
        /// Touched by the user (any value, duration included): kept when the
        /// screen is reopened.
        var edited: Bool
        /// Whether the user set this value. A value the user did not set is
        /// a default and follows the row (its kind, its position among the
        /// working sets, the sets logged above); one the user set is never
        /// replaced, even when it equals the default.
        var weightEdited: Bool
        var repsEdited: Bool
        /// A timed set's duration as typed; empty until entered.
        var duration = DurationEntry()
        /// The kind the row will be logged as. New rows are working.
        var setType: WorkoutSetType = .working

        init(
            rowId: UUID = UUID(),
            weightKg: Double?,
            reps: Int,
            edited: Bool,
            duration: DurationEntry = DurationEntry(),
            setType: WorkoutSetType = .working
        ) {
            self.rowId = rowId
            self.weightKg = weightKg
            self.reps = reps
            self.edited = edited
            self.weightEdited = edited
            self.repsEdited = edited
            self.duration = duration
            self.setType = setType
        }

        /// The working values this row took from the set above it when the
        /// user added it (`addSet`): its working default from then on, in
        /// place of the last performance. Not a value the user set, so a
        /// warm-up still drops it.
        struct Carried: Equatable {
            let weightKg: Double?
            let reps: Int
        }
        var carried: Carried? = nil

        /// Worth keeping when the screen is reopened: anything the user chose.
        var isUserChoice: Bool { edited || setType != .working || carried != nil }
    }

    private struct Entry: Equatable {
        let ownerAccountID: UUID?
        var drafts: [FreeWorkoutViewModel.RowKey: Draft]
        /// Each step's row count the drafts were keyed against.
        var stepSets: [UUID: Int] = [:]
    }

    private var bySession: [UUID: Entry] = [:]
    private struct RestedEntry: Equatable {
        let ownerAccountID: UUID?
        var sets: Set<FreeWorkoutDraftSnapshot.RestedSet>
    }
    /// Superset rounds whose rest has started, per workout. Kept apart from
    /// the drafts: a workout with no open row can still have rested rounds.
    private var restedBySession: [UUID: RestedEntry] = [:]
    /// Read from disk and not yet claimed by an open screen.
    private var unclaimed: Set<UUID> = []

    /// Nil: nothing is kept across a relaunch (tests, previews).
    private let storage: (any RestSnapshotStorage)?
    private let scheduleFlush: (@escaping @MainActor () -> Void) -> Void
    /// The file could not be read yet (I/O, or protected before the first
    /// unlock): it is not written over until it has been read.
    private var snapshotUnread = false
    /// Written by another build: never read as this one's, never overwritten.
    private var persistenceSuspended = false
    private var flushPending = false
    private var lifecycleObservers: [AnyCancellable] = []

    init(
        storage: (any RestSnapshotStorage)? = nil,
        observesLifecycle: Bool = false,
        scheduleFlush: @escaping (@escaping @MainActor () -> Void) -> Void = { work in
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    ) {
        self.storage = storage
        self.scheduleFlush = scheduleFlush
        load()
        if observesLifecycle {
            for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
                lifecycleObservers.append(NotificationCenter.default.publisher(for: name)
                    .sink { [weak self] _ in MainActor.assumeIsolated { self?.flush() } })
            }
        }
    }

    var sessionIds: Set<UUID> { Set(bySession.keys).union(restedBySession.keys) }

    func rested(for sessionId: UUID) -> Set<FreeWorkoutDraftSnapshot.RestedSet> {
        restedBySession[sessionId]?.sets ?? []
    }

    func setRested(_ sets: Set<FreeWorkoutDraftSnapshot.RestedSet>, for sessionId: UUID, ownerAccountID: UUID?) {
        let entry = sets.isEmpty ? nil : RestedEntry(ownerAccountID: ownerAccountID, sets: sets)
        guard restedBySession[sessionId] != entry else { return }
        restedBySession[sessionId] = entry
        unclaimed.remove(sessionId)
        changed()
    }

    func drafts(for sessionId: UUID) -> [FreeWorkoutViewModel.RowKey: Draft] {
        bySession[sessionId]?.drafts ?? [:]
    }

    func set(_ drafts: [FreeWorkoutViewModel.RowKey: Draft], for sessionId: UUID, ownerAccountID: UUID?,
             stepSets: [UUID: Int] = [:]) {
        let entry = drafts.isEmpty ? nil : Entry(ownerAccountID: ownerAccountID, drafts: drafts, stepSets: stepSets)
        guard bySession[sessionId] != entry else { return }
        bySession[sessionId] = entry
        unclaimed.remove(sessionId)
        changed()
    }

    func clear(_ sessionId: UUID) {
        unclaimed.remove(sessionId)
        let hadDrafts = bySession.removeValue(forKey: sessionId) != nil
        let hadRested = restedBySession.removeValue(forKey: sessionId) != nil
        guard hadDrafts || hadRested else { return }
        changed()
    }

    /// Drops `scope`'s entries not in `sessionIds`. Entries of other owners
    /// are left alone — an account switch must not erase their drafts.
    func prune(in scope: WorkoutDataScope, keeping sessionIds: Set<UUID>) {
        let kept = bySession.filter { id, entry in
            sessionIds.contains(id) || !scope.matches(ownerAccountID: entry.ownerAccountID)
        }
        let keptRested = restedBySession.filter { id, entry in
            sessionIds.contains(id) || !scope.matches(ownerAccountID: entry.ownerAccountID)
        }
        guard kept.count != bySession.count || keptRested.count != restedBySession.count else { return }
        bySession = kept
        restedBySession = keptRested
        unclaimed.formIntersection(Set(kept.keys).union(keptRested.keys))
        changed()
    }

    /// Called when `sessionId`'s screen opens. Drafts read from disk are
    /// kept only for the workout's own owner, and only for rows that are
    /// still open: a row logged or skipped since (the process ended after
    /// the set was saved, before its draft was) keeps its record, and a row
    /// past the step's count, or of a step no longer there, is gone.
    /// A step whose row count is not the one its drafts were saved against
    /// loses them all: a lost value, never a value on another row.
    func claim(_ sessionId: UUID, ownerAccountID: UUID?, stepSets: [UUID: Int], resultIds: Set<UUID> = [],
               isOpenRow: (FreeWorkoutViewModel.RowKey) -> Bool) {
        guard unclaimed.remove(sessionId) != nil else { return }
        // Rested rounds read from disk: the workout's own owner only, and
        // only for sets still logged (a removed set takes its mark with it).
        if let rested = restedBySession[sessionId] {
            let kept = rested.ownerAccountID == ownerAccountID ? rested.sets.filter { resultIds.contains($0.resultId) } : Set()
            if kept != rested.sets {
                restedBySession[sessionId] = kept.isEmpty ? nil : RestedEntry(ownerAccountID: ownerAccountID, sets: kept)
                changed()
            }
        }
        guard let entry = bySession[sessionId] else { return }
        guard entry.ownerAccountID == ownerAccountID else {
            bySession[sessionId] = nil
            changed()
            return
        }
        let open = entry.drafts.filter { key, _ in
            // No count saved (a file from before it was kept): it cannot be
            // checked, so the store's rows win.
            guard let saved = entry.stepSets[key.stepId], saved == stepSets[key.stepId] else { return false }
            return isOpenRow(key)
        }
        guard open.count != entry.drafts.count else { return }
        bySession[sessionId] = open.isEmpty ? nil
            : Entry(ownerAccountID: ownerAccountID, drafts: open, stepSets: entry.stepSets)
        changed()
    }

    // MARK: Persistence

    private func changed() {
        guard storage != nil, !flushPending else { return }
        flushPending = true
        scheduleFlush { [weak self] in self?.flush() }
    }

    /// Writes what is in memory now. A failed write removes the file, so an
    /// older draft never outlives the change it missed.
    func flush() {
        flushPending = false
        guard let storage, !persistenceSuspended else { return }
        if snapshotUnread {
            load()
            guard !snapshotUnread, !persistenceSuspended else { return }
        }
        let ids = Set(bySession.keys).union(restedBySession.keys).sorted { $0.uuidString < $1.uuidString }
        let snapshot = FreeWorkoutDraftSnapshot(sessions: ids
            .map { id in
                let entry = bySession[id] ?? Entry(ownerAccountID: restedBySession[id]?.ownerAccountID, drafts: [:])
                let rested = restedBySession[id]?.sets.sorted {
                    ($0.groupId.uuidString, $0.resultId.uuidString) < ($1.groupId.uuidString, $1.resultId.uuidString)
                }
                return FreeWorkoutDraftSnapshot.Session(sessionId: id, ownerAccountID: entry.ownerAccountID, rows: entry.drafts
                    .sorted { ($0.key.stepId.uuidString, $0.key.setIndex) < ($1.key.stepId.uuidString, $1.key.setIndex) }
                    .map { key, draft in
                        FreeWorkoutDraftSnapshot.Row(
                            stepId: key.stepId, setIndex: key.setIndex, rowId: draft.rowId,
                            weightKg: draft.weightKg, reps: draft.reps, edited: draft.edited,
                            weightEdited: draft.weightEdited, repsEdited: draft.repsEdited,
                            durationMinutes: draft.duration.minutes, durationSeconds: draft.duration.seconds,
                            setType: draft.setType.rawValue, stepSets: entry.stepSets[key.stepId],
                            carriedReps: draft.carried?.reps, carriedWeightKg: draft.carried?.weightKg
                        )
                    }, rested: rested)
            })
        do {
            if snapshot.sessions.isEmpty {
                try storage.remove()
            } else {
                try storage.write(JSONEncoder().encode(snapshot))
            }
        } catch {
            Self.log.error("Saving the drafts failed: \(String(describing: type(of: error)), privacy: .public)")
            do {
                try storage.remove()
            } catch {
                Self.log.error("Removing the stale drafts failed: \(String(describing: type(of: error)), privacy: .public)")
            }
        }
    }

    /// No file: nothing. Unreadable: left in place and read again before the
    /// next write. Damaged: removed. Another version: left alone for good.
    /// Entries already in memory win over the file's for the same workout.
    private func load() {
        guard let storage else { return }
        struct Header: Decodable { let version: Int }
        let data: Data
        do {
            snapshotUnread = false
            guard let read = try storage.read() else { return }
            data = read
        } catch {
            Self.log.error("Reading the drafts failed: \(String(describing: type(of: error)), privacy: .public)")
            snapshotUnread = true
            return
        }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else {
            Self.log.error("The saved drafts are damaged; dropped")
            try? storage.remove()
            return
        }
        guard header.version == FreeWorkoutDraftSnapshot.currentVersion else {
            persistenceSuspended = true
            return
        }
        guard let snapshot = try? JSONDecoder().decode(FreeWorkoutDraftSnapshot.self, from: data) else {
            Self.log.error("The saved drafts are damaged; dropped")
            try? storage.remove()
            return
        }
        for session in snapshot.sessions where restedBySession[session.sessionId] == nil {
            guard let rested = session.rested, !rested.isEmpty else { continue }
            restedBySession[session.sessionId] = RestedEntry(ownerAccountID: session.ownerAccountID, sets: Set(rested))
            unclaimed.insert(session.sessionId)
        }
        for session in snapshot.sessions where bySession[session.sessionId] == nil {
            var drafts: [FreeWorkoutViewModel.RowKey: Draft] = [:]
            var stepSets: [UUID: Int] = [:]
            for row in session.rows where row.setIndex >= 0 {
                guard let setType = WorkoutSetType(rawValue: row.setType) else { continue }
                var draft = Draft(rowId: row.rowId, weightKg: row.weightKg, reps: row.reps, edited: row.edited,
                                  duration: DurationEntry(minutes: row.durationMinutes, seconds: row.durationSeconds),
                                  setType: setType)
                draft.weightEdited = row.weightEdited
                draft.repsEdited = row.repsEdited
                if let reps = row.carriedReps { draft.carried = .init(weightKg: row.carriedWeightKg, reps: reps) }
                drafts[FreeWorkoutViewModel.RowKey(stepId: row.stepId, setIndex: row.setIndex)] = draft
                if let sets = row.stepSets { stepSets[row.stepId] = sets }
            }
            guard !drafts.isEmpty else { continue }
            bySession[session.sessionId] = Entry(ownerAccountID: session.ownerAccountID, drafts: drafts, stepSets: stepSets)
            unclaimed.insert(session.sessionId)
        }
    }
}

/// The Free Workout screen's state. Exercises and sets come from the store
/// through `FreeWorkoutSession`; the only thing held here is the *draft* of
/// rows not yet logged — values typed into a row before ✓ or Skip, kept by
/// `FreeWorkoutDraftStore` (in its own file, never as a `StepResult`).
@MainActor
final class FreeWorkoutViewModel: ObservableObject, Identifiable {

    struct RowKey: Hashable {
        let stepId: UUID
        let setIndex: Int
    }

    /// Which row an action was made for: a logged set by its `StepResult.id`,
    /// an open row by its draft's `rowId`. An action whose row is no longer
    /// at its key does nothing.
    enum RowIdentity: Hashable {
        case draft(UUID)
        case result(UUID)
    }

    /// A row as an action saw it when it was rendered: which row (`identity`)
    /// and where it was (`key`). Every row action takes one and does nothing
    /// unless that same row is still at that key (#269) — a removed row, the
    /// row that moved into its place, a new row added there, or an open row
    /// since logged (its identity is then its result's) are all refused.
    struct RowRef: Hashable {
        let identity: RowIdentity
        let key: RowKey
    }

    struct SetRow: Identifiable, Equatable {
        enum State: Equatable { case draft, done, skipped }
        let key: RowKey
        var id: RowKey { key }
        var number: Int { key.setIndex + 1 }
        let state: State
        var identity: RowIdentity
        var ref: RowRef { RowRef(identity: identity, key: key) }
        /// The kind it was logged as, or will be. Timed rows are working.
        var setType: WorkoutSetType = .working
        /// "W" or its number among the working sets (`SetTypeNumbering`).
        var label: SetTypeNumbering.Label = .working(1)
        let weightKg: Double?
        let reps: Int
        /// A timed set's duration: as typed on an open row, as recorded on a
        /// done one (or the edit that could not be saved yet).
        var duration = DurationEntry()
        /// A done set's reps in reserve as recorded; nil when not recorded,
        /// and always nil for any other row.
        var repsInReserve: Int? = nil

        /// A timed row completes only with a valid duration.
        func durationIssue(tracksReps: Bool) -> DurationEntry.Issue? {
            tracksReps ? nil : duration.issue
        }
    }

    struct ExerciseCard: Identifiable, Equatable {
        let id: UUID
        let title: String
        let acceptsWeight: Bool
        /// False for timed movements: no rep editor, and no reps are recorded.
        let tracksReps: Bool
        let previousText: String?
        let rows: [SetRow]
        let canRemove: Bool
        let canAddSet: Bool
        /// The rest the exercise's next completed set starts, in seconds.
        let restSeconds: Int
        /// Its place in a superset; nil for a plain exercise.
        var superset: SupersetBadge? = nil
        /// The exercise whose Form Guide「フォームを見る」opens: the step's
        /// persisted id when it has a guide (`Step.hasResolvableGuide`, as
        /// the Runner), never a guess from the title. Nil hides the entry.
        var guideExerciseId: ExerciseID? = nil
    }

    /// A superset member's place, with the same labels as the routine
    /// editor: "スーパーセット A", "A1"/"A2" by member order.
    struct SupersetBadge: Equatable {
        let letter: String
        let number: Int
        let isFirst: Bool
        let isLast: Bool
        /// The round to do now (1-based) and how many there are; nil when
        /// every round is processed.
        let currentRound: Int?
        let rounds: Int
        /// The group's rest after each round: the last member's.
        let restSeconds: Int
        /// The suggested next set, "B2"; nil when nothing is left open.
        let nextText: String?
    }

    private typealias Draft = FreeWorkoutDraftStore.Draft

    let session: FreeWorkoutSession
    nonisolated let id: UUID
    private let context: ModelContext

    @Published private(set) var cards: [ExerciseCard] = []
    /// The row the editor below the list works on.
    @Published var selected: RowKey?
    @Published private(set) var finishOutcome: FreeWorkoutSession.FinishOutcome?
    @Published private(set) var completion: WorkoutCompletionSummary?

    private let draftStore: FreeWorkoutDraftStore
    /// This workout's drafts, kept in the process-wide store so they outlive
    /// this screen (see `FreeWorkoutDraftStore`).
    private var drafts: [RowKey: Draft] {
        get { draftStore.drafts(for: id) }
        set { draftStore.set(newValue, for: id, ownerAccountID: session.session.ownerAccountID, stepSets: stepSets) }
    }
    private var stepSets: [UUID: Int] {
        Dictionary(session.steps.map { ($0.id, $0.sets) }, uniquingKeysWith: { first, _ in first })
    }
    private var previousTextByStep: [UUID: String?] = [:]
    private var previousByStep: [UUID: PreviousPerformance?] = [:]

    /// The app's rest timer. Read by the timer bar, which observes it on its
    /// own so the rows are never rebuilt for it.
    let restTimers: RestTimerStore

    init(session: FreeWorkoutSession, context: ModelContext, drafts: FreeWorkoutDraftStore, restTimers: RestTimerStore? = nil) {
        self.session = session
        self.id = session.session.id
        self.context = context
        self.draftStore = drafts
        self.restTimers = restTimers ?? .shared
        // Drafts saved before a relaunch: logged rows keep their records.
        let steps = Dictionary(session.steps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        drafts.claim(id, ownerAccountID: session.session.ownerAccountID, stepSets: steps.mapValues(\.sets),
                     resultIds: Set(session.steps.flatMap { session.results(for: $0).map(\.id) })) { key in
            guard let step = steps[key.stepId], key.setIndex < step.sets else { return false }
            return !session.results(for: step).contains { $0.setIndex == key.setIndex }
        }
        // Only what the user typed survives a reopen; untouched defaults are
        // recomputed from the store as it is now.
        self.drafts = self.drafts.filter(\.value.isUserChoice)
        rebuild()
        // A round already over when the workout opens has had its rest — or
        // its mark was lost (the process ended, or the file could not be
        // saved). The logged sets decide: it never rests again.
        markEndedRoundsRested()
        selected = firstOpenRow()
    }

    var startedAt: Date { session.session.startedAt }

    func elapsedText(now: Date) -> String {
        DateUtils.formatDuration(seconds: session.elapsedSeconds(now: now))
    }

    // MARK: Exercises

    func addExercise(_ exercise: Exercise) {
        guard let step = session.addExercise(exercise) else { return }
        saveAndRebuild(select: RowKey(stepId: step.id, setIndex: 0))
    }

    /// A custom machine: no catalogue id, so no previous performance.
    func addExercise(exerciseId: String?, title: String) {
        guard let step = session.addExercise(exerciseId: exerciseId, title: title) else { return }
        saveAndRebuild(select: RowKey(stepId: step.id, setIndex: 0))
    }

    func removeExercise(_ stepId: UUID) {
        heldRest = nil
        guard let step = step(stepId), session.removeExercise(step) else { return }
        drafts = drafts.filter { $0.key.stepId != stepId }
        saveAndRebuild(select: selected?.stepId == stepId ? nil : selected)
    }

    /// The exercise's rest from now on. The rest running now keeps its own
    /// time: that is the set's rest, adjusted only by ±15.
    func setRestSeconds(_ seconds: Int, for stepId: UUID) {
        guard let step = step(stepId), session.setRestSeconds(seconds, for: step) else { return }
        saveAndRebuild(select: selected)
    }

    func moveExercises(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard source.count == 1, let from = source.first else { return }
        // `onMove` gives the index *before* removal; the domain wants it after.
        let to = destination > from ? destination - 1 : destination
        guard from != to, session.moveExercise(from: from, to: to) else { return }
        saveAndRebuild(select: selected)
    }

    // MARK: Sets

    func addSet(to stepId: UUID) {
        // The values on screen now, read before the row is added: the new
        // working set starts from this exercise's last working set as it
        // stands — logged or still open — never a warm-up's or a drop's, and
        // never another exercise's. With none, the defaults decide (the last
        // performance, then the target), as before.
        let above = cards.first { $0.id == stepId }?.rows.last { $0.setType == .working && $0.state != .skipped }
        guard let step = step(stepId), session.addSet(to: step) else { return }
        heldRest = nil
        let key = RowKey(stepId: stepId, setIndex: step.sets - 1)
        if let above {
            // What is shown on that row is copied, typed or not, logged or
            // not, and fixed when added: later edits above never change it.
            // Kept on reopen and across a relaunch (#294). RIR and state are
            // not copied. Rows not added by the user (a workout's first row)
            // keep the last performance by working position.
            var draft = Draft(weightKg: above.weightKg, reps: above.reps, edited: false,
                              duration: tracksReps(step) ? DurationEntry() : above.duration)
            draft.carried = .init(weightKg: above.weightKg, reps: above.reps)
            drafts[key] = draft
        }
        saveAndRebuild(select: key)
    }

    /// Whether the exercise can take a drop now: a rep-counted exercise whose
    /// last row is a working set or one of its drops. A drop is added right
    /// after its group, so it always drops from the working set above it.
    func canAddDrop(to stepId: UUID) -> Bool {
        guard session.isActive, let card = cards.first(where: { $0.id == stepId }), card.tracksReps, card.canAddSet,
              let last = card.rows.last else { return false }
        return last.setType == .working || last.setType == .drop
    }

    /// Adds an open drop row at the end of the exercise's last group. A rest
    /// started by that group's last set ends: the group is not over yet, and
    /// its rest starts again once the drop is completed.
    func addDrop(to stepId: UUID) {
        guard canAddDrop(to: stepId), let step = step(stepId) else { return }
        let lastWasDone = cards.first { $0.id == stepId }?.rows.last?.state == .done
        let lastRound = cards.first { $0.id == stepId }?.rows.last.flatMap { supersetRound(of: $0.key) }
        guard session.addSet(to: step) else { return }
        let key = RowKey(stepId: stepId, setIndex: step.sets - 1)
        drafts[key] = Draft(weightKg: nil, reps: step.repsTarget, edited: false, setType: .drop)
        if lastWasDone, let rest = activeRest {
            // Set aside, not forgotten: removing the drop again brings it back.
            heldRest = HeldRest(stepId: stepId, countdown: rest.countdown, exerciseTitle: rest.exerciseTitle, round: lastRound)
            restTimers.endRest(of: id)
        }
        // A drop opens its set's round again, as it does a plain exercise's
        // group: completing it ends the round once more.
        if let lastRound { unmarkRested(lastRound) }
        saveAndRebuild(select: key)
    }

    /// The rest a drop added after its set ended, kept until the drop is
    /// removed (it comes back, `resumeHeldRest`) or anything else happens to
    /// the workout's sets or rest (it is dropped). In memory only.
    private struct HeldRest {
        let stepId: UUID
        let countdown: RestCountdown
        let exerciseTitle: String
        /// The superset round whose rest it is, if any.
        var round: SupersetRound? = nil
    }
    private var heldRest: HeldRest?
    /// Superset rounds whose rest has started, so a round rests once even
    /// when a set is added to it and recorded later — across a relaunch too
    /// (kept in `FreeWorkoutDraftStore`). Marked by the round's logged sets.
    fileprivate var restedSets: Set<FreeWorkoutDraftSnapshot.RestedSet> {
        get { draftStore.rested(for: id) }
        set { draftStore.setRested(newValue, for: id, ownerAccountID: session.session.ownerAccountID) }
    }

    /// After a removal: the held rest comes back, with the time it has left,
    /// once its exercise ends on a done set again — every drop added after
    /// it removed — while the workout is active, nothing else is resting and
    /// the deadline is still ahead (`RestTimerStore.resume`). Otherwise it is
    /// dropped for good.
    private func resumeHeldRest() {
        guard let held = heldRest else { return }
        guard let last = cards.first(where: { $0.id == held.stepId })?.rows.last else { heldRest = nil; return }
        if last.setType == .drop, last.state == .draft { return }      // a drop is still open: keep holding
        heldRest = nil
        guard session.isActive, last.state == .done else { return }
        // The round's own rest is back: the round has rested.
        if let round = held.round { markRested(round) }
        restTimers.resume(sessionId: id, ownerAccountID: session.session.ownerAccountID, grant: session.scopeGrant,
                          countdown: held.countdown, exerciseTitle: held.exerciseTitle)
    }

    /// How many drops removing `ref`'s row would also remove: the drops right
    /// below a set that is not one. Zero for a drop, or a stale `ref`.
    func dropCount(after ref: RowRef) -> Int {
        guard let row = current(ref), row.setType != .drop,
              let card = cards.first(where: { $0.id == ref.key.stepId }) else { return 0 }
        return card.rows.drop { $0.key.setIndex <= ref.key.setIndex }.prefix { $0.setType == .drop }.count
    }

    /// Removes the row; a working set takes its drops with it, so no drop is
    /// ever left to fall to the working set above.
    func removeSet(_ ref: RowRef) {
        guard let row = current(ref) else { return }
        if row.setType != .drop, let card = cards.first(where: { $0.id == ref.key.stepId }) {
            let drops = card.rows.drop { $0.key.setIndex <= ref.key.setIndex }.prefix { $0.setType == .drop }
            for drop in drops.reversed() where !removeRow(drop.key) { return }
        }
        guard removeRow(ref.key) else { return }
        saveAndRebuild(select: nil)
        resumeHeldRest()
    }

    private func removeRow(_ key: RowKey) -> Bool {
        guard let step = step(key.stepId), session.removeSet(at: key.setIndex, from: step) else { return false }
        // Later rows shifted down one; so do their drafts.
        var shifted: [RowKey: Draft] = [:]
        for (rowKey, draft) in drafts {
            guard rowKey.stepId == key.stepId else { shifted[rowKey] = draft; continue }
            if rowKey.setIndex < key.setIndex { shifted[rowKey] = draft }
            if rowKey.setIndex > key.setIndex { shifted[RowKey(stepId: rowKey.stepId, setIndex: rowKey.setIndex - 1)] = draft }
        }
        drafts = shifted
        return true
    }

    // MARK: Editing the selected row

    /// Tapping the selected row again closes its editor.
    func select(_ key: RowKey) {
        selected = selected == key ? nil : key
    }

    func adjustWeight(by delta: Double, for ref: RowRef) {
        guard let row = current(ref) else { return }
        setWeight((row.weightKg ?? 0) + delta, for: ref)
    }

    /// Invalid values (negative, over the maximum) are ignored; nil clears.
    func setWeight(_ kg: Double?, for ref: RowRef) {
        guard let row = current(ref) else { return }
        if let kg, SetWeight.validated(kg) == nil { return }
        let value = kg.flatMap(SetWeight.validated)
        edit(ref.key, row: row) { $0.weightKg = value; $0.weightEdited = true }
    }

    /// The plate calculator's "apply": the same edit as typing the weight,
    /// but only onto a row still open (never a logged set) and still the row
    /// the sheet was opened for. False when refused.
    func applyPlateWeight(_ kg: Double, for ref: RowRef) -> Bool {
        guard session.isActive, let row = current(ref), row.state == .draft,
              let value = SetWeight.validated(kg) else { return false }
        setWeight(value, for: ref)
        return current(ref)?.weightKg == value
    }

    func adjustReps(by delta: Int, for ref: RowRef) {
        guard let row = current(ref) else { return }
        setReps(row.reps + delta, for: ref)
    }

    func setReps(_ reps: Int, for ref: RowRef) {
        guard let row = current(ref) else { return }
        edit(ref.key, row: row) { $0.reps = max(0, reps); $0.repsEdited = true }
    }

    /// Kept as typed — an invalid value shows its reason on the row and the
    /// set cannot be completed until it is fixed.
    func setDuration(_ entry: DurationEntry, for ref: RowRef) {
        guard let row = current(ref), let step = step(ref.key.stepId), !tracksReps(step) else { return }
        edit(ref.key, row: row) { $0.duration = entry }
    }

    /// A logged row is re-recorded at once — the writer overwrites in place,
    /// keeping its snapshots. A draft row only changes its draft.
    private func edit(_ key: RowKey, row: SetRow, _ change: (inout Draft) -> Void) {
        // A revoked or finished workout takes no edits — not even a draft,
        // which lives outside the store and so no domain check would catch.
        guard session.isActive else { return }
        var draft = drafts[key] ?? Draft(weightKg: row.weightKg, reps: row.reps, edited: false, duration: row.duration, setType: row.setType)
        change(&draft)
        draft.edited = true
        switch row.state {
        case .draft:
            drafts[key] = draft
            rebuild()
        case .done:
            guard let step = step(key.stepId) else { return }
            if !tracksReps(step) {
                // Re-recorded only once the edit is a valid duration; until
                // then the record keeps its value and the row shows why.
                if session.completeTimedSet(at: key.setIndex, of: step, durationSeconds: draft.duration.totalSeconds) != nil {
                    drafts[key] = nil
                    saveAndRebuild(select: key)
                } else {
                    drafts[key] = draft
                    rebuild()
                }
                return
            }
            session.completeSet(at: key.setIndex, of: step, reps: reps(draft.reps, step: step), weightKg: weight(draft.weightKg, step: step))
            saveAndRebuild(select: key)
        case .skipped:
            drafts[key] = draft
            rebuild()
        }
    }

    func complete(_ ref: RowRef) {
        let key = ref.key
        guard let step = step(key.stepId), let row = current(ref) else { return }
        // A set completed for the first time starts a rest; re-recording a
        // done set does not. Read before writing, since the write makes it done.
        let firstCompletion = row.state != .done
        // A timed set is completed only with its duration: the duration-free
        // path is not reachable from this screen.
        let recorded = tracksReps(step)
            ? session.completeSet(at: key.setIndex, of: step, reps: reps(row.reps, step: step), weightKg: weight(row.weightKg, step: step),
                                  setType: loggedSetType(row, step: step))
            : session.completeTimedSet(at: key.setIndex, of: step, durationSeconds: row.duration.totalSeconds)
        guard let recorded else { return }
        heldRest = nil
        let round = supersetRound(of: key)
        if firstCompletion { stampSuperset(recorded, round: round) }
        drafts[key] = nil
        if let round {
            // A superset: no rest until its round is processed.
            saveAndRebuild(select: nil)
            if firstCompletion { restIfRoundEnded(round) }
            selected = recommendedNextRow() ?? selected
            return
        }
        // Mid-group no rest: an open drop below still belongs to this set.
        if firstCompletion, !openDropFollows(key) { startRest(after: step) }
        // Untouched values below now default from this set: `rebuild`
        // recomputes every value the user did not set.
        saveAndRebuild(select: nextOpenRow(after: key))
    }

    /// Whether row `key` takes reps in reserve: a done set of a rep-counted
    /// exercise. Draft, skipped and timed rows never show the picker.
    func acceptsRepsInReserve(_ key: RowKey) -> Bool {
        guard let row = row(key), let step = step(key.stepId) else { return false }
        return row.state == .done && tracksReps(step)
    }

    /// Sets or clears (`nil`) the reps in reserve of done row `key`. Written
    /// at once through the domain, which keeps every other value; a refused
    /// write leaves the row showing what is stored.
    func setRepsInReserve(_ value: Int?, for ref: RowRef) {
        let key = ref.key
        guard current(ref) != nil, acceptsRepsInReserve(key), let step = step(key.stepId),
              session.recordRepsInReserve(value, at: key.setIndex, of: step) != nil else { return }
        try? context.save()
        rebuild()
    }

    // MARK: Set type

    /// Whether row `key` offers a kind: an open or done set of a
    /// rep-counted exercise. A timed row has no kind, and a skipped set
    /// keeps the kind it was logged with.
    func acceptsSetType(_ key: RowKey) -> Bool {
        guard let row = row(key), let step = step(key.stepId) else { return false }
        // A drop stays one, and a set with drops stays working: changing
        // either would hand the drops to another set.
        let next = self.row(RowKey(stepId: key.stepId, setIndex: key.setIndex + 1))
        guard row.setType != .drop, next?.setType != .drop else { return false }
        return tracksReps(step) && row.state != .skipped
    }

    /// Makes the row the action was made for a warm-up or a working set.
    /// `identity` and `key` are what the row was when the action was made;
    /// unless that same row is still at `key`, nothing happens. An open row
    /// only changes its draft — no `StepResult` is created and the row is not
    /// logged; a done set is rewritten through the domain, which keeps its
    /// weight, reps and RIR.
    func setSetType(_ setType: WorkoutSetType, for identity: RowIdentity, at key: RowKey) {
        guard session.isActive, acceptsSetType(key), let row = row(key), row.identity == identity,
              let step = step(key.stepId) else { return }
        switch identity {
        case let .result(resultId):
            guard row.setType != setType,
                  session.recordSetType(setType, resultId: resultId, at: key.setIndex, of: step) != nil else { return }
            try? context.save()
            rebuild()
        case .draft:
            guard var draft = drafts[key], draft.setType != setType else { return }
            draft.setType = setType
            drafts[key] = draft
            rebuild()
        }
    }

    /// The kind to log an open row with: its draft's, stated explicitly so
    /// "working" is written as chosen. A logged row (re-recorded) passes nil,
    /// which keeps the kind it has; a timed row has none.
    private func loggedSetType(_ row: SetRow, step: Step) -> WorkoutSetType? {
        guard row.state == .draft, tracksReps(step) else { return nil }
        return drafts[row.key]?.setType ?? .working
    }

    func skip(_ ref: RowRef) {
        let key = ref.key
        guard let row = current(ref), let step = step(key.stepId),
              let skipped = session.skipSet(at: key.setIndex, of: step, setType: loggedSetType(row, step: step))
        else { return }
        heldRest = nil
        if let round = supersetRound(of: key) {
            // A skipped set is processed: its round may end, resting only when
            // something in it was done.
            if row.state == .draft { stampSuperset(skipped, round: round) }
            drafts[key] = nil
            saveAndRebuild(select: nil)
            if row.state == .draft { restIfRoundEnded(round) }
            selected = recommendedNextRow() ?? selected
            return
        }
        // Skipping a group's last open drop ends the group: its rest starts
        // now if a set of it was done — the done set held it back.
        if row.setType == .drop, row.state == .draft, !openDropFollows(key), groupHasDoneSet(endingAt: key) {
            startRest(after: step)
        }
        drafts[key] = nil
        saveAndRebuild(select: nextOpenRow(after: key))
    }

    // MARK: Rest

    private func startRest(after step: Step) {
        restTimers.start(sessionId: id, ownerAccountID: session.session.ownerAccountID,
                         grant: session.scopeGrant, seconds: step.restSeconds, exerciseTitle: step.title)
    }

    private func openDropFollows(_ key: RowKey) -> Bool {
        let next = row(RowKey(stepId: key.stepId, setIndex: key.setIndex + 1))
        return next?.setType == .drop && next?.state == .draft
    }

    /// Whether the group the row at `key` ends — its working set and drops,
    /// read upward from `key` — holds a done set.
    private func groupHasDoneSet(endingAt key: RowKey) -> Bool {
        guard let card = cards.first(where: { $0.id == key.stepId }) else { return false }
        for row in card.rows.reversed() where row.key.setIndex <= key.setIndex {
            if row.state == .done { return true }
            if row.setType != .drop { return false }
        }
        return false
    }

    /// This workout's running rest, if any.
    var activeRest: RestTimerStore.Rest? { restTimers.activeRest(for: id) }

    /// +15 / −15 for the rest the bar showed (`token`). A closed or revoked
    /// screen changes nothing.
    func adjustRest(by seconds: Int, token: UUID) {
        guard session.isActive else { return }
        restTimers.adjust(by: seconds, sessionId: id, token: token)
    }

    /// 休憩終了 for the rest the bar showed.
    func finishRest(token: UUID) {
        guard session.isActive else { return }
        restTimers.finish(sessionId: id, token: token)
    }

    /// Back in the foreground: a rest that ran out meanwhile ends now.
    func appDidBecomeActive() {
        guard session.isActive else { return }
        restTimers.revalidate(scope: session.session.ownerAccountID.map(WorkoutDataScope.account) ?? .guest)
    }

    // MARK: Finish / discard

    /// Ends the workout. Saved → a completion summary to show; nothing
    /// performed → discarded by the domain.
    /// `endedAt` is the confirmed end of a workout left running (see
    /// `endTimePolicy`); nil ends it now.
    func finish(now: Date = Date(), endedAt: Date? = nil) {
        heldRest = nil
        // A revoked workout is left exactly as it is, drafts included.
        guard session.isAuthorized else { return }
        let outcome = session.finish(now: now, endedAt: endedAt)
        finishOutcome = outcome
        if outcome != .notActive {
            draftStore.clear(id)
            restTimers.endRest(of: id)
        }
        guard outcome == .saved else { try? context.save(); return }
        completion = WorkoutCompletionSummary.make(
            sessionId: session.session.id,
            duration: TimeInterval(session.session.totalSeconds),
            results: session.steps.flatMap { session.results(for: $0) },
            steps: session.steps,
            bodyWeightKg: WorkoutCalorieEstimator.bodyWeightKg(for: session.session, modelContext: context)
        )
        try? context.save()
        NotificationCenter.default.post(name: .workoutRecordFinished, object: nil)
    }

    /// The end-time choice to offer before finishing, or nil when the
    /// workout has not run long enough to ask.
    func endTimePolicy(now: Date = Date()) -> WorkoutEndTimePolicy? {
        guard session.isActive, session.wouldSaveOnFinish else { return nil }
        let policy = WorkoutEndTimePolicy(
            startedAt: session.session.startedAt,
            lastActivityAt: WorkoutActivityLog.lastSet(of: session.session.id),
            now: now
        )
        return policy.needsConfirmation ? policy : nil
    }

    func discard() {
        heldRest = nil
        guard session.isAuthorized else { return }
        if session.discard() {
            finishOutcome = .discarded
            draftStore.clear(id)
            restTimers.endRest(of: id)
        }
        try? context.save()
    }

    // MARK: Rows

    /// Done timed sets edited to a duration that could not be saved. Valid
    /// edits of a done set are written at once, like weight and reps, so
    /// these are the only edits finishing would drop — the record keeps its
    /// old value. Finish asks before dropping them.
    var unsavedDurationEdits: [RowKey] {
        cards.flatMap(\.rows).filter { $0.state == .done && drafts[$0.key] != nil }.map(\.key)
    }

    func row(_ key: RowKey) -> SetRow? {
        cards.first { $0.id == key.stepId }?.rows.first { $0.key == key }
    }

    /// The row `ref` was made for, if it is still that row at that key.
    /// Never another row in its place.
    private func current(_ ref: RowRef) -> SetRow? {
        guard let row = row(ref.key), row.identity == ref.identity else { return nil }
        return row
    }

    private func rebuild() {
        cards = session.steps.map { step in
            let results = Dictionary(session.results(for: step).map { ($0.setIndex, $0) }, uniquingKeysWith: { first, _ in first })
            let tracks = tracksReps(step)
            // Each row's kind: a logged set's own, an open row's draft's. A
            // timed row has none, so it numbers and fills as it always did.
            let types: [WorkoutSetType] = (0..<step.sets).map { index in
                guard tracks else { return .working }
                return results[index]?.setType ?? drafts[RowKey(stepId: step.id, setIndex: index)]?.setType ?? .working
            }
            let labels = SetTypeNumbering.labels(types.enumerated().map { (setIndex: $0.offset, setType: $0.element) })
            var workingSetsAbove = 0
            // Built in order, so a drop can start from the row above it.
            var builtRows: [SetRow] = []
            @MainActor func makeRow(_ index: Int) -> SetRow {
                let key = RowKey(stepId: step.id, setIndex: index)
                let setType = types[index]
                let label = labels[index] ?? .working(index + 1)
                let workingOrdinal = workingSetsAbove
                if setType == .working { workingSetsAbove += 1 }
                if let result = results[index] {
                    // An edited skip keeps its typed values until ✓.
                    if !result.done, let draft = drafts[key] {
                        return SetRow(key: key, state: .skipped, identity: .result(result.id), setType: setType, label: label,
                                      weightKg: draft.weightKg, reps: draft.reps, duration: draft.duration)
                    }
                    // A done timed row shows an edit that could not be saved
                    // yet over the recorded value.
                    let duration = result.done
                        ? drafts[key].map(\.duration) ?? DurationEntry(totalSeconds: result.actualDurationSeconds)
                        : DurationEntry()
                    return SetRow(key: key, state: result.done ? .done : .skipped, identity: .result(result.id),
                                  setType: setType, label: label,
                                  weightKg: result.weightKg, reps: result.actualReps ?? step.repsTarget, duration: duration,
                                  repsInReserve: result.done ? result.repsInReserve : nil)
                }
                // Values the user did not set are defaults, recomputed for
                // the row as it is now — its kind, its working position, the
                // sets logged above — so a warm-up never shows a working
                // set's values and a working row follows the set it matches.
                var draft = drafts[key] ?? Draft(weightKg: nil, reps: step.repsTarget, edited: false)
                if setType == .drop, let above = builtRows.last {
                    // A drop starts from the set above it; the user lowers it.
                    if !draft.weightEdited { draft.weightKg = above.weightKg }
                    if !draft.repsEdited { draft.reps = above.reps }
                } else if setType == .working, let carried = draft.carried {
                    if !draft.weightEdited { draft.weightKg = carried.weightKg }
                    if !draft.repsEdited { draft.reps = carried.reps }
                } else if !draft.weightEdited || !draft.repsEdited {
                    let entry = session.initialEntry(forSetAt: index, of: step, setType: setType, workingOrdinal: workingOrdinal) {
                        self.previousPerformance(for: step)
                    }
                    if !draft.weightEdited { draft.weightKg = entry.weightKg }
                    if !draft.repsEdited { draft.reps = entry.reps }
                }
                if drafts[key] != draft { drafts[key] = draft }
                return SetRow(key: key, state: .draft, identity: .draft(draft.rowId), setType: setType, label: label,
                              weightKg: draft.weightKg, reps: draft.reps, duration: draft.duration)
            }
            for index in 0..<step.sets { builtRows.append(makeRow(index)) }
            let rows = builtRows
            return ExerciseCard(
                id: step.id,
                title: step.title,
                acceptsWeight: acceptsWeight(step),
                tracksReps: tracksReps(step),
                previousText: previousText(for: step),
                rows: rows,
                canRemove: session.canRemoveExercise(step),
                canAddSet: Step.clampSets(step.sets + 1) > step.sets,
                restSeconds: step.restSeconds,
                guideExerciseId: step.hasResolvableGuide ? step.typedExerciseId : nil
            )
        }
        applySupersetBadges()
    }

    private func saveAndRebuild(select key: RowKey?) {
        try? context.save()
        rebuild()
        selected = key.flatMap { row($0) != nil ? $0 : nil } ?? firstOpenRow()
    }

    private func firstOpenRow() -> RowKey? {
        cards.lazy.flatMap(\.rows).first { $0.state == .draft }?.key
    }

    private func nextOpenRow(after key: RowKey) -> RowKey? {
        cards.first { $0.id == key.stepId }?.rows.first { $0.key.setIndex > key.setIndex && $0.state == .draft }?.key
            ?? firstOpenRow()
    }

    private func step(_ id: UUID) -> Step? { session.steps.first { $0.id == id } }

    /// Fetched once per exercise for this screen: history does not change
    /// while the workout runs, and defaults are recomputed on every rebuild.
    private func previousPerformance(for step: Step) -> PreviousPerformance? {
        if let cached = previousByStep[step.id] { return cached }
        let previous = session.previousPerformance(for: step)
        previousByStep[step.id] = previous
        return previous
    }

    private func previousText(for step: Step) -> String? {
        if let cached = previousTextByStep[step.id] { return cached }
        let text = tracksReps(step)
            ? session.previousPerformance(for: step).map { previous in
                [ProgressionPresentation.previousText(previous), ProgressionPresentation.previousRIRText(previous)]
                    .compactMap { $0 }.joined(separator: " · ")
            }
            : session.lastTimedPerformance(for: step).map(ProgressionPresentation.previousText)
        previousTextByStep[step.id] = text
        return text
    }

    /// Same rule as the Runner: timed or cardio movements take no load;
    /// custom / unknown exercises do.
    private func acceptsWeight(_ step: Step) -> Bool {
        guard let id = step.exerciseId, let exercise = ExerciseLibrary.exercise(for: ExerciseID(rawValue: id)) else { return true }
        return !exercise.isDurationBased && exercise.movementPattern != .cardio
    }

    private func weight(_ kg: Double?, step: Step) -> Double? {
        acceptsWeight(step) ? kg : nil
    }

    /// Same rule as the Runner: a timed movement records no rep count.
    private func tracksReps(_ step: Step) -> Bool {
        WorkoutSetSemantics.countsReps(exerciseId: step.exerciseId)
    }

    private func reps(_ value: Int, step: Step) -> Int? {
        tracksReps(step) ? value : nil
    }
}

// MARK: - Free Workout supersets (#295)

extension FreeWorkoutViewModel {
    /// One round of one superset: its working sets are each member's
    /// `round`-th working row (warm-ups and drops not counted).
    struct SupersetRound: Hashable {
        let groupId: UUID
        let round: Int
    }

    // MARK: Grouping

    func canLinkWithNext(_ stepId: UUID) -> Bool {
        guard session.isActive, let step = step(stepId) else { return false }
        return SupersetEditing.canLinkWithNext(step, in: session.steps)
    }

    func linkWithNext(_ stepId: UUID) {
        guard let step = step(stepId), session.linkWithNext(step) else { return }
        saveAndRebuild(select: selected)
    }

    func ungroup(_ stepId: UUID) {
        guard let step = step(stepId), session.ungroup(step) else { return }
        saveAndRebuild(select: selected)
    }

    func moveBlock(of stepId: UUID, by offset: Int) {
        guard let step = step(stepId), session.moveBlock(of: step, by: offset) else { return }
        saveAndRebuild(select: selected)
    }

    // MARK: Plan

    /// The supersets as they are now, over each exercise's working rows; nil
    /// when there is none. A whole warm-up exercise is never grouped.
    var supersetPlan: SupersetPlan? {
        guard let routineId = session.steps.first?.routineId else { return nil }
        let items = session.steps.map { step in
            SupersetPlan.Item(stepId: step.id, routineId: step.routineId, order: step.order,
                              sets: workingRows(step.id).count, restSeconds: step.restSeconds,
                              groupId: step.supersetGroupId, isWarmup: step.isWarmup)
        }
        let plan = SupersetPlan(routineId: routineId, items: items)
        return plan.blocks.contains { if case .superset = $0 { return true } else { return false } } ? plan : nil
    }

    private func group(_ id: UUID, in plan: SupersetPlan) -> SupersetPlan.Group? {
        for case let .superset(group) in plan.blocks where group.id == id { return group }
        return nil
    }

    private func workingRows(_ stepId: UUID) -> [SetRow] {
        cards.first { $0.id == stepId }?.rows.filter { $0.setType == .working } ?? []
    }

    /// The working row and the drop rows right below it.
    private func roundRows(_ stepId: UUID, round: Int) -> [SetRow] {
        guard let card = cards.first(where: { $0.id == stepId }) else { return [] }
        let working = card.rows.filter { $0.setType == .working }
        guard working.indices.contains(round) else { return [] }
        let start = working[round].key.setIndex
        return [working[round]] + card.rows.drop { $0.key.setIndex <= start }.prefix { $0.setType == .drop }
    }

    /// The superset round row `key` belongs to: a working row's own (its place
    /// among the working rows), a drop's working set's; nil for a warm-up row
    /// or a plain exercise. Read from the rows as they are, never from a raw
    /// `setIndex`.
    func supersetRound(of key: RowKey) -> SupersetRound? {
        guard let plan = supersetPlan, let execution = plan.execution(of: key.stepId),
              let card = cards.first(where: { $0.id == key.stepId }),
              let index = card.rows.firstIndex(where: { $0.key == key }) else { return nil }
        var parent = index
        while card.rows[parent].setType == .drop, parent > 0 { parent -= 1 }
        guard card.rows[parent].setType == .working else { return nil }
        let round = card.rows[...parent].filter { $0.setType == .working }.count - 1
        return SupersetRound(groupId: execution.groupId, round: round)
    }

    /// Writes the superset the set was recorded in, once, when the set is
    /// first recorded: later regrouping never moves it. A drop takes its
    /// working set's place.
    private func stampSuperset(_ result: StepResult, round: SupersetRound?) {
        guard let plan = supersetPlan, round != nil, let execution = plan.execution(of: result.stepId) else { return }
        if let parentId = result.dropParentResultId,
           let parent = session.steps.first(where: { $0.id == result.stepId }).flatMap({ step in
               session.results(for: step).first { $0.id == parentId }
           }), parent.supersetGroupIdAtExecution != nil {
            result.supersetGroupIdAtExecution = parent.supersetGroupIdAtExecution
            result.supersetPositionAtExecution = parent.supersetPositionAtExecution
        } else {
            result.supersetGroupIdAtExecution = execution.groupId
            result.supersetPositionAtExecution = execution.position
        }
        try? context.save()
    }

    /// Every row of the round: the members' working rows of that round and
    /// their drops.
    private func rows(of round: SupersetRound, in plan: SupersetPlan) -> [SetRow] {
        guard let group = group(round.groupId, in: plan) else { return [] }
        return group.members.flatMap { roundRows($0.stepId, round: round.round) }
    }

    /// The round's rest, once: when none of its rows is open any more, one of
    /// them was done, and this round has not rested yet. An all-skipped round
    /// goes on without one.
    private func restIfRoundEnded(_ round: SupersetRound) {
        guard let plan = supersetPlan, let group = group(round.groupId, in: plan) else { return }
        let rows = rows(of: round, in: plan)
        guard !rows.isEmpty, rows.allSatisfy({ $0.state != .draft }), rows.contains(where: { $0.state == .done }),
              !isRested(round) else { return }
        markRested(round)
        // On disk before the rest starts: a process ending once the rest has
        // started never brings this round's rest back.
        draftStore.flush()
        let letter = supersetLetters(plan)[round.groupId] ?? ""
        restTimers.start(sessionId: id, ownerAccountID: session.session.ownerAccountID, grant: session.scopeGrant,
                         seconds: group.restSeconds, exerciseTitle: "スーパーセット \(letter)")
    }

    private func resultIds(of round: SupersetRound) -> [UUID] {
        guard let plan = supersetPlan else { return [] }
        return rows(of: round, in: plan).compactMap { row in
            if case let .result(id) = row.identity, row.state == .done { return id } else { return nil }
        }
    }

    private func isRested(_ round: SupersetRound) -> Bool {
        let rested = restedSets
        return resultIds(of: round).contains { rested.contains(.init(groupId: round.groupId, resultId: $0)) }
    }

    private func markRested(_ round: SupersetRound) {
        restedSets.formUnion(resultIds(of: round).map { .init(groupId: round.groupId, resultId: $0) })
    }

    /// A drop reopens its set's round: the round may rest again once it ends.
    private func unmarkRested(_ round: SupersetRound) {
        guard let plan = supersetPlan else { return }
        let ids = Set(rows(of: round, in: plan).compactMap { row -> UUID? in
            if case let .result(id) = row.identity { return id } else { return nil }
        })
        restedSets = restedSets.filter { !($0.groupId == round.groupId && ids.contains($0.resultId)) }
    }

    private func markEndedRoundsRested() {
        guard session.isActive, let plan = supersetPlan else { return }
        for case let .superset(group) in plan.blocks {
            for index in 0..<group.rounds {
                let round = SupersetRound(groupId: group.id, round: index)
                let rows = rows(of: round, in: plan)
                if !rows.isEmpty, rows.allSatisfy({ $0.state != .draft }), rows.contains(where: { $0.state == .done }) {
                    markRested(round)
                }
            }
        }
    }

    private func supersetLetters(_ plan: SupersetPlan) -> [UUID: String] {
        var letters: [UUID: String] = [:]
        for case let .superset(group) in plan.blocks where letters[group.id] == nil {
            letters[group.id] = letters.count < 26 ? String(UnicodeScalar(65 + letters.count)!) : "\(letters.count + 1)"
        }
        return letters
    }

    /// The suggested next open row: in each superset round by round, member
    /// by member (a working set's open drops first); elsewhere the first open
    /// row. Only a suggestion: any row can be recorded in any order.
    func recommendedNextRow() -> RowKey? {
        guard let plan = supersetPlan else { return nil }
        for block in plan.blocks {
            switch block {
            case let .single(item):
                if let open = cards.first(where: { $0.id == item.stepId })?.rows.first(where: { $0.state == .draft }) {
                    return open.key
                }
            case let .superset(group):
                for round in 0..<group.rounds {
                    for member in group.members {
                        if let open = roundRows(member.stepId, round: round).first(where: { $0.state == .draft }) {
                            return open.key
                        }
                    }
                }
                // Warm-up rows of members are outside the rounds.
                for member in group.members {
                    if let open = cards.first(where: { $0.id == member.stepId })?.rows.first(where: { $0.state == .draft }) {
                        return open.key
                    }
                }
            }
        }
        return nil
    }

    /// Fills each card's superset badge from the rows just built.
    func applySupersetBadges() {
        guard let plan = supersetPlan else { return }
        let letters = supersetLetters(plan)
        let next = recommendedNextRow()
        for case let .superset(group) in plan.blocks {
            guard let letter = letters[group.id] else { continue }
            let current = (0..<group.rounds).first { round in
                rows(of: SupersetRound(groupId: group.id, round: round), in: plan).contains { $0.state == .draft }
            }
            var nextText: String?
            if let next, let position = group.members.firstIndex(where: { $0.stepId == next.stepId }),
               let round = supersetRound(of: next)?.round {
                nextText = "\(letter)\(position + 1) ・ \(round + 1)セット目"
            }
            for (position, member) in group.members.enumerated() {
                guard let index = cards.firstIndex(where: { $0.id == member.stepId }) else { continue }
                cards[index].superset = SupersetBadge(
                    letter: letter, number: position + 1, isFirst: position == 0,
                    isLast: position == group.members.count - 1,
                    currentRound: current.map { $0 + 1 }, rounds: group.rounds,
                    restSeconds: group.restSeconds, nextText: nextText)
            }
        }
    }
}
