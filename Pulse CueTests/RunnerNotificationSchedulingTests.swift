//
//  RunnerNotificationSchedulingTests.swift
//  Pulse CueTests
//
//  Verifies Runner notification ownership and stale-callback protection
//  without touching UNUserNotificationCenter.
//

import AVFoundation
import AudioToolbox
import Foundation
import SwiftData
import Testing
import UserNotifications
import UIKit
@testable import Pulse_Cue

/// A clock the test moves by hand.
@MainActor
final class TestClock {
    var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
}

@MainActor
private final class RunnerNotificationManagerSpy: RunnerNotificationManaging {
    enum Event: Equatable {
        case authorizationRequested
        case removed(identifier: String)
        case scheduled(identifier: String, deadline: Date)
    }

    typealias AuthorizationCompletion = (UNAuthorizationStatus) -> Void

    private(set) var events: [Event] = []
    private(set) var activeRequests: [String: Date] = [:]
    private var authorizationCompletions: [AuthorizationCompletion] = []
    private var scheduleCompletions: [() -> Void] = []

    var pendingAuthorizationCount: Int {
        authorizationCompletions.count
    }

    var pendingScheduleCompletionCount: Int {
        scheduleCompletions.count
    }

    func getAuthorizationStatus(completion: @escaping AuthorizationCompletion) {
        events.append(.authorizationRequested)
        authorizationCompletions.append(completion)
    }

    func scheduleRestNotification(
        deadline: Date,
        identifier: String,
        completion: @escaping () -> Void
    ) {
        events.append(.scheduled(identifier: identifier, deadline: deadline))
        activeRequests[identifier] = deadline
        scheduleCompletions.append(completion)
    }

    func removeNotification(identifier: String) {
        events.append(.removed(identifier: identifier))
        activeRequests.removeValue(forKey: identifier)
    }

    func resolveAuthorization(
        at index: Int = 0,
        with status: UNAuthorizationStatus = .authorized
    ) {
        // A check the test expected that never happened is a failure, not a crash.
        guard authorizationCompletions.indices.contains(index) else {
            Issue.record("No authorization check at \(index): \(authorizationCompletions.count) held")
            return
        }
        let completion = authorizationCompletions.remove(at: index)
        completion(status)
    }

    func resolveScheduleCompletion(at index: Int = 0) {
        guard scheduleCompletions.indices.contains(index) else {
            Issue.record("No schedule completion at \(index): \(scheduleCompletions.count) held")
            return
        }
        let completion = scheduleCompletions.remove(at: index)
        completion()
    }

    func clearEvents() {
        events.removeAll()
    }
}

@Suite(.serialized)
@MainActor
struct RunnerNotificationSchedulingTests {
    private struct Fixture {
        let viewModel: RunnerViewModel
        let routine: Routine
        let spy: RunnerNotificationManagerSpy
        let context: ModelContext
    }

    private static func makeFixture(
        restSeconds: Int = 60,
        stepCount: Int = 1,
        setsPerStep: Int = 3,
        notificationManager: (any RunnerNotificationManaging)? = nil,
        clock: TestClock? = nil,
        lifecycle: NotificationCenter = .default,
        notificationsEnabled: Bool = true,
        feedback: (() -> Void)? = nil
    ) throws -> Fixture {
        RunnerPersistence.clear()

        let schema = Schema([
            Routine.self,
            Step.self,
            Session.self,
            StepResult.self,
            DayLog.self
        ])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)

        let routine = Routine(name: "Notification Test Routine")
        context.insert(routine)
        for index in 0..<stepCount {
            context.insert(
                Step(
                    routineId: routine.id,
                    order: index,
                    title: "Step \(index)",
                    sets: setsPerStep,
                    repsTarget: 10,
                    restSeconds: restSeconds
                )
            )
        }
        try context.save()

        let defaults = UserDefaults(suiteName: "test.runner.notification.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: defaults)
        settings.notificationsEnabled = notificationsEnabled
        settings.soundEnabled = false
        settings.hapticsEnabled = false

        let spy = RunnerNotificationManagerSpy()
        let viewModel: RunnerViewModel
        if let clock {
            viewModel = RunnerViewModel(settings: settings, notificationManager: notificationManager ?? spy,
                                        now: { clock.now }, lifecycle: lifecycle, initiallyActive: true,
                                        expiryFeedback: feedback ?? {})
        } else {
            // Even tests that never move time get a frozen clock: on the real
            // clock a loaded CI runner let the rest end before authorization
            // resolved, and the rest notification was never scheduled.
            let frozen = TestClock()
            viewModel = RunnerViewModel(settings: settings, notificationManager: notificationManager ?? spy,
                                        now: { frozen.now })
        }
        viewModel.configure(modelContext: context)
        viewModel.start(routine: routine)

        return Fixture(viewModel: viewModel, routine: routine, spy: spy, context: context)
    }

    /// Runs the main-actor work that resolving authorization queued: the
    /// view model's `Task { @MainActor }` and the one its schedule completion
    /// starts. Two `Task.yield()`s did not order anything against that work,
    /// and under a loaded full run the assertion could run first (#305). Each
    /// round here awaits a main-actor task enqueued behind what is already
    /// queued at the same priority, so every round drains one hop of the
    /// chain. A fixed number of rounds, not a time: nothing sleeps.
    private static func flushMainActorTasks() async {
        for _ in 0..<8 {
            await Task { @MainActor in }.value
        }
    }

    private static func complete(_ viewModel: RunnerViewModel) throws {
        let context = try #require(viewModel.completeContext)
        viewModel.handle(action: .complete, context: context)
    }

    private static func scheduledEvents(in events: [RunnerNotificationManagerSpy.Event]) -> [(String, Date)] {
        events.compactMap { event in
            guard case let .scheduled(identifier, deadline) = event else { return nil }
            return (identifier, deadline)
        }
    }

    private static func removedIdentifiers(in events: [RunnerNotificationManagerSpy.Event]) -> [String] {
        events.compactMap { event in
            guard case let .removed(identifier) = event else { return nil }
            return identifier
        }
    }

