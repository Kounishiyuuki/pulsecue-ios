//
//  RestLiveActivityCoordinatorTests.swift
//  Pulse CueTests
//
//  The Live Activity coordinator against a fake ActivityKit (#281). These
//  prove the coordinator's decisions — which rest is shown, when it asks to
//  start, update or end, and that late answers never touch a newer Activity.
//  They say nothing about what the system does with those requests.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

@MainActor
private final class FakeRestActivities: RestActivityControlling {
    enum Event: Equatable {
        case request(id: String, restId: UUID, kind: RestActivityAttributes.Kind, deadline: Date)
        case update(id: String, deadline: Date)
        case end(id: String, isEnded: Bool, dismissal: RestActivityDismissal)
    }

    var areActivitiesEnabled = true
    var failRequests = false
    /// Held operations wait for `release`; otherwise they finish at once.
    var holdOperations = false
    var existing: [String] = []
    private(set) var events: [Event] = []
    /// What each requested Activity was drawn with: its buttons name these.
    private(set) var attributes: [String: RestActivityAttributes] = [:]
    private(set) var started: [Event] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var nextId = 0

    var heldCount: Int { held.count }

    func activityIDs() -> [String] { existing }

    func request(attributes: RestActivityAttributes, state: RestActivityAttributes.ContentState,
                 staleDate: Date?) throws -> String {
        struct Refused: Error {}
        if failRequests { throw Refused() }
        nextId += 1
        let id = "activity-\(nextId)"
        existing.append(id)
        self.attributes[id] = attributes
        events.append(.request(id: id, restId: attributes.restId, kind: attributes.kind, deadline: state.deadline))
        return id
    }

    func update(id: String, state: RestActivityAttributes.ContentState, staleDate: Date?) async {
        started.append(.update(id: id, deadline: state.deadline))
        await wait()
        events.append(.update(id: id, deadline: state.deadline))
    }

    func end(id: String, state: RestActivityAttributes.ContentState?, dismissal: RestActivityDismissal) async {
        started.append(.end(id: id, isEnded: state?.isEnded ?? false, dismissal: dismissal))
        await wait()
        existing.removeAll { $0 == id }
        events.append(.end(id: id, isEnded: state?.isEnded ?? false, dismissal: dismissal))
    }

    func release(_ index: Int = 0) {
        guard held.indices.contains(index) else {
            Issue.record("Nothing held at \(index): \(held.count) held")
            return
        }
        held.remove(at: index).resume()
    }

    private func wait() async {
        guard holdOperations else { return }
        await withCheckedContinuation { held.append($0) }
    }

    var requests: [Event] { events.filter { if case .request = $0 { return true } else { return false } } }
    var updates: [Event] { events.filter { if case .update = $0 { return true } else { return false } } }
    var ends: [Event] { events.filter { if case .end = $0 { return true } else { return false } } }
}

@MainActor
private final class Clock {
    var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
}

@MainActor
@Suite(.serialized)
struct RestLiveActivityCoordinatorTests {
    private final class Sources {
        var runner: RestActivitySnapshot?
        var free: RestActivitySnapshot?
        var resolved = true
    }

    private struct Fixture {
        let coordinator: RestLiveActivityCoordinator
        let fake: FakeRestActivities
        let clock: Clock
        let sources: Sources
    }

    private static func make(existing: [String] = [], enabled: Bool = true) -> Fixture {
        let fake = FakeRestActivities()
        fake.existing = existing
        fake.areActivitiesEnabled = enabled
        let clock = Clock()
        let coordinator = RestLiveActivityCoordinator(activities: fake, now: { clock.now })
        return Fixture(coordinator: coordinator, fake: fake, clock: clock, sources: Sources())
    }

    private static func start(_ fx: Fixture) {
        let sources = fx.sources
        fx.coordinator.start(runnerRest: { sources.runner }, freeWorkoutRest: { sources.free },
                             isScopeResolved: { sources.resolved })
    }

    private static func rest(_ kind: RestActivityAttributes.Kind, _ clock: Clock, seconds: TimeInterval = 90,
                             restId: UUID = UUID(), sessionId: UUID = UUID()) -> RestActivitySnapshot {
        RestActivitySnapshot(kind: kind, sessionId: sessionId, restId: restId, startedAt: clock.now,
                             deadline: clock.now.addingTimeInterval(seconds), exerciseTitle: "Bench")
    }

    private static func id(of event: FakeRestActivities.Event?) -> String? {
        switch event {
        case .request(let id, _, _, _), .update(let id, _), .end(let id, _, _): return id
        case nil: return nil
        }
    }

    // MARK: - Start

