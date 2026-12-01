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
//  - A process start ends every Activity it finds: nothing proves which rest
//    an Activity from the previous process stood for. The rest restored from
//    the timers' own saved state gets a new one once the scope is known.
//  - The Activity's buttons (`RestActivityIntents.swift`) come back through
//    `perform(_:on:)`: refused unless they name the Activity shown now, under
//    the scope generation it was requested in, for the rest shown now; then
//    the rest is changed through its own timer, exactly as the app's buttons
//    do, and the Activity follows from that change.
//

import ActivityKit
import Combine
import Foundation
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

/// The part that talks to ActivityKit, replaced in tests.
@MainActor
protocol RestActivityControlling: AnyObject {
    var areActivitiesEnabled: Bool { get }
    /// The ids of the rest Activities the system holds for this app.
    func activityIDs() -> [String]
    /// The id of the new Activity.
    func request(attributes: RestActivityAttributes, state: RestActivityAttributes.ContentState,
                 staleDate: Date?) throws -> String
    func update(id: String, state: RestActivityAttributes.ContentState, staleDate: Date?) async
    func end(id: String, state: RestActivityAttributes.ContentState?, dismissal: RestActivityDismissal) async
}

@MainActor
final class ActivityKitRestActivities: RestActivityControlling {
    var areActivitiesEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func activityIDs() -> [String] {
        Activity<RestActivityAttributes>.activities.map(\.id)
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
    static let shared = RestLiveActivityCoordinator()

    /// How long an Activity whose rest ran out stays up, showing it ended.
    static let endedDisplayDuration: TimeInterval = 30
    /// A rest that goes away this close to its deadline (or after it) ran out
    /// on its own; earlier, someone ended it.
    static let naturalEndTolerance: TimeInterval = 1
    /// Requests per rest: the first, plus one retry on a return to the foreground.
    static let maxRequestAttempts = 2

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
    private let now: () -> Date
    private var runnerRest: () -> RestActivitySnapshot? = { nil }
    private var freeWorkoutRest: () -> RestActivitySnapshot? = { nil }
    private var isScopeResolved: () -> Bool = { false }
    private var scopeGeneration: () -> Int = { 0 }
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

    init(activities: (any RestActivityControlling)? = nil, now: @escaping () -> Date = Date.init) {
        self.activities = activities ?? ActivityKitRestActivities()
        self.now = now
    }

    /// Connects the app's two rest timers. Ends whatever a previous process
    /// left, then shows the current rest. Once per process.
    func start(runner: RunnerViewModel, freeWorkout: RestTimerStore, scope: WorkoutScopeAuthority,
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
               runnerControl: @escaping Control = { _, _, _ in false },
               freeWorkoutControl: @escaping Control = { _, _, _ in false }) {
        guard !isStarted else { return }
        isStarted = true
        self.runnerRest = runnerRest
        self.freeWorkoutRest = freeWorkoutRest
        self.isScopeResolved = isScopeResolved
        self.scopeGeneration = scopeGeneration
        self.runnerControl = runnerControl
        self.freeWorkoutControl = freeWorkoutControl
        for id in activities.activityIDs() {
            enqueue(id) { [activities] in await activities.end(id: id, state: nil, dismissal: .immediate) }
        }
        refresh()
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
    /// current one. Not started (the app was launched only to run the intent,
    /// so no scope or rest has been restored): refused.
    @discardableResult
    func perform(_ command: RestActivityCommand, on target: RestActivityTarget) -> Bool {
        guard isStarted, isScopeResolved() else { return false }
        if case .adjust(let seconds) = command,
           abs(seconds) != RestActivityCommand.adjustmentSeconds { return false }
        // The shown Activity must be in line with the timers before it is compared.
        refresh()
        guard let current = shown, current.presentationId == target.presentationId,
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
        let runner = isScopeResolved() ? live(runnerRest()) : nil
        let free = isScopeResolved() ? live(freeWorkoutRest()) : nil
        let wanted = runner ?? free

        if let current = shown,
           current.snapshot.restId != wanted?.restId || current.scopeGeneration != scopeGeneration() {
            let stillRunning = current.snapshot.restId == runner?.restId || current.snapshot.restId == free?.restId
            let ranOut = now() >= current.snapshot.deadline.addingTimeInterval(-Self.naturalEndTolerance)
            shown = nil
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
/// system runs a `LiveActivityIntent` in this process.
@MainActor
enum RestActivityIntentHandler {
    static func perform(_ command: RestActivityCommand, on target: RestActivityTarget) async {
        RestLiveActivityCoordinator.shared.perform(command, on: target)
    }
}