    @Test
    func enteringRestSchedulesTheSessionScopedNotificationAfterAuthorization() async throws {
        let fx = try Self.makeFixture()
        fx.spy.clearEvents()

        try Self.complete(fx.viewModel)

        #expect(fx.spy.pendingAuthorizationCount == 1)
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()

        let sessionId = try #require(fx.viewModel.sessionId)
        let expectedIdentifier = "rest.\(sessionId.uuidString)"
        let scheduled = try #require(Self.scheduledEvents(in: fx.spy.events).last)
        #expect(scheduled.0 == expectedIdentifier)
        #expect(abs(scheduled.1.timeIntervalSince(try #require(fx.viewModel.restDeadline))) < 0.01)
        #expect(fx.spy.activeRequests.count == 1)
        #expect(fx.spy.activeRequests[expectedIdentifier] != nil)
    }

    @Test
    func doubleCompleteSchedulesOnlyOneRestNotification() async throws {
        let fx = try Self.makeFixture(setsPerStep: 2)
        fx.spy.clearEvents()
        let context = try #require(fx.viewModel.completeContext)

        let first = Task { @MainActor in
            fx.viewModel.handle(action: .complete, context: context)
        }
        let second = Task { @MainActor in
            fx.viewModel.handle(action: .complete, context: context)
        }
        await first.value
        await second.value

        #expect(fx.viewModel.phase == .rest)
        #expect(fx.viewModel.currentSetIndex == 0)
        #expect(fx.spy.pendingAuthorizationCount == 1)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()

        #expect(Self.scheduledEvents(in: fx.spy.events).count == 1)
        #expect(fx.spy.activeRequests.count == 1)
    }