    @Test
    func aRunningRestStartsOneActivityWithTheSystemCountdown() async {
        let fx = Self.make()
        let rest = Self.rest(.freeWorkout, fx.clock)
        fx.sources.free = rest
        Self.start(fx)
        fx.coordinator.refresh()
        fx.coordinator.refresh()                                           // nothing changed
        await fx.coordinator.settle()
        #expect(fx.fake.requests == [.request(id: "activity-1", restId: rest.restId, kind: .freeWorkout,
                                              deadline: rest.deadline)])
        #expect(fx.fake.updates.isEmpty)
    }

    /// The clock moving on is not a change: the system counts down itself.
    @Test
    func timePassingSendsNoUpdate() async {
        let fx = Self.make()
        fx.sources.runner = Self.rest(.runner, fx.clock)
        Self.start(fx)
        for _ in 0..<60 {
            fx.clock.now += 1
            fx.coordinator.refresh()
        }
        await fx.coordinator.settle()
        #expect(fx.fake.requests.count == 1)
        #expect(fx.fake.updates.isEmpty)
        #expect(fx.fake.ends.isEmpty)
    }

    @Test
    func anUnresolvedScopeStartsNothing() async {
        let fx = Self.make()
        fx.sources.free = Self.rest(.freeWorkout, fx.clock)
        fx.sources.resolved = false
        Self.start(fx)
        await fx.coordinator.settle()
        #expect(fx.fake.events.isEmpty)
        fx.sources.resolved = true
        fx.coordinator.refresh()
        #expect(fx.fake.requests.count == 1)
    }

    @Test
    func aRestPastItsDeadlineStartsNothing() async {
        let fx = Self.make()
        fx.sources.free = Self.rest(.freeWorkout, fx.clock, seconds: -1)
        Self.start(fx)
        await fx.coordinator.settle()
        #expect(fx.fake.events.isEmpty)
    }

    /// Live Activities off, or the request refused: the timer carries on and
    /// the same rest is not asked for again; the next one is.
    @Test
    func activitiesOffOrARefusedRequestLeaveTheTimerAlone() async {
        let off = Self.make(enabled: false)
        off.sources.free = Self.rest(.freeWorkout, off.clock)
        Self.start(off)
        #expect(off.fake.events.isEmpty)

        let fx = Self.make()
        fx.fake.failRequests = true
        fx.sources.free = Self.rest(.freeWorkout, fx.clock)
        Self.start(fx)
        fx.coordinator.refresh()
        #expect(fx.fake.events.isEmpty)
        fx.fake.failRequests = false
        fx.coordinator.refresh()
        #expect(fx.fake.events.isEmpty)                                    // not the same rest again
        fx.sources.free = Self.rest(.freeWorkout, fx.clock)
        fx.coordinator.refresh()
        #expect(fx.fake.requests.count == 1)
    }

    /// A start that failed (e.g. from the background) is tried once more on a
    /// return to the foreground, and no more than that.
    @Test
    func aFailedStartIsRetriedOnceInTheForeground() {
        let fx = Self.make()
        fx.fake.failRequests = true
        fx.sources.free = Self.rest(.freeWorkout, fx.clock)
        Self.start(fx)
        fx.coordinator.didBecomeActive()                                   // retry fails too
        fx.fake.failRequests = false
        fx.coordinator.refresh()
        fx.coordinator.didBecomeActive()
        #expect(fx.fake.events.isEmpty)                                    // attempts used up

        let ok = Self.make()
        ok.fake.failRequests = true
        ok.sources.free = Self.rest(.freeWorkout, ok.clock)
        Self.start(ok)
        ok.fake.failRequests = false
        ok.coordinator.refresh()
        #expect(ok.fake.events.isEmpty)                                    // not without a foreground return
        ok.coordinator.didBecomeActive()
        #expect(ok.fake.requests.count == 1)
        ok.coordinator.didBecomeActive()
        #expect(ok.fake.requests.count == 1)
    }

    /// An Activity the person removed is not brought back for the same rest.
    @Test
    func aRemovedActivityIsNotRecreatedForTheSameRest() async {
        let fx = Self.make()
        fx.sources.free = Self.rest(.freeWorkout, fx.clock)
        Self.start(fx)
        #expect(fx.fake.requests.count == 1)
        fx.fake.existing.removeAll()                                       // dismissed from the Lock Screen
        fx.coordinator.didBecomeActive()
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        #expect(fx.fake.requests.count == 1)
    }

    // MARK: - Identity

    /// ±15 moves the deadline of the same rest: one Activity, updated.
    @Test
    func anAdjustedDeadlineUpdatesTheSameActivity() async {
        let fx = Self.make()
        var rest = Self.rest(.runner, fx.clock)
        fx.sources.runner = rest
        Self.start(fx)
        rest.deadline += 15
        fx.sources.runner = rest
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        #expect(fx.fake.requests.count == 1)
        #expect(fx.fake.updates == [.update(id: "activity-1", deadline: rest.deadline)])
        #expect(fx.fake.ends.isEmpty)
    }

    /// A new rest, even with the same deadline, is a new Activity.
    @Test
    func aNewRestWithTheSameDeadlineIsANewActivity() async {
        let fx = Self.make()
        let session = UUID()
        let first = Self.rest(.runner, fx.clock, sessionId: session)
        fx.sources.runner = first
        Self.start(fx)
        var second = Self.rest(.runner, fx.clock, sessionId: session)
        second.deadline = first.deadline
        fx.sources.runner = second
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        #expect(fx.fake.requests.count == 2)
        #expect(fx.fake.ends == [.end(id: "activity-1", isEnded: false, dismissal: .immediate)])
        #expect(fx.fake.updates.isEmpty)
    }

    // MARK: - Ends

    @Test
    func aManualEndEndsTheActivityAtOnce() async {
        let fx = Self.make()
        fx.sources.free = Self.rest(.freeWorkout, fx.clock)
        Self.start(fx)
        fx.clock.now += 30
        fx.sources.free = nil                                              // 休憩終了, −15 to 0, discard, scope
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        #expect(fx.fake.ends == [.end(id: "activity-1", isEnded: false, dismissal: .immediate)])
    }

    /// The rest running out — the Runner's last rest included, whose end
    /// completes the workout — shows it ended briefly, then goes.
    @Test(arguments: [RestActivityAttributes.Kind.runner, .freeWorkout])
    func aNaturalEndShowsTheEndBriefly(kind: RestActivityAttributes.Kind) async {
        let fx = Self.make()
        let rest = Self.rest(kind, fx.clock)
        if kind == .runner { fx.sources.runner = rest } else { fx.sources.free = rest }
        Self.start(fx)
        fx.clock.now = rest.deadline
        fx.sources.runner = nil
        fx.sources.free = nil
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        let until = rest.deadline.addingTimeInterval(RestLiveActivityCoordinator.endedDisplayDuration)
        #expect(fx.fake.ends == [.end(id: "activity-1", isEnded: true, dismissal: .after(until))])
    }

    /// A rest still listed but past its deadline (the store has not retired
    /// it yet) is over too.
    @Test
    func aRestPastItsDeadlineIsTreatedAsEnded() async {
        let fx = Self.make()
        let rest = Self.rest(.freeWorkout, fx.clock)
        fx.sources.free = rest
        Self.start(fx)
        fx.clock.now = rest.deadline.addingTimeInterval(5)
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        #expect(fx.fake.ends.count == 1)
        if case .end(_, let isEnded, _) = fx.fake.ends.first { #expect(isEnded) }
    }

    // MARK: - Runner first

    @Test
    func theRunnerTakesOverAndFreeWorkoutComesBackAfterIt() async {
        let fx = Self.make()
        let free = Self.rest(.freeWorkout, fx.clock, seconds: 600)
        fx.sources.free = free
        Self.start(fx)
        let runner = Self.rest(.runner, fx.clock, seconds: 60)
        fx.sources.runner = runner                                         // Runner starts
        fx.coordinator.refresh()
        fx.clock.now += 20
        fx.sources.runner = nil                                            // Runner ends early
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        #expect(fx.fake.requests.map(Self.id) == ["activity-1", "activity-2", "activity-3"])
        if case .request(_, let restId, let kind, _) = fx.fake.requests.last {
            #expect(restId == free.restId && kind == .freeWorkout)
        }
        // Free Workout gave way at once; the Runner's ended at once.
        #expect(fx.fake.ends == [.end(id: "activity-1", isEnded: false, dismissal: .immediate),
                                 .end(id: "activity-2", isEnded: false, dismissal: .immediate)])
        #expect(Set(fx.fake.existing) == ["activity-3"])
    }

    /// The Runner's rest running out while a Free Workout rest still runs:
    /// no lingering ended Activity next to the new one.
    @Test
    func aRunnerNaturalEndWithFreeWorkoutRunningLeavesOneActivity() async {
        let fx = Self.make()
        fx.sources.free = Self.rest(.freeWorkout, fx.clock, seconds: 600)
        let runner = Self.rest(.runner, fx.clock, seconds: 60)
        fx.sources.runner = runner
        Self.start(fx)
        fx.clock.now = runner.deadline
        fx.sources.runner = nil
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        #expect(fx.fake.ends == [.end(id: "activity-1", isEnded: false, dismissal: .immediate)])
        #expect(fx.fake.existing == ["activity-2"])
    }

    /// A slow end of the Runner's Activity finishing after Free Workout's
    /// started touches only the Runner's.
    @Test
    func aLateEndOfTheOldActivityLeavesTheNewOneAlone() async {
        let fx = Self.make()
        fx.fake.holdOperations = true
        fx.sources.runner = Self.rest(.runner, fx.clock)
        Self.start(fx)
        fx.sources.runner = nil
        fx.sources.free = Self.rest(.freeWorkout, fx.clock)
        fx.coordinator.refresh()
        await Task.yield()
        #expect(fx.fake.heldCount == 1)                                    // the Runner's end
        fx.fake.release()
        await fx.coordinator.settle()
        #expect(fx.fake.ends.map(Self.id) == ["activity-1"])
        #expect(fx.fake.existing == ["activity-2"])
    }

    // MARK: - Ordering

    /// Several ±15 in a row: the updates go out one after another, in the
    /// order made, so the last deadline is the one that stays.
    @Test
    func updatesForOneActivityRunInOrder() async {
        let fx = Self.make()
        fx.fake.holdOperations = true
        var rest = Self.rest(.runner, fx.clock)
        fx.sources.runner = rest
        Self.start(fx)
        var deadlines: [Date] = []
        for step in [15.0, 15.0, -15.0] {
            rest.deadline += step
            deadlines.append(rest.deadline)
            fx.sources.runner = rest
            fx.coordinator.refresh()
        }
        for _ in 0..<5 { await Task.yield() }
        #expect(fx.fake.heldCount == 1)                                    // the next waits its turn
        while fx.fake.heldCount > 0 {
            fx.fake.release()
            for _ in 0..<5 { await Task.yield() }
        }
        await fx.coordinator.settle()
        #expect(fx.fake.updates == deadlines.map { .update(id: "activity-1", deadline: $0) })
    }

    /// An end made while an update is still out comes after it.
    @Test
    func anEndWhileAnUpdateIsOutComesAfterIt() async {
        let fx = Self.make()
        fx.fake.holdOperations = true
        var rest = Self.rest(.runner, fx.clock)
        fx.sources.runner = rest
        Self.start(fx)
        rest.deadline += 15
        fx.sources.runner = rest
        fx.coordinator.refresh()
        for _ in 0..<5 { await Task.yield() }                              // the update is out
        fx.sources.runner = nil
        fx.coordinator.refresh()
        for _ in 0..<5 { await Task.yield() }
        while fx.fake.heldCount > 0 {
            fx.fake.release()
            for _ in 0..<5 { await Task.yield() }
        }
        await fx.coordinator.settle()
        #expect(fx.fake.events.map(Self.id) == ["activity-1", "activity-1", "activity-1"])
        #expect(fx.fake.events.last == .end(id: "activity-1", isEnded: false, dismissal: .immediate))
    }

    /// A rest ended right after its Activity was asked for, then a new rest:
    /// the old end and the new start never cross.
    @Test
    func aRestEndedRightAfterItsStartThenANewRest() async {
        let fx = Self.make()
        fx.fake.holdOperations = true
        let session = UUID()
        fx.sources.runner = Self.rest(.runner, fx.clock, sessionId: session)
        Self.start(fx)
        fx.sources.runner = nil
        fx.coordinator.refresh()
        let next = Self.rest(.runner, fx.clock, sessionId: session)
        fx.sources.runner = next
        fx.coordinator.refresh()
        for _ in 0..<5 { await Task.yield() }
        fx.fake.release()
        await fx.coordinator.settle()
        #expect(fx.fake.existing == ["activity-2"])
        if case .request(_, let restId, _, _) = fx.fake.requests.last { #expect(restId == next.restId) }
    }

    // MARK: - Scope

    /// A → B → A: the rest the timers drop goes; one the timers restore for
    /// the scope comes back as a new Activity.
    @Test
    func aScopeChangeEndsTheActivityAndARestoredRestGetsANewOne() async {
        let fx = Self.make()
        let rest = Self.rest(.freeWorkout, fx.clock)
        fx.sources.free = rest
        Self.start(fx)
        fx.sources.free = nil                                              // A → B: the store drops it
        fx.sources.resolved = false
        fx.coordinator.refresh()
        fx.sources.resolved = true                                         // → A: restored
        fx.sources.free = rest
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        #expect(fx.fake.ends == [.end(id: "activity-1", isEnded: false, dismissal: .immediate)])
        #expect(fx.fake.requests.count == 2)
        #expect(fx.fake.existing == ["activity-2"])
    }

    // MARK: - Process start

    /// Activities left by the previous process are all ended: nothing proves
    /// which rest they were. The current rest gets its own.
    @Test
    func aProcessStartEndsWhatWasLeftAndShowsTheCurrentRest() async {
        let fx = Self.make(existing: ["old-1", "old-2"])
        fx.sources.runner = Self.rest(.runner, fx.clock)
        Self.start(fx)
        await fx.coordinator.settle()
        #expect(Set(fx.fake.ends.map(Self.id)) == ["old-1", "old-2"])
        #expect(fx.fake.existing == ["activity-1"])
    }

    /// Before the scope is known (or the saved rest could not be read) the
    /// leftovers still go, and nothing new starts.
    @Test
    func aProcessStartWithTheScopeUnknownEndsLeftoversAndStartsNothing() async {
        let fx = Self.make(existing: ["old-1"])
        fx.sources.free = Self.rest(.freeWorkout, fx.clock)
        fx.sources.resolved = false
        Self.start(fx)
        await fx.coordinator.settle()
        #expect(fx.fake.ends.map(Self.id) == ["old-1"])
        #expect(fx.fake.requests.isEmpty)
    }

    // MARK: - With the real timers

    /// The Runner's rest identity: kept across ±15 and a notification change,
    /// new for the next rest.
    @Test
    func theRunnersRestKeepsItsIdentityUntilTheNextRest() throws {
        RunnerPersistence.clear()
        defer { RunnerPersistence.clear() }
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let container = try ModelContainer(for: schema,
                                           configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let routine = Routine(name: "LA")
        context.insert(routine)
        context.insert(Step(routineId: routine.id, order: 0, title: "Squat", sets: 3, repsTarget: 5, restSeconds: 90))
        try context.save()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.la.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let runner = RunnerViewModel(settings: settings, initiallyActive: true, expiryFeedback: {})
        runner.configure(modelContext: context)
        runner.start(routine: routine)
        #expect(runner.liveActivityRest == nil)
        runner.handle(action: .complete, context: try #require(runner.completeContext))
        let first = try #require(runner.liveActivityRest)
        #expect(first.kind == .runner && first.exerciseTitle == "Squat")
        runner.handle(action: .extend)
        settings.notificationsEnabled = true
        let adjusted = try #require(runner.liveActivityRest)
        #expect(adjusted.restId == first.restId)
        #expect(adjusted.deadline > first.deadline)
        #expect(adjusted.startedAt == first.startedAt)
        runner.handle(action: .complete, context: try #require(runner.completeContext))   // 休憩終了
        #expect(runner.liveActivityRest == nil)
        runner.handle(action: .complete, context: try #require(runner.completeContext))   // next set → rest
        let second = try #require(runner.liveActivityRest)
        #expect(second.restId != first.restId)
        runner.endSessionEarly()
        #expect(runner.liveActivityRest == nil)
    }

    /// Free Workout's rest is shown with the store's own token, and the
    /// store is unchanged by the coordinator reading it.
    @Test
    func freeWorkoutsRestIsShownWithItsToken() async throws {
        let store = RestTimerStore(notifications: nil, notificationsEnabled: { false }, now: Date.init,
                                   lifecycle: NotificationCenter(), initiallyActive: true, expiryFeedback: {},
                                   scheduleExpiry: { _, _ in })
        let session = UUID()
        let token = try #require(store.start(sessionId: session, ownerAccountID: nil, grant: nil, seconds: 120,
                                             exerciseTitle: "Row"))
        let before = store.rest
        let snapshot = RestLiveActivityCoordinator.snapshot(of: try #require(store.currentRest()))
        #expect(snapshot.restId == token && snapshot.sessionId == session && snapshot.kind == .freeWorkout)
        #expect(snapshot.exerciseTitle == "Row")
        #expect(store.rest == before)
        store.endRest(of: session)
    }
}

// MARK: - Live Activity buttons (PR-4)

/// The Activity's −15 / +15 / 終了 as they come back to the app, against the
/// fake ActivityKit. These prove what the coordinator and the timers accept
/// and refuse; they do not run an App Intent or the system.
@MainActor
@Suite(.serialized)
struct RestActivityIntentTests {
    private final class Calls {
        var runner: [(RestActivityCommand, UUID, UUID)] = []
        var free: [(RestActivityCommand, UUID, UUID)] = []
        var accept = true
    }

    private final class State {
        var runner: RestActivitySnapshot?
        var free: RestActivitySnapshot?
        var resolved = true
        var generation = 0
    }

    private struct Fixture {
        let coordinator: RestLiveActivityCoordinator
        let fake: FakeRestActivities
        let clock: Clock
        let state: State
        let calls: Calls

        @MainActor func target(_ index: Int = -1) -> RestActivityTarget? {
            let ids = fake.requests.compactMap { event -> String? in
                if case .request(let id, _, _, _) = event { return id } else { return nil }
            }
            let id = index < 0 ? ids.last : (ids.indices.contains(index) ? ids[index] : nil)
            return id.flatMap { fake.attributes[$0] }.map(RestActivityTarget.init)
        }
    }

    private static func make(started: Bool = true) -> Fixture {
        let fake = FakeRestActivities()
        let clock = Clock()
        let state = State()
        let calls = Calls()
        let coordinator = RestLiveActivityCoordinator(activities: fake, now: { clock.now })
        let fx = Fixture(coordinator: coordinator, fake: fake, clock: clock, state: state, calls: calls)
        if started {
            coordinator.start(runnerRest: { state.runner }, freeWorkoutRest: { state.free },
                              isScopeResolved: { state.resolved }, scopeGeneration: { state.generation },
                              runnerControl: { command, session, rest in
                                  calls.runner.append((command, session, rest)); return calls.accept },
                              freeWorkoutControl: { command, session, rest in
                                  calls.free.append((command, session, rest)); return calls.accept })
        }
        return fx
    }

    private static func rest(_ kind: RestActivityAttributes.Kind, _ clock: Clock) -> RestActivitySnapshot {
        RestActivitySnapshot(kind: kind, sessionId: UUID(), restId: UUID(), startedAt: clock.now,
                             deadline: clock.now.addingTimeInterval(90), exerciseTitle: "Bench")
    }

    @Test
    func aButtonOnTheShownActivityReachesThatRestsTimer() throws {
        let fx = Self.make()
        let free = Self.rest(.freeWorkout, fx.clock)
        fx.state.free = free
        fx.coordinator.refresh()
        let target = try #require(fx.target())
        #expect(target.restId == free.restId && target.sessionId == free.sessionId && target.kind == .freeWorkout)
        #expect(fx.coordinator.perform(.adjust(seconds: 15), on: target))
        #expect(fx.coordinator.perform(.adjust(seconds: -15), on: target))
        #expect(fx.coordinator.perform(.end, on: target))
        #expect(fx.calls.free.map(\.0) == [.adjust(seconds: 15), .adjust(seconds: -15), .end])
        #expect(fx.calls.free.allSatisfy { $0.1 == free.sessionId && $0.2 == free.restId })
        #expect(fx.calls.runner.isEmpty)
    }

    /// Any value that differs from the Activity and rest shown now is refused,
    /// and no timer is asked.
    @Test
    func aButtonNamingAnythingElseIsRefused() throws {
        let fx = Self.make()
        fx.state.free = Self.rest(.freeWorkout, fx.clock)
        fx.coordinator.refresh()
        let target = try #require(fx.target())
        var wrongKind = target; wrongKind.kind = .runner
        var wrongSession = target; wrongSession.sessionId = UUID()
        var wrongRest = target; wrongRest.restId = UUID()
        var wrongActivity = target; wrongActivity.presentationId = UUID()
        for bad in [wrongKind, wrongSession, wrongRest, wrongActivity] {
            #expect(!fx.coordinator.perform(.end, on: bad))
        }
        for amount in [-30, -1, 0, 1, 16, 600] {
            #expect(!fx.coordinator.perform(.adjust(seconds: amount), on: target))
        }
        #expect(fx.calls.free.isEmpty && fx.calls.runner.isEmpty)
        #expect(fx.fake.ends.isEmpty)                                       // the shown one is untouched
    }

    @Test
    func noButtonIsTakenBeforeTheScopeIsKnownOrBeforeTheAppStarted() throws {
        let fx = Self.make()
        fx.state.free = Self.rest(.freeWorkout, fx.clock)
        fx.coordinator.refresh()
        let target = try #require(fx.target())
        fx.state.resolved = false
        #expect(!fx.coordinator.perform(.adjust(seconds: 15), on: target))

        // Launched only to run the intent: nothing restored, nothing taken.
        let cold = Self.make(started: false)
        #expect(!cold.coordinator.perform(.end, on: target))
        #expect(fx.calls.free.isEmpty && cold.calls.free.isEmpty)
    }

    /// A → B → A: the rest may be the same, but the Activity of the first A
    /// is replaced, and its buttons are refused.
    @Test
    func aScopeChangeRetiresTheButtonsOfTheActivityBeforeIt() async throws {
        let fx = Self.make()
        fx.state.runner = Self.rest(.runner, fx.clock)
        fx.coordinator.refresh()
        let before = try #require(fx.target())
        fx.state.generation += 2
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        let after = try #require(fx.target())
        #expect(after.presentationId != before.presentationId && after.restId == before.restId)
        #expect(fx.fake.ends.count == 1)
        #expect(!fx.coordinator.perform(.adjust(seconds: 15), on: before))
        #expect(fx.calls.runner.isEmpty)
        #expect(fx.coordinator.perform(.adjust(seconds: 15), on: after))
    }

    /// The Free Workout Activity gave way to the Runner's: its late button
    /// changes neither rest.
    @Test
    func aButtonFromAnActivityThatGaveWayToTheRunnerIsRefused() async throws {
        let fx = Self.make()
        fx.state.free = Self.rest(.freeWorkout, fx.clock)
        fx.coordinator.refresh()
        let freeTarget = try #require(fx.target())
        fx.state.runner = Self.rest(.runner, fx.clock)
        fx.coordinator.refresh()
        await fx.coordinator.settle()
        #expect(!fx.coordinator.perform(.end, on: freeTarget))
        #expect(!fx.coordinator.perform(.adjust(seconds: 15), on: freeTarget))
        #expect(fx.calls.free.isEmpty && fx.calls.runner.isEmpty)
        #expect(fx.fake.ends.count == 1)                                    // only the replaced one
    }

    @Test
    func aButtonForARestThatIsOverOrReplacedIsRefused() async throws {
        let fx = Self.make()
        fx.state.free = Self.rest(.freeWorkout, fx.clock)
        fx.coordinator.refresh()
        let first = try #require(fx.target())
        fx.clock.now = fx.clock.now.addingTimeInterval(91)                  // ran out
        #expect(!fx.coordinator.perform(.adjust(seconds: 15), on: first))
        fx.state.free = Self.rest(.freeWorkout, fx.clock)                   // the next rest
        fx.coordinator.refresh()
        #expect(!fx.coordinator.perform(.end, on: first))
        #expect(fx.calls.free.isEmpty)
        let second = try #require(fx.target())
        #expect(fx.coordinator.perform(.end, on: second))
    }

    /// The timer has the last word: a rest it refuses is reported refused.
    @Test
    func theTimersRefusalIsFinal() throws {
        let fx = Self.make()
        fx.state.free = Self.rest(.freeWorkout, fx.clock)
        fx.coordinator.refresh()
        fx.calls.accept = false
        #expect(!fx.coordinator.perform(.end, on: try #require(fx.target())))
    }

    /// An end makes updates still waiting for the same Activity moot: they
    /// are dropped, the order of what is sent is kept.
    @Test
    func updatesWaitingBehindAnEndAreDropped() async throws {
        let fx = Self.make()
        var rest = Self.rest(.freeWorkout, fx.clock)
        fx.state.free = rest
        fx.coordinator.refresh()
        fx.fake.holdOperations = true
        rest.deadline.addTimeInterval(15)
        fx.state.free = rest
        fx.coordinator.refresh()                                            // update 1, in flight
        for _ in 0..<5 { await Task.yield() }
        rest.deadline.addTimeInterval(15)
        fx.state.free = rest
        fx.coordinator.refresh()                                            // update 2, waiting
        fx.state.free = nil
        fx.coordinator.refresh()                                            // end
        await Task.yield()
        #expect(fx.fake.heldCount == 1)
        fx.fake.release()
        for _ in 0..<5 { await Task.yield() }
        if fx.fake.heldCount > 0 { fx.fake.release() }
        fx.fake.holdOperations = false
        await fx.coordinator.settle()
        #expect(fx.fake.updates.count == 1)
        #expect(fx.fake.ends.count == 1)
    }

    // MARK: With the real timers

    private static func makeStore() -> RestTimerStore {
        RestTimerStore(notifications: nil, notificationsEnabled: { false }, now: Date.init,
                       lifecycle: NotificationCenter(), initiallyActive: true, expiryFeedback: {},
                       scheduleExpiry: { _, _ in })
    }

    /// Free Workout: the buttons go through `RestTimerStore.adjust` /
    /// `finish`, keep the token, and a late one after the end changes nothing.
    @Test
    func freeWorkoutButtonsChangeTheStoresRest() async throws {
        let fake = FakeRestActivities()
        let coordinator = RestLiveActivityCoordinator(activities: fake)
        let authority = WorkoutScopeAuthority(scope: .guest)
        let store = Self.makeStore()
        store.observe(authority)
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.la.\(UUID().uuidString)")!)
        let runner = RunnerViewModel(settings: settings, initiallyActive: true, expiryFeedback: {})
        coordinator.start(runner: runner, freeWorkout: store, scope: authority, lifecycle: NotificationCenter())
        let session = UUID()
        let token = try #require(store.start(sessionId: session, ownerAccountID: nil,
                                             grant: authority.grant(forOwner: nil), seconds: 60, exerciseTitle: "Row"))
        coordinator.refresh()
        let target = RestActivityTarget(try #require(fake.attributes.values.first))
        #expect(target.restId == token)
        let start = try #require(store.rest).countdown.deadline

        #expect(coordinator.perform(.adjust(seconds: 15), on: target))
        #expect(coordinator.perform(.adjust(seconds: 15), on: target))       // twice is twice
        #expect(try #require(store.rest).countdown.deadline.timeIntervalSince(start) > 29)
        #expect(coordinator.perform(.adjust(seconds: -15), on: target))
        #expect(store.rest?.token == token)
        #expect(coordinator.perform(.end, on: target))
        #expect(store.rest == nil)
        #expect(!coordinator.perform(.adjust(seconds: 15), on: target))      // late, after the end
        #expect(store.rest == nil)
        await coordinator.settle()
        #expect(fake.ends.count == 1)
        if case .end(_, let isEnded, let dismissal) = fake.ends.first {
            #expect(!isEnded && dismissal == .immediate)
        }
    }

    /// −15 past zero is the person ending the rest.
    @Test
    func freeWorkoutMinusFifteenToZeroEndsTheRest() throws {
        let fake = FakeRestActivities()
        let coordinator = RestLiveActivityCoordinator(activities: fake)
        let authority = WorkoutScopeAuthority(scope: .guest)
        let store = Self.makeStore()
        store.observe(authority)
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.la.\(UUID().uuidString)")!)
        coordinator.start(runner: RunnerViewModel(settings: settings, initiallyActive: true, expiryFeedback: {}),
                          freeWorkout: store, scope: authority, lifecycle: NotificationCenter())
        _ = store.start(sessionId: UUID(), ownerAccountID: nil, grant: authority.grant(forOwner: nil), seconds: 10)
        coordinator.refresh()
        let target = RestActivityTarget(try #require(fake.attributes.values.first))
        #expect(coordinator.perform(.adjust(seconds: -15), on: target))
        #expect(store.rest == nil)
    }

    /// A → B → A ends the Free Workout rest (its grant is gone); the button
    /// of its Activity is refused and restores nothing.
    @Test
    func freeWorkoutButtonAfterAScopeRoundTripIsRefused() throws {
        let fake = FakeRestActivities()
        let coordinator = RestLiveActivityCoordinator(activities: fake)
        let authority = WorkoutScopeAuthority(scope: .guest)
        let store = Self.makeStore()
        store.observe(authority)
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.la.\(UUID().uuidString)")!)
        coordinator.start(runner: RunnerViewModel(settings: settings, initiallyActive: true, expiryFeedback: {}),
                          freeWorkout: store, scope: authority, lifecycle: NotificationCenter())
        _ = store.start(sessionId: UUID(), ownerAccountID: nil, grant: authority.grant(forOwner: nil), seconds: 60)
        coordinator.refresh()
        let target = RestActivityTarget(try #require(fake.attributes.values.first))
        authority.update(.account(UUID()))
        authority.update(.guest)
        #expect(!coordinator.perform(.adjust(seconds: 15), on: target))
        #expect(store.rest == nil)
        #expect(fake.requests.count == 1)
    }

    private static func runnerFixture(sets: Int) throws -> (RunnerViewModel, Routine, ModelContext) {
        RunnerPersistence.clear()
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let container = try ModelContainer(for: schema,
                                           configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let routine = Routine(name: "LA")
        context.insert(routine)
        context.insert(Step(routineId: routine.id, order: 0, title: "Squat", sets: sets, repsTarget: 5, restSeconds: 60))
        try context.save()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.la.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let runner = RunnerViewModel(settings: settings, initiallyActive: true, expiryFeedback: {})
        runner.configure(modelContext: context)
        runner.start(routine: routine)
        return (runner, routine, context)
    }

    /// Runner: the same ±15 and 休憩終了 as its own buttons, on the rest as it
    /// stands; the identity survives ±15; the next rest refuses the old one.
    @Test
    func runnerButtonsDriveTheRunnersOwnRest() throws {
        defer { RunnerPersistence.clear() }
        let (runner, _, _) = try Self.runnerFixture(sets: 3)
        let fake = FakeRestActivities()
        let coordinator = RestLiveActivityCoordinator(activities: fake)
        let authority = WorkoutScopeAuthority(scope: .guest)
        coordinator.start(runner: runner, freeWorkout: Self.makeStore(), scope: authority,
                          lifecycle: NotificationCenter())
        runner.handle(action: .complete, context: try #require(runner.completeContext))
        coordinator.refresh()
        let target = RestActivityTarget(try #require(fake.attributes.values.first))
        let first = try #require(runner.liveActivityRest)
        #expect(target.kind == .runner && target.restId == first.restId)

        #expect(coordinator.perform(.adjust(seconds: 15), on: target))
        let extended = try #require(runner.liveActivityRest)
        #expect(extended.restId == first.restId && extended.deadline > first.deadline)
        #expect(runner.restFractionRemaining <= 1 && runner.restFractionRemaining > 0.9)
        #expect(coordinator.perform(.adjust(seconds: -15), on: target))
        #expect(runner.liveActivityRest?.restId == first.restId)
        #expect(coordinator.perform(.end, on: target))
        #expect(runner.phase == .exercise && runner.currentSetIndex == 1)   // as 休憩終了 in the app
        #expect(!coordinator.perform(.adjust(seconds: 15), on: target))      // late
        #expect(runner.phase == .exercise)

        runner.handle(action: .complete, context: try #require(runner.completeContext))   // next rest
        coordinator.refresh()
        #expect(!coordinator.perform(.end, on: target))                      // the previous rest's button
        #expect(runner.phase == .rest)
        runner.endSessionEarly()
    }

    /// 休憩終了 from the Activity after the last set's rest completes the
    /// workout exactly as the app's own 休憩終了 does.
    @Test
    func runnerEndOnTheLastRestCompletesTheWorkout() throws {
        defer { RunnerPersistence.clear() }
        let (runner, _, _) = try Self.runnerFixture(sets: 1)
        let fake = FakeRestActivities()
        let coordinator = RestLiveActivityCoordinator(activities: fake)
        let authority = WorkoutScopeAuthority(scope: .guest)              // held weakly by the coordinator
        coordinator.start(runner: runner, freeWorkout: Self.makeStore(), scope: authority,
                          lifecycle: NotificationCenter())
        runner.handle(action: .complete, context: try #require(runner.completeContext))
        coordinator.refresh()
        #expect(runner.phase == .rest)
        let target = RestActivityTarget(try #require(fake.attributes.values.first))
        #expect(coordinator.perform(.end, on: target))
        #expect(!runner.isRunning && runner.completion != nil)
    }

    /// Another account's scope: the Runner's rest is not shown, before the
    /// Runner itself has heard of the change.
    @Test
    func theRunnersRestIsNotShownUnderAScopeThatCannotSeeIt() throws {
        defer { RunnerPersistence.clear() }
        let (runner, _, _) = try Self.runnerFixture(sets: 3)
        runner.handle(action: .complete, context: try #require(runner.completeContext))
        #expect(runner.liveActivityRest(visibleIn: .guest) != nil)
        #expect(runner.liveActivityRest(visibleIn: .account(UUID())) == nil)
        #expect(runner.liveActivityRest(visibleIn: .undetermined) == nil)
        runner.endSessionEarly()
    }

    /// The Runner refuses a rest of a session the scope can no longer see.
    @Test
    func runnerRefusesAfterItsScopeLetTheSessionGo() throws {
        defer { RunnerPersistence.clear() }
        let (runner, _, _) = try Self.runnerFixture(sets: 3)
        runner.handle(action: .complete, context: try #require(runner.completeContext))
        let rest = try #require(runner.liveActivityRest)
        runner.applyScope(.account(UUID()))
        #expect(!runner.performLiveActivityCommand(.end, sessionId: rest.sessionId, restId: rest.restId))
        #expect(!runner.performLiveActivityCommand(.adjust(seconds: 15), sessionId: rest.sessionId,
                                                   restId: UUID()))
    }
}
