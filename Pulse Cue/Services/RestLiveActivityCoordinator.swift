//
//  RestLiveActivityCoordinator.swift
//  Pulse Cue
//
//  Mirrors the one rest the app shows onto a Live Activity (#281).
//
//  The rest timers stay the source of truth: the Runner's rest and the Free
//  Workout's `RestTimerStore`. This only reads them, decides which rest is
//  shown (the Runner's first, as on Home), and starts, updates or ends the
//  Activity to match. It never changes a timer, a notification or a saved
//  state, and nothing a workout does waits on it.
//
//  - The countdown is the system's (`Text(timerInterval:)` in the widget):
//    updates go out only when the rest itself changes — a new deadline, a new
//    rest, an end — never per second.
//  - One Activity is one rest (`RestActivityAttributes.restId`). A new rest
//    is a new Activity; operations on an Activity are queued per Activity, so
//    a late answer for an old one can neither reorder its own updates nor
//    touch the new one.
//  - An Activity is bound to its rest durably (`RestActivityBinding`): written
//    once the Activity exists, cleared the moment it stops being the one
//    shown — a new rest, an end, any scope change, or a Free Workout snapshot
//    that may be older than the store. A process start keeps no Activity on
//    trust: once the scope is known and the timers have restored their own
//    saved rest, it adopts at most the one Activity that is still active, is
//    the only one naming that rest, shows its deadline, and is the bound
//    presentation — under an owner this launch verified. Every other
//    Activity is ended. Nothing about a rest is ever read back from an
//    Activity; the timers' saved state stays the source of truth.
//  - The Activity's buttons (`RestActivityIntents.swift`) come back through
//    `perform(_:on:)`: refused unless they name the Activity shown now, under
//    the scope generation it was requested in, for the rest shown now; then
//    the rest is changed through its own timer, exactly as the app's buttons
//    do, and the Activity follows from that change.
//

import ActivityKit
import Combine
import Foundation
import OSLog
import UIKit

/// A rest as the Live Activity shows it, read from a timer.
nonisolated struct RestActivitySnapshot: Equatable {
    var kind: RestActivityAttributes.Kind
    var sessionId: UUID
    var restId: UUID
    var startedAt: Date
    var deadline: Date
    var exerciseTitle: String

    func attributes(presentationId: UUID) -> RestActivityAttributes {
        RestActivityAttributes(kind: kind, sessionId: sessionId, restId: restId, presentationId: presentationId)
    }

    func names(_ target: RestActivityTarget) -> Bool {
        kind == target.kind && sessionId == target.sessionId && restId == target.restId
    }

    var state: RestActivityAttributes.ContentState {
        // The ring needs start ≤ end; a deadline moved before the start by −15
        // still shows as a full ring running down to it.
        RestActivityAttributes.ContentState(startedAt: min(startedAt, deadline), deadline: deadline,
                                            exerciseTitle: exerciseTitle, isEnded: false)
    }
}

nonisolated enum RestActivityDismissal: Equatable {
    case immediate
    case after(Date)
}

/// A rest Activity the system holds for this app, as found at a process start.
nonisolated struct ExistingRestActivity {
    var id: String
    var attributes: RestActivityAttributes
    /// The deadline its content shows now.
    var deadline: Date
    /// Neither ended, dismissed nor stale.
    var isActive: Bool
}

/// The Activity the app last showed, kept across a relaunch so a process
/// start can tell the current presentation from an earlier one that names
/// the same rest. Ids only: no owner, account, title or time.
nonisolated struct RestActivityBinding: Codable, Equatable {
    static let currentVersion = 1
    var version = Self.currentVersion
    var activityId: String
    var presentationId: UUID
    var kind: RestActivityAttributes.Kind
    var sessionId: UUID
    var restId: UUID
}

@MainActor
protocol RestActivityBindingStoring: AnyObject {
    /// Nil when there is none, or it is of another version or unreadable.
    func load() -> RestActivityBinding?
    func save(_ binding: RestActivityBinding)
    func clear()
}