    @Test
    func plusFifteenCancelsThenReschedulesAtTheExtendedDeadline() async throws {
        let fx = try Self.makeFixture()
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let originalDeadline = try #require(fx.viewModel.restDeadline)
        fx.spy.clearEvents()

        fx.viewModel.handle(action: .extend)

        let extendedDeadline = try #require(fx.viewModel.restDeadline)
        #expect(abs(extendedDeadline.timeIntervalSince(originalDeadline) - 15) < 0.1)
        #expect(Self.removedIdentifiers(in: fx.spy.events).count == 1)
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()

        let events = fx.spy.events
        let removeIndex = try #require(events.firstIndex {
            if case .removed = $0 { return true }
            return false
        })
        let scheduleIndex = try #require(events.firstIndex {
            if case .scheduled = $0 { return true }
            return false
        })
        #expect(removeIndex < scheduleIndex)
        #expect(abs(try #require(Self.scheduledEvents(in: events).last).1.timeIntervalSince(extendedDeadline)) < 0.01)
        #expect(fx.spy.activeRequests.count == 1)
    }

    @Test
    func minusFifteenCancelsThenReschedulesAtTheShortenedDeadline() async throws {
        let fx = try Self.makeFixture()
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let originalDeadline = try #require(fx.viewModel.restDeadline)
        fx.spy.clearEvents()

        fx.viewModel.shortenRest()

        let shortenedDeadline = try #require(fx.viewModel.restDeadline)
        #expect(abs(shortenedDeadline.timeIntervalSince(originalDeadline) + 15) < 0.1)
        #expect(Self.removedIdentifiers(in: fx.spy.events).count == 1)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()

        let scheduled = try #require(Self.scheduledEvents(in: fx.spy.events).last)
        #expect(abs(scheduled.1.timeIntervalSince(shortenedDeadline)) < 0.01)
        #expect(fx.spy.activeRequests.count == 1)
    }

    @Test
    func repeatedAdjustmentsAllowOnlyTheLatestAuthorizationCallbackToSchedule() async throws {
        let fx = try Self.makeFixture()
        try Self.complete(fx.viewModel)
        fx.viewModel.handle(action: .extend)
        fx.viewModel.shortenRest()
        fx.viewModel.handle(action: .extend)
        let latestDeadline = try #require(fx.viewModel.restDeadline)
        #expect(fx.spy.pendingAuthorizationCount == 4)

        while fx.spy.pendingAuthorizationCount > 1 {
            fx.spy.resolveAuthorization(at: 0)
            await Self.flushMainActorTasks()
        }
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)

        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()

        let scheduled = Self.scheduledEvents(in: fx.spy.events)
        #expect(scheduled.count == 1)
        #expect(abs(try #require(scheduled.first).1.timeIntervalSince(latestDeadline)) < 0.01)
        #expect(fx.spy.activeRequests.count == 1)
    }

    @Test
    func finishingRestCancelsTheActiveNotification() async throws {
        let fx = try Self.makeFixture()
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        #expect(fx.spy.activeRequests.count == 1)
        fx.spy.clearEvents()

        try Self.complete(fx.viewModel)

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.spy.activeRequests.isEmpty)
        #expect(Self.removedIdentifiers(in: fx.spy.events).count == 1)
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
    }

    @Test
    func endingSessionDuringRestCancelsTheActiveNotification() async throws {
        let fx = try Self.makeFixture()
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        fx.spy.clearEvents()

        fx.viewModel.endSessionEarly()

        #expect(fx.viewModel.phase == .done)
        #expect(fx.spy.activeRequests.isEmpty)
        #expect(!Self.removedIdentifiers(in: fx.spy.events).isEmpty)
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
    }

    @Test
    func skippingRestCancelsTheActiveNotification() async throws {
        let fx = try Self.makeFixture(stepCount: 2)
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        fx.spy.clearEvents()

        fx.viewModel.handle(action: .skip)

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentStepIndex == 1)
        #expect(fx.spy.activeRequests.isEmpty)
        #expect(Self.removedIdentifiers(in: fx.spy.events).count == 1)
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
    }

    @Test
    func shorteningToZeroCancelsWithoutRescheduling() async throws {
        let fx = try Self.makeFixture(restSeconds: 5)
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        fx.spy.clearEvents()

        fx.viewModel.shortenRest()

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.restDeadline == nil)
        #expect(fx.spy.activeRequests.isEmpty)
        #expect(Self.removedIdentifiers(in: fx.spy.events).count == 1)
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
    }

    @Test
    func staleAuthorizationCallbackCannotScheduleOverANewerRest() async throws {
        let fx = try Self.makeFixture(setsPerStep: 3)
        try Self.complete(fx.viewModel)
        #expect(fx.spy.pendingAuthorizationCount == 1)
        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.phase == .rest)
        #expect(fx.viewModel.currentSetIndex == 1)
        #expect(fx.spy.pendingAuthorizationCount == 2)
        let newestDeadline = try #require(fx.viewModel.restDeadline)

        fx.spy.resolveAuthorization(at: 0)
        await Self.flushMainActorTasks()
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)

        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()

        let scheduled = Self.scheduledEvents(in: fx.spy.events)
        #expect(scheduled.count == 1)
        #expect(abs(try #require(scheduled.first).1.timeIntervalSince(newestDeadline)) < 0.01)
        #expect(fx.spy.activeRequests.count == 1)
    }

    /// −15 to zero is a manual end (#282): no attention check is asked for,
    /// so nothing is left to reach a new session.
    @Test
    func shorteningToZeroAsksNoAttentionCheckAndLeavesANewSessionAlone() async throws {
        let fx = try Self.makeFixture(restSeconds: 5, setsPerStep: 2)
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()

        fx.viewModel.shortenRest()
        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.spy.pendingAuthorizationCount == 0)
        #expect(!fx.viewModel.needsAttention)

        fx.viewModel.start(routine: fx.routine)
        #expect(fx.viewModel.phase == .exercise)
        await Self.flushMainActorTasks()

        #expect(!fx.viewModel.needsAttention)
    }

    @Test
    func staleScheduleCompletionCannotCancelANewerRestNotification() async throws {
        let fx = try Self.makeFixture(setsPerStep: 3)
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        #expect(fx.spy.pendingScheduleCompletionCount == 1)

        try Self.complete(fx.viewModel)
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let newestDeadline = try #require(fx.viewModel.restDeadline)
        #expect(fx.spy.pendingScheduleCompletionCount == 2)
        #expect(fx.spy.activeRequests.count == 1)

        fx.spy.resolveScheduleCompletion(at: 0)
        await Self.flushMainActorTasks()

        #expect(fx.spy.activeRequests.isEmpty)
        #expect(fx.spy.pendingAuthorizationCount == 1)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()

        #expect(fx.spy.activeRequests.count == 1)
        #expect(abs(try #require(fx.spy.activeRequests.values.first).timeIntervalSince(newestDeadline)) < 0.01)
    }

    @Test
    func foregroundWithFutureDeadlineCancelsThenReschedulesLatestNotification() async throws {
        let fx = try Self.makeFixture()
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        fx.spy.clearEvents()

        fx.viewModel.appDidBecomeActive()

        #expect(Self.removedIdentifiers(in: fx.spy.events).count == 1)
        #expect(fx.spy.pendingAuthorizationCount == 1)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()

        #expect(Self.scheduledEvents(in: fx.spy.events).count == 1)
        #expect(fx.spy.activeRequests.count == 1)
    }

    /// The deadline passed while the app was away: the state machine moves
    /// on, but the request is the system's — not taken back, not re-added.
    @Test
    func foregroundWithExpiredDeadlineAdvancesWithoutCancellingOrRescheduling() throws {
        let clock = TestClock()
        let lifecycle = NotificationCenter()
        var sounds = 0
        let fx = try Self.makeFixture(restSeconds: 1, clock: clock, lifecycle: lifecycle, feedback: { sounds += 1 })
        try Self.complete(fx.viewModel)
        lifecycle.post(name: UIApplication.willResignActiveNotification, object: nil)
        clock.now += 1.05
        fx.spy.clearEvents()
        lifecycle.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        fx.viewModel.appDidBecomeActive()

        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.restDeadline == nil)
        #expect(Self.removedIdentifiers(in: fx.spy.events).isEmpty)
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
        #expect(sounds == 0)
    }

    // MARK: - With the production NotificationManager (#272)

    /// Lets the Runner's and the manager's main-actor hops run.
    private static func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    private static func runnerIdentifier(_ fx: Fixture) throws -> String {
        "rest.\(try #require(fx.viewModel.sessionId).uuidString)"
    }

    /// The Runner's deadlines carry fractions of a second; a trigger holds
    /// whole seconds, truncated.
    private static func isTrigger(_ date: Date?, for deadline: Date?) -> Bool {
        guard let date, let deadline else { return false }
        let gap = deadline.timeIntervalSince(date)
        return gap >= 0 && gap < 1
    }

    @Test
    func runnerAdjustmentsAnsweredNewestFirstLeaveOnlyTheFinalDeadline() async throws {
        let center = ControlledNotificationCenter()
        let fx = try Self.makeFixture(restSeconds: 120, notificationManager: NotificationManager(center: center))
        try Self.complete(fx.viewModel)
        await Self.settle()
        fx.viewModel.handle(action: .extend)
        await Self.settle()
        fx.viewModel.handle(action: .extend)
        await Self.settle()
        fx.viewModel.shortenRest()
        await Self.settle()
        #expect(center.held.count == 4)
        while !center.held.isEmpty {
            center.complete(center.held.count - 1)
            await Self.settle()
        }
        let id = try Self.runnerIdentifier(fx)
        #expect(center.pending.count == 1)
        #expect(Self.isTrigger(center.pendingDate(id), for: fx.viewModel.restDeadline))
    }

    @Test
    func runnerRestEndedWhileItsAddIsInFlightLeavesNothing() async throws {
        let center = ControlledNotificationCenter()
        let fx = try Self.makeFixture(notificationManager: NotificationManager(center: center))
        try Self.complete(fx.viewModel)
        await Self.settle()
        #expect(center.held.count == 1)
        try Self.complete(fx.viewModel)                                    // 休憩終了
        #expect(fx.viewModel.phase == .exercise)
        while !center.held.isEmpty {
            center.complete(0)
            await Self.settle()
        }
        #expect(center.pending.isEmpty)
    }

    @Test
    func runnersNextRestKeepsItsNotificationWhenThePreviousAddAnswersLate() async throws {
        let center = ControlledNotificationCenter()
        let fx = try Self.makeFixture(notificationManager: NotificationManager(center: center))
        try Self.complete(fx.viewModel)                                    // rest 1
        await Self.settle()
        try Self.complete(fx.viewModel)                                    // 休憩終了
        try Self.complete(fx.viewModel)                                    // rest 2
        await Self.settle()
        #expect(fx.viewModel.phase == .rest)
        center.complete(center.held.count - 1)                             // rest 2's add
        await Self.settle()
        center.complete(0)                                                 // rest 1's, late
        await Self.settle()
        while !center.held.isEmpty {
            center.complete(0)
            await Self.settle()
        }
        let id = try Self.runnerIdentifier(fx)
        #expect(center.pending.count == 1)
        #expect(Self.isTrigger(center.pendingDate(id), for: fx.viewModel.restDeadline))
    }

    /// −15 to zero is a manual end: the request is taken back, even an add
    /// that answers late, and Free Workout's is left alone.
    @Test
    func runnersNaturalEndTakesItsNotificationBackOnceAndLeavesFreeWorkoutsAlone() async throws {
        let center = ControlledNotificationCenter()
        let manager = NotificationManager(center: center)
        let fx = try Self.makeFixture(restSeconds: 15, notificationManager: manager)
        let store = RestTimerStore(notifications: manager, notificationsEnabled: { true }, now: Date.init,
                                   lifecycle: NotificationCenter(), initiallyActive: true, expiryFeedback: {},
                                   scheduleExpiry: { _, _ in })
        let free = UUID()
        _ = try #require(store.start(sessionId: free, ownerAccountID: nil, grant: nil, seconds: 120))
        await Self.settle()
        center.complete(0)                                                 // Free Workout's, stored
        await Self.settle()
        try Self.complete(fx.viewModel)
        await Self.settle()
        #expect(fx.viewModel.phase == .rest)
        #expect(center.held.count == 1)                                    // the Runner's, still in flight
        let setIndex = fx.viewModel.currentSetIndex
        fx.viewModel.shortenRest()                                         // reaches the end
        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.restDeadline == nil)
        #expect(fx.viewModel.currentSetIndex == setIndex + 1)              // advanced once
        var answers = 0
        while !center.held.isEmpty && answers < 20 {
            center.complete(0)                                             // the Runner's add, late
            answers += 1
            await Self.settle()
        }
        #expect(answers < 20)
        let freeId = RestTimerStore.notificationIdentifier(for: free)
        #expect(Set(center.pending.keys) == [freeId])
        #expect(fx.viewModel.phase == .exercise)
    }

    @Test
    func runnerAndFreeWorkoutNeverTakeEachOthersNotification() async throws {
        let center = ControlledNotificationCenter()
        let manager = NotificationManager(center: center)
        let fx = try Self.makeFixture(notificationManager: manager)
        let store = RestTimerStore(notifications: manager, notificationsEnabled: { true }, now: Date.init,
                                   lifecycle: NotificationCenter(), initiallyActive: true, expiryFeedback: {},
                                   scheduleExpiry: { _, _ in })
        let free = UUID()
        try Self.complete(fx.viewModel)
        let token = try #require(store.start(sessionId: free, ownerAccountID: nil, grant: nil, seconds: 120))
        await Self.settle()
        while !center.held.isEmpty {
            center.complete(0)
            await Self.settle()
        }
        let runner = try Self.runnerIdentifier(fx)
        let freeId = RestTimerStore.notificationIdentifier(for: free)
        #expect(Set(center.pending.keys) == [runner, freeId])
        #expect(store.finish(sessionId: free, token: token))               // Free Workout's end
        #expect(Set(center.pending.keys) == [runner])
        _ = try #require(store.start(sessionId: free, ownerAccountID: nil, grant: nil, seconds: 120))
        await Self.settle()
        center.complete(0)
        await Self.settle()
        try Self.complete(fx.viewModel)                                    // the Runner's end
        #expect(Set(center.pending.keys) == [freeId])
        manager.removeAllPending()                                         // Settings off: all, by design
        #expect(center.pending.isEmpty)
    }

    // MARK: - The notification setting (PR-C)

    private static func runnerRest(_ fx: Fixture) async throws -> (id: String, deadline: Date) {
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let id = "rest.\(try #require(fx.viewModel.sessionId).uuidString)"
        return (id, try #require(fx.viewModel.restDeadline))
    }

    @Test
    func offTakesTheRunnersRequestBackAndLeavesTheRestRunning() async throws {
        let fx = try Self.makeFixture()
        let rest = try await Self.runnerRest(fx)
        let setIndex = fx.viewModel.currentSetIndex
        #expect(fx.spy.activeRequests[rest.id] != nil)
        fx.viewModel.settings.notificationsEnabled = false
        #expect(fx.spy.activeRequests[rest.id] == nil)
        #expect(fx.viewModel.phase == .rest)
        #expect(fx.viewModel.restDeadline == rest.deadline)
        #expect(fx.viewModel.currentSetIndex == setIndex)
    }

    @Test
    func onPutsTheRunnersRequestBackAtTheSameDeadline() async throws {
        let fx = try Self.makeFixture()
        let rest = try await Self.runnerRest(fx)
        fx.viewModel.settings.notificationsEnabled = false
        fx.spy.clearEvents()
        fx.viewModel.settings.notificationsEnabled = true
        #expect(fx.spy.pendingAuthorizationCount == 1)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let scheduled = Self.scheduledEvents(in: fx.spy.events)
        #expect(scheduled.count == 1)
        #expect(scheduled.first?.0 == rest.id)
        #expect(scheduled.first?.1 == rest.deadline)
        #expect(fx.viewModel.restDeadline == rest.deadline)
        #expect(fx.viewModel.phase == .rest)
    }

    /// #287: the notification carries the end sound, so turning the sound
    /// on or off mid-rest re-adds the request at the same deadline, without
    /// restarting or extending the rest.
    @Test(arguments: [true, false])
    func changingTheEndSoundReAddsTheRunnersRequestAtTheSameDeadline(soundOn: Bool) async throws {
        let fx = try Self.makeFixture()
        fx.viewModel.settings.soundEnabled = !soundOn
        let rest = try await Self.runnerRest(fx)
        let setIndex = fx.viewModel.currentSetIndex
        fx.spy.clearEvents()
        fx.viewModel.settings.soundEnabled = soundOn
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let scheduled = Self.scheduledEvents(in: fx.spy.events)
        #expect(scheduled.count == 1)
        #expect(scheduled.first?.0 == rest.id)
        #expect(scheduled.first?.1 == rest.deadline)
        #expect(fx.viewModel.restDeadline == rest.deadline)
        #expect(fx.viewModel.phase == .rest)
        #expect(fx.viewModel.currentSetIndex == setIndex)
        // Setting the same value again is not a change: nothing is re-added.
        fx.spy.clearEvents()
        fx.viewModel.settings.soundEnabled = soundOn
        #expect(fx.spy.events.isEmpty)
    }

    @Test
    func changingTheEndSoundWithNotificationsOffSchedulesNothing() async throws {
        let fx = try Self.makeFixture(notificationsEnabled: false)
        try Self.complete(fx.viewModel)
        await Self.flushMainActorTasks()
        let deadline = fx.viewModel.restDeadline
        fx.spy.clearEvents()
        fx.viewModel.settings.soundEnabled.toggle()
        await Self.flushMainActorTasks()
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
        #expect(fx.viewModel.restDeadline == deadline)
        #expect(fx.viewModel.phase == .rest)
    }

    @Test(arguments: [false, true])
    func anAuthorizationAnswerFromBeforeTheChangeSchedulesNothing(endsOn: Bool) async throws {
        let fx = try Self.makeFixture()
        try Self.complete(fx.viewModel)                                     // answer #0 held
        fx.viewModel.settings.notificationsEnabled = false
        if endsOn { fx.viewModel.settings.notificationsEnabled = true }    // answer #1: the current one
        fx.spy.clearEvents()
        fx.spy.resolveAuthorization(at: 0)                                  // the old one, setting on or not
        await Self.flushMainActorTasks()
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
        while fx.spy.pendingAuthorizationCount > 0 {
            fx.spy.resolveAuthorization()
            await Self.flushMainActorTasks()
        }
        #expect(Self.scheduledEvents(in: fx.spy.events).count == (endsOn ? 1 : 0))
        #expect(fx.spy.activeRequests.isEmpty == !endsOn)
    }

    @Test(arguments: [false, true])
    func anAddOnItsWayWhenTheSettingChangesLeavesTheCurrentAnswer(endsOn: Bool) async throws {
        let center = ControlledNotificationCenter()
        let manager = NotificationManager(center: center)
        let fx = try Self.makeFixture(notificationManager: manager)
        try Self.complete(fx.viewModel)
        await Self.settle()
        #expect(center.held.count == 1)                                     // added, not answered
        let deadline = try #require(fx.viewModel.restDeadline)
        let id = try Self.runnerIdentifier(fx)
        fx.viewModel.settings.notificationsEnabled = false
        if endsOn { fx.viewModel.settings.notificationsEnabled = true }
        await Self.settle()
        center.complete(0)                                                  // the old add lands late
        await Self.settle()
        while !center.held.isEmpty { center.complete(0); await Self.settle() }
        #expect((center.pending[id] != nil) == endsOn)
        if endsOn { #expect(RestTimerStore.trigger(of: try #require(center.pending[id]), matches: deadline)) }
        #expect(fx.viewModel.restDeadline == deadline)
        #expect(fx.viewModel.phase == .rest)
    }

    @Test
    func theRunnersSettingChangeLeavesFreeWorkoutsRequestAlone() async throws {
        let center = ControlledNotificationCenter()
        let manager = NotificationManager(center: center)
        let fx = try Self.makeFixture(notificationManager: manager)
        let store = RestTimerStore(notifications: manager, notificationsEnabled: { true }, now: Date.init,
                                   lifecycle: NotificationCenter(), initiallyActive: true, expiryFeedback: {},
                                   scheduleExpiry: { _, _ in })
        let free = UUID()
        try Self.complete(fx.viewModel)
        _ = try #require(store.start(sessionId: free, ownerAccountID: nil, grant: nil, seconds: 120))
        await Self.settle()
        while !center.held.isEmpty { center.complete(0); await Self.settle() }
        let freeId = RestTimerStore.notificationIdentifier(for: free)
        fx.viewModel.settings.notificationsEnabled = false                 // the Runner hears it, and only its own
        #expect(Set(center.pending.keys) == [freeId])
        #expect(store.rest?.sessionId == free)
    }

    @Test
    func settingTheSameValueAgainIsNotAChange() {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.settings.\(UUID().uuidString)")!)
        var posts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .restNotificationPreferenceDidChange, object: settings, queue: nil
        ) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        settings.notificationsEnabled = false                              // already off
        #expect(posts == 0)
        settings.notificationsEnabled = true
        settings.notificationsEnabled = true
        #expect(posts == 1)
        settings.notificationsEnabled = false
        settings.notificationsEnabled = true
        settings.notificationsEnabled = false
        #expect(posts == 4)                                                 // each change, none coalesced
    }

    // MARK: - Natural end vs manual end (#282)

    private final class Counter { var value = 0 }

    /// A rest scheduled and stored with the spy, at its deadline.
    private static func naturalEndFixture(
        notificationsEnabled: Bool = true,
        status: UNAuthorizationStatus = .authorized,
        clock: TestClock,
        lifecycle: NotificationCenter,
        sounds: Counter
    ) async throws -> (Fixture, Date) {
        let fx = try makeFixture(restSeconds: 60, clock: clock, lifecycle: lifecycle,
                                 notificationsEnabled: notificationsEnabled, feedback: { sounds.value += 1 })
        try complete(fx.viewModel)
        if notificationsEnabled {
            fx.spy.resolveAuthorization(with: status)
            await flushMainActorTasks()
            if status == .authorized { fx.spy.resolveScheduleCompletion() }
            await flushMainActorTasks()
        }
        let deadline = try #require(fx.viewModel.restDeadline)
        fx.spy.clearEvents()
        return (fx, deadline)
    }

    @Test
    func aForegroundNaturalEndSoundsOnceAndLeavesTheRequest() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let (fx, deadline) = try await Self.naturalEndFixture(clock: clock, lifecycle: lifecycle, sounds: sounds)
        let id = try Self.runnerIdentifier(fx)
        let setIndex = fx.viewModel.currentSetIndex
        clock.now = deadline
        fx.viewModel.tick()
        fx.viewModel.tick()                                                // the same end again
        fx.viewModel.appDidBecomeActive()                                  // and a lifecycle callback
        #expect(sounds.value == 1)
        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentSetIndex == setIndex + 1)
        #expect(Self.removedIdentifiers(in: fx.spy.events).isEmpty)
        #expect(fx.spy.activeRequests[id] == deadline)
    }

    /// The app's sound does not depend on the notification setting or the
    /// permission: off and denied sound just the same.
    @Test(arguments: [false, true])
    func aForegroundNaturalEndSoundsWithNotificationsOffOrDenied(denied: Bool) async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let (fx, deadline) = try await Self.naturalEndFixture(
            notificationsEnabled: denied, status: .denied, clock: clock, lifecycle: lifecycle, sounds: sounds)
        clock.now = deadline.addingTimeInterval(0.1)
        fx.viewModel.tick()
        #expect(sounds.value == 1)
        #expect(fx.viewModel.phase == .exercise)
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
    }

    /// Inactive (the timer still runs) or background: the end is the
    /// notification's. Nothing sounds, nothing is taken back, even when the
    /// tick and the return to the foreground both see it.
    @Test(arguments: [false, true])
    func anEndWhileAwayIsTheNotifications(background: Bool) async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let (fx, deadline) = try await Self.naturalEndFixture(clock: clock, lifecycle: lifecycle, sounds: sounds)
        let id = try Self.runnerIdentifier(fx)
        let setIndex = fx.viewModel.currentSetIndex
        lifecycle.post(name: UIApplication.willResignActiveNotification, object: nil)
        clock.now = deadline.addingTimeInterval(background ? 600 : 0.5)
        if !background { fx.viewModel.tick() }                            // inactive: the timer fires
        lifecycle.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        fx.viewModel.tick()
        fx.viewModel.appDidBecomeActive()
        fx.viewModel.tick()
        #expect(sounds.value == 0)
        #expect(fx.viewModel.phase == .exercise)
        #expect(fx.viewModel.currentSetIndex == setIndex + 1)
        #expect(Self.removedIdentifiers(in: fx.spy.events).isEmpty)
        #expect(fx.spy.activeRequests[id] == deadline)
    }

    /// Active all along but the tick came late (main thread busy): past the
    /// same tolerance as Free Workout, it stays quiet.
    @Test
    func aLateTickPastTheToleranceSoundsNothing() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let (fx, deadline) = try await Self.naturalEndFixture(clock: clock, lifecycle: lifecycle, sounds: sounds)
        clock.now = deadline.addingTimeInterval(RestTimerStore.expiryFeedbackTolerance + 1)
        fx.viewModel.tick()
        #expect(sounds.value == 0)
        #expect(fx.viewModel.phase == .exercise)
    }

    enum ManualEnd: CaseIterable { case finishButton, shortenToZero, endSession, skip, scopeChange }

    /// Every manual end takes the request back once and never sounds.
    @Test(arguments: ManualEnd.allCases)
    func aManualEndTakesTheRequestBackAndSoundsNothing(end: ManualEnd) async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let (fx, _) = try await Self.naturalEndFixture(clock: clock, lifecycle: lifecycle, sounds: sounds)
        let id = try Self.runnerIdentifier(fx)
        clock.now += 50
        switch end {
        case .finishButton: try Self.complete(fx.viewModel)
        case .shortenToZero: fx.viewModel.shortenRest()
        case .endSession: fx.viewModel.endSessionEarly()
        case .skip: fx.viewModel.handle(action: .skip)
        case .scopeChange: fx.viewModel.applyScope(.account(UUID()))
        }
        fx.viewModel.tick()
        #expect(fx.viewModel.phase != .rest)
        #expect(Set(Self.removedIdentifiers(in: fx.spy.events)) == [id])
        #expect(fx.spy.activeRequests[id] == nil)
        #expect(sounds.value == 0)
    }

    @Test
    func anAuthorizationAnswerAfterTheNaturalEndSchedulesNothing() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let fx = try Self.makeFixture(restSeconds: 60, clock: clock, lifecycle: lifecycle, feedback: { sounds.value += 1 })
        try Self.complete(fx.viewModel)
        let deadline = try #require(fx.viewModel.restDeadline)
        clock.now = deadline.addingTimeInterval(-0.5)
        fx.spy.resolveAuthorization()                                      // just before the deadline...
        clock.now = deadline
        fx.viewModel.tick()                                                // ...the end lands first
        await Self.flushMainActorTasks()
        #expect(Self.scheduledEvents(in: fx.spy.events).isEmpty)
        #expect(sounds.value == 1)
    }

    /// An add on its way at the natural end lands and stays: the system may
    /// still deliver it.
    @Test
    func anAddAnsweredAfterTheNaturalEndIsLeftInPlace() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let fx = try Self.makeFixture(restSeconds: 60, clock: clock, lifecycle: lifecycle, feedback: { sounds.value += 1 })
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let id = try Self.runnerIdentifier(fx)
        let deadline = try #require(fx.viewModel.restDeadline)
        clock.now = deadline
        fx.viewModel.tick()
        fx.spy.clearEvents()
        fx.spy.resolveScheduleCompletion()
        await Self.flushMainActorTasks()
        #expect(Self.removedIdentifiers(in: fx.spy.events).isEmpty)
        #expect(fx.spy.activeRequests[id] == deadline)
    }

    /// After a natural end, the next rest owns the identifier: the old add's
    /// late answer cannot take the new request back.
    @Test
    func theNextRestKeepsItsRequestWhenTheNaturallyEndedAddAnswersLate() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let fx = try Self.makeFixture(restSeconds: 60, clock: clock, lifecycle: lifecycle, feedback: { sounds.value += 1 })
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let id = try Self.runnerIdentifier(fx)
        clock.now = try #require(fx.viewModel.restDeadline)
        fx.viewModel.tick()                                                // rest 1 ends naturally
        try Self.complete(fx.viewModel)                                    // rest 2
        let second = try #require(fx.viewModel.restDeadline)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        fx.spy.resolveScheduleCompletion(at: 1)                            // rest 2's add
        await Self.flushMainActorTasks()
        fx.spy.resolveScheduleCompletion()                                 // rest 1's, late
        await Self.flushMainActorTasks()
        while fx.spy.pendingAuthorizationCount > 0 {
            fx.spy.resolveAuthorization()
            await Self.flushMainActorTasks()
        }
        while fx.spy.pendingScheduleCompletionCount > 0 {
            fx.spy.resolveScheduleCompletion()
            await Self.flushMainActorTasks()
        }
        #expect(fx.spy.activeRequests[id] == second)
        #expect(fx.viewModel.phase == .rest)
    }

    /// Off after the natural end does nothing to the Runner (it is not
    /// resting); on adds nothing for the ended rest.
    @Test
    func offAndOnAfterTheNaturalEndChangeNothing() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let (fx, deadline) = try await Self.naturalEndFixture(clock: clock, lifecycle: lifecycle, sounds: sounds)
        let id = try Self.runnerIdentifier(fx)
        clock.now = deadline
        fx.viewModel.tick()
        fx.viewModel.settings.notificationsEnabled = false
        fx.viewModel.settings.notificationsEnabled = true
        await Self.flushMainActorTasks()
        #expect(fx.spy.events.isEmpty)
        #expect(fx.spy.activeRequests[id] == deadline)
        #expect(sounds.value == 1)
    }

    /// +15 then −15 lands back on the first deadline (A → B → A): only the
    /// latest authorization may schedule, and the end at A sounds once.
    @Test
    func backToTheSameDeadlineThenTheNaturalEndSchedulesAndSoundsOnce() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let fx = try Self.makeFixture(restSeconds: 60, clock: clock, lifecycle: lifecycle, feedback: { sounds.value += 1 })
        try Self.complete(fx.viewModel)
        let a = try #require(fx.viewModel.restDeadline)
        fx.viewModel.handle(action: .extend)
        fx.viewModel.shortenRest()
        #expect(fx.viewModel.restDeadline == a)
        #expect(fx.spy.pendingAuthorizationCount == 3)
        for _ in 0..<3 {
            fx.spy.resolveAuthorization()
            await Self.flushMainActorTasks()
        }
        #expect(Self.scheduledEvents(in: fx.spy.events).count == 1)
        clock.now = a
        fx.viewModel.tick()
        #expect(sounds.value == 1)
    }

    /// A saved rest that ran out before the relaunch moves the state machine
    /// on without taking the request back or sounding.
    @Test
    func aRestoredExpiredRestAdvancesQuietlyAndKeepsTheRequest() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let (fx, deadline) = try await Self.naturalEndFixture(clock: clock, lifecycle: lifecycle, sounds: sounds)
        let setIndex = fx.viewModel.currentSetIndex
        clock.now = deadline.addingTimeInterval(120)
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.runner.relaunch.\(UUID().uuidString)")!)
        settings.notificationsEnabled = true
        let spy = RunnerNotificationManagerSpy()
        let resumed = RunnerViewModel(settings: settings, notificationManager: spy, now: { clock.now },
                                      lifecycle: lifecycle, initiallyActive: true, expiryFeedback: { sounds.value += 1 })
        resumed.configure(modelContext: fx.context)
        #expect(resumed.phase == .exercise)
        #expect(resumed.currentSetIndex == setIndex + 1)
        #expect(spy.events.isEmpty)
        #expect(sounds.value == 0)
        RunnerPersistence.clear()
    }

    /// The last rest running out completes the workout. That completion is
    /// the natural end's, so the request stays (foreground: it also sounds
    /// once; away: it is the notification's alone).
    @Test(arguments: [false, true])
    func theLastRestRunningOutKeepsItsRequest(away: Bool) async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let fx = try Self.makeFixture(restSeconds: 60, setsPerStep: 1, clock: clock, lifecycle: lifecycle,
                                      feedback: { sounds.value += 1 })
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        fx.spy.resolveScheduleCompletion()
        await Self.flushMainActorTasks()
        let id = try Self.runnerIdentifier(fx)
        let deadline = try #require(fx.viewModel.restDeadline)
        fx.spy.clearEvents()
        if away { lifecycle.post(name: UIApplication.willResignActiveNotification, object: nil) }
        clock.now = deadline.addingTimeInterval(away ? 300 : 0)
        fx.viewModel.tick()
        #expect(fx.viewModel.phase == .done)
        #expect(fx.viewModel.completion != nil)
        #expect(Self.removedIdentifiers(in: fx.spy.events).isEmpty)
        #expect(fx.spy.activeRequests[id] == deadline)
        #expect(sounds.value == (away ? 0 : 1))
    }

    /// An add on its way when the last rest runs out still lands; ending the
    /// workout early instead takes it back.
    @Test(arguments: [false, true])
    func aLateAddAfterTheWorkoutEndsStaysOnlyForTheNaturalEnd(endedEarly: Bool) async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let fx = try Self.makeFixture(restSeconds: 60, setsPerStep: 1, clock: clock, lifecycle: lifecycle,
                                      feedback: { sounds.value += 1 })
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let id = try Self.runnerIdentifier(fx)
        let deadline = try #require(fx.viewModel.restDeadline)
        if endedEarly {
            fx.viewModel.endSessionEarly()
        } else {
            clock.now = deadline
            fx.viewModel.tick()
        }
        #expect(fx.viewModel.phase == .done)
        fx.spy.resolveScheduleCompletion()
        await Self.flushMainActorTasks()
        #expect(fx.spy.activeRequests[id] == (endedEarly ? nil : deadline))
        #expect(fx.spy.pendingAuthorizationCount == 0)
    }

    /// Turned off after the natural end, an add that lands late is taken
    /// back: off means no request.
    @Test
    func aLateAddAfterTurningOffIsTakenBack() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let fx = try Self.makeFixture(restSeconds: 60, clock: clock, lifecycle: lifecycle, feedback: { sounds.value += 1 })
        try Self.complete(fx.viewModel)
        fx.spy.resolveAuthorization()
        await Self.flushMainActorTasks()
        let id = try Self.runnerIdentifier(fx)
        clock.now = try #require(fx.viewModel.restDeadline)
        fx.viewModel.tick()
        fx.viewModel.settings.notificationsEnabled = false
        fx.spy.resolveScheduleCompletion()
        await Self.flushMainActorTasks()
        #expect(fx.spy.activeRequests[id] == nil)
        #expect(fx.spy.pendingAuthorizationCount == 0)
    }

    /// Two rests that happen to end at the same instant each sound once.
    @Test
    func aNextRestWithTheSameDeadlineStillSounds() async throws {
        let clock = TestClock(), lifecycle = NotificationCenter(), sounds = Counter()
        let fx = try Self.makeFixture(restSeconds: 60, clock: clock, lifecycle: lifecycle, feedback: { sounds.value += 1 })
        try Self.complete(fx.viewModel)
        let first = try #require(fx.viewModel.restDeadline)
        clock.now = first
        fx.viewModel.tick()
        #expect(sounds.value == 1)
        clock.now = first.addingTimeInterval(-60)                          // the same deadline again
        try Self.complete(fx.viewModel)
        #expect(fx.viewModel.restDeadline == first)
        clock.now = first
        fx.viewModel.tick()
        #expect(sounds.value == 2)
    }
}

// MARK: - #287: the rest-end chime

/// The rest-end chime is bundled, short and the format a notification can
/// play; the rest notification carries it only while the end sound is on.
@MainActor
@Suite(.serialized)
struct RestEndSoundTests {
    @Test func theChimeIsBundledAndShortEnoughForANotification() throws {
        let url = try #require(Bundle.main.url(forResource: "RestEnd", withExtension: "caf"))
        let file = try AVAudioFile(forReading: url)
        let seconds = Double(file.length) / file.processingFormat.sampleRate
        #expect(seconds >= 0.3 && seconds <= 1.0)
        #expect(SoundHapticManager.restEndSoundFileName == url.lastPathComponent)
    }

    @Test func theNotificationSoundFollowsTheEndSoundSwitch() {
        #expect(SoundHapticManager.restNotificationSound(soundEnabled: true)
                == UNNotificationSound(named: UNNotificationSoundName("RestEnd.caf")))
        #expect(SoundHapticManager.restNotificationSound(soundEnabled: false) == nil)
    }

    /// One chime and one vibration per natural end, each behind its own
    /// switch; never a second method firing alongside.
    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func aNaturalEndPlaysWhatTheSwitchesAllow(sound: Bool, haptics: Bool) throws {
        let chime = try #require(SoundHapticManager.loadedRestEndSoundID)
        var played: [SystemSoundID] = []
        SoundHapticManager.playRestEndFeedback(soundEnabled: sound, hapticsEnabled: haptics) { played.append($0) }
        var expected: [SystemSoundID] = []
        if sound { expected.append(chime) }
        if haptics { expected.append(kSystemSoundID_Vibrate) }
        #expect(played == expected)
    }

    @Test func theStatusNamesWhatIOSHasTurnedOff() {
        let all = RestNotificationDelivery()
        #expect(RestNotificationDelivery.statusText(status: .authorized, delivery: all)
                == "許可されています。休憩終了をローカル通知で知らせます。")
        let text = RestNotificationDelivery.statusText(
            status: .authorized, delivery: RestNotificationDelivery(lockScreen: false, alert: true, sound: false))
        #expect(text.contains("ロック画面・サウンドがオフ"))
        #expect(!text.contains("バナー"))
        #expect(RestNotificationDelivery.statusText(status: .denied, delivery: all)
                == "iOS の設定アプリで通知を許可してください。")
    }

    @Test(arguments: [nil, true, false] as [Bool?])
    func theScheduledRestNotificationUsesTheSavedSwitch(saved: Bool?) throws {
        let defaults = UserDefaults.standard
        let key = "settings.soundEnabled"
        let previous = defaults.object(forKey: key)
        defer { previous == nil ? defaults.removeObject(forKey: key) : defaults.set(previous, forKey: key) }
        if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) }

        let center = ControlledNotificationCenter()
        NotificationManager(center: center).scheduleRestNotification(
            deadline: Date().addingTimeInterval(90), identifier: "rest-sound-test", result: { _ in })
        let request = try #require(center.held.last?.request)
        // Unset means a user who never touched the switch: on, as Settings shows it.
        let expected = (saved ?? true) ? UNNotificationSound(named: UNNotificationSoundName("RestEnd.caf")) : nil
        #expect(request.content.sound == expected)
    }
}