/// The production store: one UserDefaults key, written synchronously by the
/// coordinator. Its absence never allows anything; only its presence, naming
/// the Activity exactly, does.
@MainActor
final class UserDefaultsRestActivityBindings: RestActivityBindingStoring {
    static let key = "liveActivity.rest.binding"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> RestActivityBinding? {
        guard let data = defaults.data(forKey: Self.key),
              let binding = try? JSONDecoder().decode(RestActivityBinding.self, from: data),
              binding.version == RestActivityBinding.currentVersion else { return nil }
        return binding
    }

    func save(_ binding: RestActivityBinding) {
        guard let data = try? JSONEncoder().encode(binding) else {
            defaults.removeObject(forKey: Self.key)
            return
        }
        defaults.set(data, forKey: Self.key)
    }

    func clear() {
        defaults.removeObject(forKey: Self.key)
    }
}

/// Kept for this process only (tests, and any coordinator but the app's).
@MainActor
final class InMemoryRestActivityBindings: RestActivityBindingStoring {
    var binding: RestActivityBinding?
    func load() -> RestActivityBinding? { binding }
    func save(_ binding: RestActivityBinding) { self.binding = binding }
    func clear() { binding = nil }
}

/// The part that talks to ActivityKit, replaced in tests.
@MainActor
protocol RestActivityControlling: AnyObject {
    var areActivitiesEnabled: Bool { get }
    /// The rest Activities the system holds for this app.
    func existingActivities() -> [ExistingRestActivity]
    /// The id of the new Activity.
    func request(attributes: RestActivityAttributes, state: RestActivityAttributes.ContentState,
                 staleDate: Date?) throws -> String
    func update(id: String, state: RestActivityAttributes.ContentState, staleDate: Date?) async
    func end(id: String, state: RestActivityAttributes.ContentState?, dismissal: RestActivityDismissal) async
}

@MainActor
final class ActivityKitRestActivities: RestActivityControlling {
    var areActivitiesEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func existingActivities() -> [ExistingRestActivity] {
        Activity<RestActivityAttributes>.activities.map {
            ExistingRestActivity(id: $0.id, attributes: $0.attributes, deadline: $0.content.state.deadline,
                                 isActive: $0.activityState == .active)
        }
    }

    func request(attributes: RestActivityAttributes, state: RestActivityAttributes.ContentState,
                 staleDate: Date?) throws -> String {
        try Activity.request(attributes: attributes, content: ActivityContent(state: state, staleDate: staleDate),
                             pushType: nil).id
    }

    func update(id: String, state: RestActivityAttributes.ContentState, staleDate: Date?) async {
        guard let activity = activity(id) else { return }
        await activity.update(ActivityContent(state: state, staleDate: staleDate))
    }

    func end(id: String, state: RestActivityAttributes.ContentState?, dismissal: RestActivityDismissal) async {
        guard let activity = activity(id) else { return }
        let policy: ActivityUIDismissalPolicy
        switch dismissal {
        case .immediate: policy = .immediate
        case .after(let date): policy = .after(date)
        }
        await activity.end(state.map { ActivityContent(state: $0, staleDate: nil) }, dismissalPolicy: policy)
    }

    private func activity(_ id: String) -> Activity<RestActivityAttributes>? {
        Activity<RestActivityAttributes>.activities.first { $0.id == id }
    }
}

@MainActor
final class RestLiveActivityCoordinator {
    static let shared = RestLiveActivityCoordinator(bindings: UserDefaultsRestActivityBindings())

    /// How long an Activity whose rest ran out stays up, showing it ended.
    static let endedDisplayDuration: TimeInterval = 30
    /// A rest that goes away this close to its deadline (or after it) ran out
    /// on its own; earlier, someone ended it.
    static let naturalEndTolerance: TimeInterval = 1
    /// Requests per rest: the first, plus one retry on a return to the foreground.
    static let maxRequestAttempts = 2
    /// How far an Activity's deadline may be from the saved rest's and still
    /// be showing it: well under one ±15.
    static let deadlineMatchTolerance: TimeInterval = 1
    /// How long a process start leaves the previous Activities up while the
    /// scope is still unknown, before ending them rather than keep showing a
    /// rest nobody has vouched for. Not a limit on the scope: it may still
    /// resolve later, and the rest then gets a new Activity.
    static let unverifiedLeftoverGrace: TimeInterval = 20