// MARK: - #287: the one-time notification card

@MainActor
struct RestNotificationPrimerTests {
    private static func defaults() -> UserDefaults {
        UserDefaults(suiteName: "test.primer.\(UUID().uuidString)")!
    }

    @Test func offeredOnlyBeforeAnyDecision() {
        let fresh = Self.defaults()
        #expect(RestNotificationPrimer.shouldOffer(status: .notDetermined, defaults: fresh, arguments: []))
        for status in [UNAuthorizationStatus.authorized, .denied, .provisional] {
            #expect(!RestNotificationPrimer.shouldOffer(status: status, defaults: fresh, arguments: []))
        }
        // An existing user who turned the switch off (or on) decided already.
        let explicitOff = Self.defaults()
        explicitOff.set(false, forKey: "settings.notificationsEnabled")
        #expect(!RestNotificationPrimer.shouldOffer(status: .notDetermined, defaults: explicitOff, arguments: []))
        // Other UI tests never see it; its own test does.
        #expect(!RestNotificationPrimer.shouldOffer(status: .notDetermined, defaults: fresh,
                                                    arguments: ["-pulsecue-ui-test-quick-plan-flow"]))
        #expect(RestNotificationPrimer.shouldOffer(status: .notDetermined, defaults: fresh,
                                                   arguments: ["-pulsecue-ui-test-quick-plan-flow",
                                                               RestNotificationPrimer.uiTestArgument]))
    }

    @Test(arguments: [true, false])
    func enablingFollowsIOSsAnswerAndIsAskedOnce(granted: Bool) {
        let defaults = Self.defaults()
        let settings = SettingsStore(defaults: defaults)
        var requests = 0
        var finished = false
        RestNotificationPrimer.enable(settings: settings, defaults: defaults,
                                      request: { answer in requests += 1; answer(granted) },
                                      done: { finished = true })
        #expect(requests == 1)
        #expect(finished)
        #expect(settings.notificationsEnabled == granted)
        #expect(!RestNotificationPrimer.shouldOffer(status: .notDetermined, defaults: defaults, arguments: []))
    }

    @Test func laterKeepsTheSwitchUntouchedAndStopsAsking() {
        let defaults = Self.defaults()
        RestNotificationPrimer.later(defaults: defaults)
        #expect(defaults.object(forKey: "settings.notificationsEnabled") == nil)
        #expect(SettingsStore(defaults: defaults).notificationsEnabled == false)
        #expect(!RestNotificationPrimer.shouldOffer(status: .notDetermined, defaults: defaults, arguments: []))
    }
}