    typealias Scheduler = (TimeInterval, @escaping @MainActor () -> Void) -> Void

    private struct Shown {
        let id: String
        let presentationId: UUID
        /// The scope generation it was requested in: any scope change after
        /// that (A → B → A included) replaces it.
        let scopeGeneration: Int
        var snapshot: RestActivitySnapshot
    }

    /// Changes one kind's rest through its own timer; false if that timer
    /// refused it (not its rest, over, not authorized).
    typealias Control = (RestActivityCommand, _ sessionId: UUID, _ restId: UUID) -> Bool

    private let activities: any RestActivityControlling
    private let bindings: any RestActivityBindingStoring
    private let schedule: Scheduler
    private let now: () -> Date
    private var runnerRest: () -> RestActivitySnapshot? = { nil }
    private var freeWorkoutRest: () -> RestActivitySnapshot? = { nil }
    private var isScopeResolved: () -> Bool = { false }
    private var scopeGeneration: () -> Int = { 0 }
    private var isOwnerVerified: () -> Bool = { false }
    private var runnerControl: Control = { _, _, _ in false }
    private var freeWorkoutControl: Control = { _, _, _ in false }
    /// Activities with an end queued: updates still waiting behind it are
    /// dropped rather than sent to an Activity that is going away.
    private var ending: Set<String> = []
    private var shown: Shown?
    /// A rest whose request failed is asked for again only after a return to
    /// the foreground (a start from the background fails), and only once.
    /// An Activity the person or the system ended is not this: it stays
    /// `shown` and is never requested again for the same rest.
    private var failedRequest: (restId: UUID, attempts: Int, isRetryAllowed: Bool)?
    /// The last operation queued for each Activity: the next one waits for it.
    private var queues: [String: Task<Void, Never>] = [:]
    private var tickets: [String: Int] = [:]
    private var operationCount = 0
    private var observers: [AnyCancellable] = []
    private var isStarted = false
    /// Whether the Activities a previous process left have been dealt with:
    /// the one still bound adopted, the rest ended. Nothing is requested and
    /// no button is taken before.
    private(set) var isReconciled = false
    /// Leftovers ended while the scope was still unknown.
    private var endedLeftovers: Set<String> = []
    private var readinessWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    init(activities: (any RestActivityControlling)? = nil,
         bindings: (any RestActivityBindingStoring)? = nil,
         now: @escaping () -> Date = Date.init,
         schedule: Scheduler? = nil) {
        self.activities = activities ?? ActivityKitRestActivities()
        self.bindings = bindings ?? InMemoryRestActivityBindings()
        self.now = now
        self.schedule = schedule ?? { delay, work in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                work()
            }
        }
    }

    /// Connects the app's two rest timers. Reconciles what a previous process
    /// left once the scope is known, then shows the current rest. Once per
    /// process. `isOwnerVerified` has no default on purpose: a button pressed
    /// outside the app is taken only under an owner this launch confirmed.
    func start(runner: RunnerViewModel, freeWorkout: RestTimerStore, scope: WorkoutScopeAuthority,
               isOwnerVerified: @escaping () -> Bool,
               lifecycle: NotificationCenter = .default) {
        guard !isStarted else { return }
        let runnerRest = { [weak runner, weak scope] () -> RestActivitySnapshot? in
            guard let scope else { return nil }
            return runner?.liveActivityRest(visibleIn: scope.scope)
        }
        let freeRest = { [weak freeWorkout] in freeWorkout?.currentRest().map(Self.snapshot(of:)) }
        start(runnerRest: runnerRest, freeWorkoutRest: freeRest,
              isScopeResolved: { [weak scope] in scope.map { $0.scope != .undetermined } ?? false },
              scopeGeneration: { [weak scope] in scope?.generation ?? -1 },
              isOwnerVerified: isOwnerVerified,
              runnerControl: { [weak runner] command, sessionId, restId in
                  runner?.performLiveActivityCommand(command, sessionId: sessionId, restId: restId) ?? false
              },
              freeWorkoutControl: { [weak freeWorkout] command, sessionId, restId in
                  guard let freeWorkout else { return false }
                  switch command {
                  case .adjust(let seconds): return freeWorkout.adjust(by: seconds, sessionId: sessionId, token: restId)
                  case .end: return freeWorkout.finish(sessionId: sessionId, token: restId)
                  }
              })
        // Read after the change lands (objectWillChange fires before it).
        observers = [
            runner.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() },
            freeWorkout.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() },
            lifecycle.publisher(for: UIApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.didBecomeActive() } },
        ]
        scope.addObserver { [weak self] _ in self?.refresh() }
    }

    /// The same, with the rests as plain readers (tests).
    func start(runnerRest: @escaping () -> RestActivitySnapshot?,
               freeWorkoutRest: @escaping () -> RestActivitySnapshot?,
               isScopeResolved: @escaping () -> Bool,
               scopeGeneration: @escaping () -> Int = { 0 },
               isOwnerVerified: @escaping () -> Bool = { true },
               runnerControl: @escaping Control = { _, _, _ in false },
               freeWorkoutControl: @escaping Control = { _, _, _ in false }) {
        guard !isStarted else { return }
        isStarted = true
        self.runnerRest = runnerRest
        self.freeWorkoutRest = freeWorkoutRest
        self.isScopeResolved = isScopeResolved
        self.scopeGeneration = scopeGeneration
        self.isOwnerVerified = isOwnerVerified
        self.runnerControl = runnerControl
        self.freeWorkoutControl = freeWorkoutControl
        schedule(Self.unverifiedLeftoverGrace) { [weak self] in self?.endLeftoversIfStillUnreconciled() }
        refresh()
    }

    /// Waits, up to `timeout`, for the process start to be reconciled. False
    /// when it is not by then; the reconciliation itself carries on. A caller
    /// that got false must not act later on its own.
    func waitUntilReconciled(timeout: TimeInterval) async -> Bool {
        if isReconciled { return true }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            readinessWaiters[id] = continuation
            schedule(timeout) { [weak self] in
                self?.readinessWaiters.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    /// The bound presentation of `kind` may no longer match what is saved
    /// (a Free Workout snapshot that could not be replaced or removed): it
    /// is never adopted by a later process. The Activity shown now keeps
    /// working in this one.
    func revokeBinding(of kind: RestActivityAttributes.Kind) {
        if bindings.load()?.kind == kind { bindings.clear() }
    }

    /// Once the scope is known and the timers have restored their saved rest:
    /// adopts the one Activity still bound to that rest, if every check holds,
    /// and ends every other.
    private func reconcileIfPossible() {
        guard !isReconciled, isScopeResolved() else { return }
        let wanted = live(runnerRest()) ?? live(freeWorkoutRest())
        let existing = activities.existingActivities().filter { !endedLeftovers.contains($0.id) }
        var adopted: ExistingRestActivity?
        if let wanted, isOwnerVerified(), let binding = bindings.load(),
           binding.kind == wanted.kind, binding.sessionId == wanted.sessionId, binding.restId == wanted.restId {
            let candidates = existing.filter { $0.isActive && wanted.names(RestActivityTarget($0.attributes)) }
            if candidates.count == 1, let candidate = candidates.first,
               candidate.id == binding.activityId,
               candidate.attributes.presentationId == binding.presentationId,
               abs(candidate.deadline.timeIntervalSince(wanted.deadline)) < Self.deadlineMatchTolerance {
                adopted = candidate
            }
        }
        if let adopted, let wanted {
            shown = Shown(id: adopted.id, presentationId: adopted.attributes.presentationId,
                          scopeGeneration: scopeGeneration(), snapshot: wanted)
        } else {
            bindings.clear()
        }
        for activity in existing where activity.id != adopted?.id {
            ending.insert(activity.id)
            enqueue(activity.id) { [activities] in
                await activities.end(id: activity.id, state: nil, dismissal: .immediate)
            }
        }
        isReconciled = true
        let waiters = readinessWaiters
        readinessWaiters = [:]
        for waiter in waiters.values { waiter.resume(returning: true) }
    }

    /// The scope is still unknown well after the start: what the previous
    /// process left is ended rather than shown on the Lock Screen for a rest
    /// nobody can vouch for.
    private func endLeftoversIfStillUnreconciled() {
        guard isStarted, !isReconciled else { return }
        for activity in activities.existingActivities() where !endedLeftovers.contains(activity.id) {
            endedLeftovers.insert(activity.id)
            ending.insert(activity.id)
            enqueue(activity.id) { [activities] in
                await activities.end(id: activity.id, state: nil, dismissal: .immediate)
            }
        }
    }

    /// Back in the foreground: a start that failed may be tried once more.
    func didBecomeActive() {
        if let failed = failedRequest, failed.attempts < Self.maxRequestAttempts {
            failedRequest?.isRetryAllowed = true
        }
        refresh()
    }

    /// A button on an Activity. Applied only when every check holds at this
    /// moment — the scope is known and has not changed since the Activity was
    /// requested, the button names the Activity shown now and the rest shown
    /// now, and that rest's own timer accepts it (its session, its token or
    /// identity, its grant, before its deadline). Anything else is dropped
    /// without touching any rest or Activity: a stale button never ends the
    /// current one. Not started or not yet reconciled, or under an owner this
    /// launch has not confirmed (the offline fallback): refused.
    @discardableResult
    func perform(_ command: RestActivityCommand, on target: RestActivityTarget) -> Bool {
        guard isStarted, isScopeResolved(), isOwnerVerified() else { return false }
        if case .adjust(let seconds) = command,
           abs(seconds) != RestActivityCommand.adjustmentSeconds { return false }
        // The shown Activity must be in line with the timers before it is compared.
        refresh()
        guard isReconciled, let current = shown, current.presentationId == target.presentationId,
              current.scopeGeneration == scopeGeneration(), current.snapshot.names(target),
              let wanted = live(runnerRest()) ?? live(freeWorkoutRest()), wanted.names(target)
        else { return false }
        let control = target.kind == .runner ? runnerControl : freeWorkoutControl
        let applied = control(command, target.sessionId, target.restId)
        refresh()
        return applied
    }

    /// Brings the Activity in line with the rest shown now. Cheap and
    /// idempotent: it is called on every change of either timer.
    func refresh() {
        guard isStarted else { return }
        reconcileIfPossible()
        guard isReconciled else { return }
        let runner = isScopeResolved() ? live(runnerRest()) : nil
        let free = isScopeResolved() ? live(freeWorkoutRest()) : nil
        let wanted = runner ?? free

        if let current = shown,
           current.snapshot.restId != wanted?.restId || current.scopeGeneration != scopeGeneration() {
            let stillRunning = current.snapshot.restId == runner?.restId || current.snapshot.restId == free?.restId
            let ranOut = now() >= current.snapshot.deadline.addingTimeInterval(-Self.naturalEndTolerance)
            shown = nil
            bindings.clear()
            ending.insert(current.id)
            if !stillRunning && ranOut && wanted == nil {
                // The rest ran out: show it ended for a moment, then go.
                var state = current.snapshot.state
                state.isEnded = true
                let until = now().addingTimeInterval(Self.endedDisplayDuration)
                enqueue(current.id) { [activities] in
                    await activities.end(id: current.id, state: state, dismissal: .after(until))
                }
            } else {
                // Ended by someone, or giving way to another rest.
                enqueue(current.id) { [activities] in
                    await activities.end(id: current.id, state: nil, dismissal: .immediate)
                }
            }
        }

        guard let wanted else { return }
        if var current = shown {
            guard current.snapshot != wanted else { return }
            current.snapshot = wanted
            shown = current
            let state = wanted.state
            enqueue(current.id) { [weak self, activities] in
                guard self?.ending.contains(current.id) != true else { return }
                await activities.update(id: current.id, state: state, staleDate: wanted.deadline)
            }
            return
        }
        guard activities.areActivitiesEnabled else { return }
        var attempts = 0
        if let failed = failedRequest, failed.restId == wanted.restId {
            guard failed.isRetryAllowed else { return }
            attempts = failed.attempts
        }
        do {
            let presentationId = UUID()
            let id = try activities.request(attributes: wanted.attributes(presentationId: presentationId),
                                            state: wanted.state, staleDate: wanted.deadline)
            shown = Shown(id: id, presentationId: presentationId, scopeGeneration: scopeGeneration(),
                          snapshot: wanted)
            // After the request, never before: a binding always names an
            // Activity that exists.
            bindings.save(RestActivityBinding(activityId: id, presentationId: presentationId, kind: wanted.kind,
                                              sessionId: wanted.sessionId, restId: wanted.restId))
            failedRequest = nil
        } catch {
            // The timer and its notification carry on without it.
            failedRequest = (wanted.restId, attempts + 1, false)
        }
    }

    /// A rest still before its deadline; one past it is not started or kept.
    private func live(_ rest: RestActivitySnapshot?) -> RestActivitySnapshot? {
        guard let rest, rest.deadline > now() else { return nil }
        return rest
    }

    private func enqueue(_ id: String, _ operation: @escaping @MainActor () async -> Void) {
        let previous = queues[id]
        operationCount &+= 1
        let ticket = operationCount
        queues[id] = Task { @MainActor [weak self] in
            await previous?.value
            await operation()
            // Done and nothing queued behind it: forget the Activity.
            if self?.tickets[id] == ticket {
                self?.queues[id] = nil
                self?.tickets[id] = nil
                self?.ending.remove(id)
            }
        }
        tickets[id] = ticket
    }

    /// Waits until every queued operation has run (tests).
    func settle() async {
        while let task = queues.values.first {
            await task.value
            await Task.yield()
        }
    }

    static func snapshot(of rest: RestTimerStore.Rest) -> RestActivitySnapshot {
        RestActivitySnapshot(kind: .freeWorkout, sessionId: rest.sessionId, restId: rest.token,
                             startedAt: rest.countdown.startedAt, deadline: rest.countdown.deadline,
                             exerciseTitle: rest.exerciseTitle)
    }
}

/// The app's side of the rest buttons (`RestActivityIntents.swift`): the
/// system runs a `LiveActivityIntent` in this process — possibly one it just
/// launched for it, with no scene. The app's own start-up is shared
/// (`AppRuntime`), then the button waits a bounded time for it.
@MainActor
enum RestActivityIntentHandler {
    /// The app's own choice, not a limit the system documents: long enough
    /// for the account restore of a normal launch, short enough to answer.
    nonisolated static let readinessTimeout: TimeInterval = 5
    private static let log = Logger(subsystem: "PulseCue", category: "RestActivityIntent")

    static func perform(_ command: RestActivityCommand, on target: RestActivityTarget) async {
        _ = await perform(command, on: target, prepare: { AppRuntime.shared.prepareInBackground() },
                          coordinator: .shared)
    }

    /// True when the rest was changed. A wait that times out refuses, and
    /// leaves the shared start-up running for the app.
    static func perform(_ command: RestActivityCommand, on target: RestActivityTarget,
                        prepare: () -> Void, coordinator: RestLiveActivityCoordinator,
                        timeout: TimeInterval = readinessTimeout) async -> Bool {
        prepare()
        guard await coordinator.waitUntilReconciled(timeout: timeout) else {
            log.notice("Rest button refused: the app was not ready in time")
            return false
        }
        // Checked again here, on the main actor, right before the change.
        guard coordinator.perform(command, on: target) else {
            log.notice("Rest button refused: it no longer names the rest shown")
            return false
        }
        return true
    }
}
