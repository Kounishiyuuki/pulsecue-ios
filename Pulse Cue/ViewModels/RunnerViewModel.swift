//
//  RunnerViewModel.swift
//  Pulse Cue
//
//  Created by Codex.
//

import Foundation
import SwiftData
import Combine
import UIKit
import UserNotifications

@MainActor
final class RunnerViewModel: ObservableObject {
    struct CompleteContext: Equatable {
        fileprivate let sessionId: UUID
        fileprivate let phase: RunnerPhase
        fileprivate let stepId: UUID
        fileprivate let stepIndex: Int
        fileprivate let setIndex: Int
        fileprivate let dropResultId: UUID?
        fileprivate let generation: UInt
    }

    /// The drop on screen: the working set it drops from, the id its result
    /// is written under (chosen up front, see `RunnerPersistentState`), and
    /// its number among that set's drops.
    struct DropEntry: Equatable {
        let parentResultId: UUID
        let resultId: UUID
        let number: Int
        /// The working set's number, for "セット 2のドロップ1".
        let setNumber: Int
    }

    @Published private(set) var phase: RunnerPhase = .done
    @Published private(set) var currentStepIndex: Int = 0
    @Published private(set) var currentSetIndex: Int = 0
    @Published private(set) var currentReps: Int = 0
    /// Load for the set on screen, in kg; `nil` = not entered. Transient until
    /// Complete writes it to that set's `StepResult.weightKg`, which is the
    /// truth. Carried to the next set of the same exercise as a starting value.
    @Published private(set) var currentWeightKg: Double?
    /// Duration typed for the timed set on screen. Like the load: empty for
    /// every new set (no fake default), written to
    /// `StepResult.actualDurationSeconds` by Complete, and restored after a
    /// relaunch onto the same step and set, invalid entries included.
    @Published private(set) var currentDuration = DurationEntry()
    @Published private(set) var restDeadline: Date?
    @Published private(set) var remainingSeconds: Int = 0
    @Published var needsAttention: Bool = false
    @Published private(set) var sessionId: UUID?
    @Published private(set) var routineId: UUID?
    @Published private(set) var isConfigured: Bool = false
    /// The current exercise's last completed performance and a conservative
    /// reps target, derived read-only from History. Recomputed only on
    /// exercise change (see `refreshExerciseInsight`), never per rest tick.
    @Published private(set) var previousPerformance: PreviousPerformance?
    /// For a timed exercise: when it was last done. Shown as "実施済み".
    @Published private(set) var previousTimedPerformance: PreviousTimedPerformance?
    @Published private(set) var progression: ProgressionSuggestion?
    /// Non-nil only between a *completed* finish and the user dismissing the
    /// Workout Completion screen. Purely presentational: the session it
    /// describes is already finalized, so nothing here re-writes History.
    /// An abandoned session (quit) never produces one.
    @Published private(set) var completion: WorkoutCompletionSummary?
    /// A workout that finished (its last set or rest done) after running
    /// past `WorkoutEndTimePolicy.confirmationThreshold`, waiting for its end
    /// time. Nothing is finalized until `confirmPendingFinish`; a relaunch
    /// meanwhile resumes the workout from its last saved position.
    @Published private(set) var pendingFinish: WorkoutEndTimePolicy?
    private var pendingFinishOptions: (offerFinalSet: Bool, naturalEnd: Bool)?
    /// The rep-counted set completed last in this workout, whose reps in
    /// reserve stay editable whatever the phase (#258). Fixed when the set is
    /// completed, so it never follows the position. The stored
    /// `StepResult.repsInReserve` is the truth; this holds a copy read once
    /// per change, never per rest tick.
    @Published private(set) var lastCompletedSet: LastCompletedSet?
    /// The workout's final set on the Completion screen, when the workout
    /// ended by completing a rep-counted set (#258 Case C). Fixed to that
    /// session, step and set as the session finishes, so it outlives
    /// `resetState()`; cleared with the Completion screen.
    @Published private(set) var completionFinalSet: LastCompletedSet?
    private var completionTarget: (sessionId: UUID, step: Step, ownerAccountID: UUID?)?
    /// The drop being entered; nil while on a planned set or resting.
    @Published private(set) var drop: DropEntry?
    /// Drops still to come after the one on screen — or, before the working
    /// set is completed, every drop added to it. Never changes `Step.sets`.
    @Published private(set) var queuedDropCount = 0
    /// A save that did not happen, for the screen to say once. Never set by
    /// a save that worked; cleared when the user dismisses it.
    @Published private(set) var saveIssue: SaveIssue?

    enum SaveIssue: Equatable {
        /// The set on screen was not recorded; it stays as it was, to retry.
        case recordNotSaved
        /// The position could not be kept for a relaunch; records are not
        /// affected.
        case progressNotSaved

        var message: String {
            switch self {
            case .recordNotSaved:
                return "記録を保存できませんでした。もう一度お試しください。"
            case .progressNotSaved:
                return "途中経過を保存できませんでした。記録には影響しませんが、アプリを終了するとこの位置から再開できない場合があります。"
            }
        }
    }

    func dismissSaveIssue() {
        saveIssue = nil
    }
    /// The completed set's rest a drop ended, kept so removing that drop can
    /// bring the rest back with its own deadline (under a new identity).
    private var heldRest: (deadline: Date, startedAt: Date?)?
    /// Writes the model; replaced only by tests to make a save fail.
    var saveContext: (ModelContext) throws -> Void = { try $0.save() }

    struct LastCompletedSet: Equatable {
        let sessionId: UUID
        let stepId: UUID
        let setIndex: Int
        let title: String
        /// The set's name: "セット2", "W", "ドロップ1".
        var setText: String = ""
        /// History's own set text ("80 kg × 10 回"), so loads read the same.
        let valueText: String
        let accessibilityLabel: String
        let repsInReserve: Int?
    }

    private var modelContext: ModelContext?
    /// Whose workouts this Runner may start, resume and read.
    ///
    /// Defaults to `.guest` so the DEBUG QA roots and the existing tests — all
    /// of which work with unowned data — behave exactly as they did.
    private var scope: WorkoutDataScope = .guest
    private var routine: Routine?
    private var steps: [Step] = []
    /// The supersets frozen when the workout started (#295) and the plan they
    /// make with the steps. A nil plan — no superset — leaves the Runner
    /// exactly as it ran before supersets.
    private var supersetMembers: [RunnerSupersetMember] = []
    private var supersetPlan: SupersetPlan?
    private var session: Session?
    private var timer: Timer?
    private var restNotificationGeneration = 0
    private var attentionGeneration = 0
    private var completeGeneration: UInt = 0
    private let notificationManager: any RunnerNotificationManaging
    private var preferenceObserver: AnyCancellable?
    private var lifecycleObservers: [AnyCancellable] = []
    private let now: () -> Date
    private let expiryFeedback: (() -> Void)?
    /// When the app last became active; nil while inactive or in the
    /// background. A rest whose deadline came before this was announced by
    /// its notification, not by the app.
    private var activeSince: Date?
    /// The deadline of the rest the app last sounded for: one sound per rest.
    private var soundedDeadline: Date?
    /// The session and deadline of the rest that ran out naturally, while
    /// its request may still be the system's to deliver. An add answered
    /// late for exactly that rest is left in place rather than taken back.
    private var naturallyEndedRest: (sessionId: UUID, deadline: Date)?
    /// True while a natural end advances the Runner. If that completes the
    /// workout, the session's reset leaves the request to the system too.
    private var advancingAfterNaturalEnd = false
    /// The current rest's identity for its Live Activity: new for every rest,
    /// kept across ±15 and notification changes. Saved with the rest, so the
    /// same rest restored after a relaunch keeps it; a rest saved without one
    /// (older state) gets a new one, so an earlier Activity is never taken to
    /// be this rest's.
    private var restIdentity = UUID()
    /// When the current rest's countdown began, for the Live Activity's ring.
    private var restStartedAt: Date?

    let settings: SettingsStore

    init(
        settings: SettingsStore,
        notificationManager: (any RunnerNotificationManaging)? = nil,
        now: @escaping () -> Date = Date.init,
        lifecycle: NotificationCenter = .default,
        initiallyActive: Bool? = nil,
        expiryFeedback: (() -> Void)? = nil
    ) {
        self.settings = settings
        self.notificationManager = notificationManager ?? NotificationManager.shared
        self.now = now
        self.expiryFeedback = expiryFeedback
        let active = initiallyActive ?? (UIApplication.shared.applicationState == .active)
        self.activeSince = active ? now() : nil
        // This model's own settings only, whichever screen is showing.
        preferenceObserver = NotificationCenter.default
            .publisher(for: .restNotificationPreferenceDidChange, object: settings)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.notificationPreferenceDidChange() } }
        // The same active-across-the-deadline rule as Free Workout's rest.
        lifecycleObservers = [
            lifecycle.publisher(for: UIApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.markActive() } },
            lifecycle.publisher(for: UIApplication.willResignActiveNotification)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.activeSince = nil } },
        ]
    }

    private func markActive() {
        if activeSince == nil { activeSince = now() }
    }

    /// The notification setting changed. During a rest, a new generation either way, so an
    /// authorization or add answer started under the old setting is dropped
    /// even if the setting is back on when it arrives. Off takes the rest's
    /// request back; on adds it at the current deadline. The phase, set
    /// position and deadline are never touched.
    private func notificationPreferenceDidChange() {
        guard phase == .rest, sessionId != nil else { return }
        if settings.notificationsEnabled, let deadline = restDeadline, deadline > now() {
            scheduleRestNotification()
        } else {
            cancelRestNotification()
        }
    }

    func configure(modelContext: ModelContext, scope: WorkoutDataScope = .guest) {
        guard !isConfigured else { return }
        self.modelContext = modelContext
        self.scope = scope
        self.isConfigured = true
        restoreIfPossible()
    }

    /// React to the signed-in account changing underneath a running app.
    ///
    /// Two things have to happen, in this order. A workout that is no longer
    /// in scope is let go of — an account switch must not leave the previous
    /// account's set still counting down on screen — and then whatever *is* in
    /// scope is picked up, so signing back in returns you to your own workout.
    ///
    /// Letting go is in-memory only. The session row keeps its owner and the
    /// saved resume point is left exactly where it is, because the workout is
    /// not abandoned: it belongs to somebody who is not currently signed in,
    /// and they are entitled to find it again.
    func applyScope(_ newScope: WorkoutDataScope) {
        guard isConfigured, newScope != scope else {
            scope = newScope
            return
        }
        scope = newScope
        if let session, !newScope.matches(ownerAccountID: session.ownerAccountID) {
            detachFromActiveSession()
        }
        if session == nil {
            restoreIfPossible()
        }
    }

    /// Drop the in-memory workout without touching the stored session or the
    /// saved resume point.
    private func detachFromActiveSession() {
        if let sessionId {
            cancelRestNotification(for: sessionId)
        }
        stopTimer()
        invalidateCompleteContext()
        invalidateAttention()
        completion = nil
        session = nil
        sessionId = nil
        routine = nil
        routineId = nil
        steps = []
        currentStepIndex = 0
        currentSetIndex = 0
        currentReps = 0
        currentWeightKg = nil
        currentDuration = DurationEntry()
        phase = .done
        restDeadline = nil
        remainingSeconds = 0
        previousPerformance = nil
        previousTimedPerformance = nil
        progression = nil
        lastCompletedSet = nil
        completionFinalSet = nil
        completionTarget = nil
        clearDrops()
    }

    func start(routine: Routine) {
        guard let modelContext else { return }
        // No workout is started under an unknown scope. It would have to guess
        // an owner, and the harmless-looking guess — "guest for now" — makes an
        // account holder's workout invisible the moment their session confirms.
        guard scope.canCreateWorkouts, scope.canAccess(routine) else { return }
        guard refuseStartIfAWorkoutIsOpen() == false else { return }
        completion = nil
        completionFinalSet = nil
        completionTarget = nil
        invalidateCompleteContext()
        stopTimer()
        invalidateAttention()
        cancelRestNotification()

        self.routine = routine
        self.routineId = routine.id
        self.steps = fetchSteps(routineId: routine.id)
        self.supersetMembers = Self.freezeSupersets(steps, routineId: routine.id)
        rebuildSupersetPlan()
        self.currentStepIndex = 0
        self.currentSetIndex = 0
        self.currentReps = steps.first?.repsTarget ?? 0
        self.currentWeightKg = nil
        self.currentDuration = DurationEntry()
        self.phase = .exercise
        self.restDeadline = nil
        self.remainingSeconds = 0
        self.lastCompletedSet = nil
        clearDrops()

        let session = Session(
            routineId: routine.id,
            dayDate: DateUtils.startOfDay(Date()),
            ownerAccountID: scope.creationOwnerAccountID
        )
        if let backdate = PulseCueUITestSupport.longWorkoutBackdate() {
            session.startedAt = session.startedAt.addingTimeInterval(-backdate.start)
        }
        modelContext.insert(session)
        self.session = session
        self.sessionId = session.id
        cancelRestNotification(for: session.id)

        if steps.isEmpty {
            finishSession(completed: true)
            return
        }

        saveState()
    }

    var completeContext: CompleteContext? {
        guard pendingFinish == nil, let sessionId, let stepId = currentStep?.id, phase != .done else { return nil }
        // A timed set completes only with a valid duration typed in; until
        // then there is nothing to complete, so the button is disabled.
        if phase == .exercise, currentDurationIssue != nil { return nil }
        return CompleteContext(
            sessionId: sessionId,
            phase: phase,
            stepId: stepId,
            stepIndex: currentStepIndex,
            setIndex: currentSetIndex,
            dropResultId: drop?.resultId,
            generation: completeGeneration
        )
    }

    func handle(action: RunnerAction) {
        switch action {
        case .complete:
            // Complete must be bound to the phase and position rendered by the
            // caller. Re-reading current state here would turn a duplicate
            // exercise Complete into a rest completion (or complete a zero-rest
            // next set), so context-free Complete is intentionally ignored.
            return
        case .skip:
            skipCurrent()
        case .extend:
            extendRest()
        case .back:
            goBack()
        }
    }

    func handle(action: RunnerAction, context: CompleteContext) {
        guard case .complete = action, context == completeContext else { return }
        invalidateCompleteContext()
        completeCurrent()
    }

    /// `endedAt` is the confirmed end of a workout left running (see
    /// `endTimePolicy`); nil ends it now.
    func endSessionEarly(endedAt: Date? = nil) {
        invalidateCompleteContext()
        finishSession(completed: false, endedAt: endedAt)
    }

    /// Finalizes the workout held in `pendingFinish` at `endedAt` (nil: now).
    /// Runs once: a second call finds nothing pending.
    func confirmPendingFinish(endedAt: Date?) {
        guard pendingFinish != nil, let options = pendingFinishOptions else { return }
        pendingFinish = nil
        pendingFinishOptions = nil
        // A finish held from a rest's natural end keeps that rest's
        // notification, as an unheld one does.
        advancingAfterNaturalEnd = options.naturalEnd
        defer { advancingAfterNaturalEnd = false }
        finishSession(completed: true, offerFinalSet: options.offerFinalSet, endedAt: endedAt, confirmed: true)
    }

    /// The end-time choice to offer before a workout is saved, or nil when
    /// it has not run long enough to ask.
    func endTimePolicy(now: Date = Date()) -> WorkoutEndTimePolicy? {
        guard let session else { return nil }
        let policy = WorkoutEndTimePolicy(
            startedAt: session.startedAt,
            lastActivityAt: WorkoutActivityLog.lastSet(of: session.id),
            now: now
        )
        return policy.needsConfirmation ? policy : nil
    }

    /// Closes the Workout Completion screen. Presentation-only: the session
    /// was finalized once by `finishSession`, so this writes nothing, changes
    /// no History row, and never starts another Session.
    func dismissCompletion() {
        completion = nil
        completionFinalSet = nil
        completionTarget = nil
    }

    /// Whether the Runner cover belongs on screen — an active workout, or a
    /// finished one whose completion summary has not been dismissed yet.
    var shouldPresentRunner: Bool {
        isRunning || completion != nil
    }

    /// One workout at a time. A routine already running (the Runner can be
    /// minimized) or a Free Workout left open (閉じる) is still in progress;
    /// starting over either would make two. True, with the reason flagged
    /// for the alert, when a start must not happen. Nothing is created or
    /// changed, so callers that save something first (Quick Plan) ask here
    /// before they do.
    @discardableResult
    func refuseStartIfAWorkoutIsOpen() -> Bool {
        if isRunning {
            startRefusedForRunningWorkout = true
            return true
        }
        if let modelContext, !FreeWorkoutRecovery.candidates(in: modelContext, scope: scope).isEmpty {
            startRefusedForFreeWorkout = true
            return true
        }
        return false
    }

    /// When the running workout began, for the minimized bar's elapsed time.
    var sessionStartedAt: Date? { isRunning ? session?.startedAt : nil }

    func adjustCurrentReps(by adjustment: Int) {
        guard phase == .exercise, isRunning else { return }
        let (adjustedReps, overflowed) = currentReps.addingReportingOverflow(adjustment)
        guard !overflowed else { return }
        currentReps = max(0, adjustedReps)
        saveState()
    }

    /// Whether the current exercise takes a load. Hidden only when the library
    /// says the movement is timed or cardio; custom / unresolved exercises
    /// accept a weight.
    var currentStepAcceptsWeight: Bool {
        guard let step = currentStep else { return false }
        guard let exercise = resolvedExercise(for: step) else { return true }
        return !exercise.isDurationBased && exercise.movementPattern != .cardio
    }

    /// False for a timed movement: the rep counter is hidden and no rep count
    /// is recorded.
    var currentStepTracksReps: Bool {
        guard let step = currentStep else { return true }
        return WorkoutSetSemantics.countsReps(exerciseId: step.exerciseId)
    }

    /// Sets or clears (`nil`) the reps in reserve of the set at `stepId` /
    /// `setIndex` — the target the caller showed, never the position now on
    /// screen, so a choice that lands after the Runner moved on still goes to
    /// the set it was made for. Written through the domain first; the copy on
    /// screen follows only a successful write. Optional: nothing waits for it.
    func recordRepsInReserve(_ value: Int?, stepId: UUID, setIndex: Int) {
        guard let modelContext, let sessionId, let step = steps.first(where: { $0.id == stepId }),
              StepResultWriter.recordRepsInReserve(value, in: modelContext, sessionId: sessionId, step: step, setIndex: setIndex) != nil
        else { return }
        try? modelContext.save()
        if let last = lastCompletedSet, last.stepId == stepId, last.setIndex == setIndex {
            lastCompletedSet = loadLastCompletedSet(stepId: stepId, setIndex: setIndex)
        }
    }

    /// Sets or clears (`nil`) the reps in reserve of the final set shown on
    /// the Completion screen, by the session, step and set fixed when the
    /// workout finished — never the Runner's current state, which is reset by
    /// then. Only the result changes; the finished session stays as it was.
    ///
    /// `set` is the row the action was made for. Anything other than the set
    /// on screen now — a dismissed Completion, an earlier run of the same
    /// routine, another account's workout — is refused, never redirected.
    func recordCompletionRepsInReserve(_ value: Int?, for set: LastCompletedSet) {
        guard completion != nil, let modelContext, let target = completionTarget, let shown = completionFinalSet,
              set.sessionId == target.sessionId, set.sessionId == shown.sessionId,
              set.stepId == target.step.id, set.stepId == shown.stepId,
              set.setIndex == shown.setIndex,
              scope.matches(ownerAccountID: target.ownerAccountID),
              StepResultWriter.recordRepsInReserve(value, in: modelContext, sessionId: target.sessionId,
                                                   step: target.step, setIndex: shown.setIndex) != nil
        else { return }
        try? modelContext.save()
        completionFinalSet = loadCompletedSet(sessionId: target.sessionId, step: target.step,
                                              setIndex: shown.setIndex, caption: "最後のセット")
    }

    /// The target for a done, rep-counted result of this session; nil for
    /// anything else (missing, skipped, timed), so a stale target is dropped.
    private func loadLastCompletedSet(stepId: UUID, setIndex: Int) -> LastCompletedSet? {
        guard let sessionId, let step = steps.first(where: { $0.id == stepId }) else { return nil }
        return loadCompletedSet(sessionId: sessionId, step: step, setIndex: setIndex, caption: "直前のセット")
    }

    private func loadCompletedSet(sessionId: UUID, step: Step, setIndex: Int, caption: String) -> LastCompletedSet? {
        let stepId = step.id
        guard let modelContext else { return nil }
        let record = StepResultWriter.results(in: modelContext, sessionId: sessionId, stepId: stepId)
        guard let result = record.first(where: { $0.setIndex == setIndex }),
              result.done,
              WorkoutSetSemantics.countsReps(exerciseId: result.exerciseIdAtExecution ?? step.exerciseId)
        else { return nil }
        let title = result.exerciseTitleAtExecution ?? step.title
        let label = SetTypeNumbering.labels(forResults: record)[result.id] ?? .working(setIndex + 1)
        return LastCompletedSet(
            sessionId: sessionId,
            stepId: stepId,
            setIndex: setIndex,
            title: title,
            // A working set reads as it always did ("セット2"); a drop by its set.
            setText: { if case let .working(n) = label { return "セット\(n)" } else { return label.text } }(),
            valueText: SessionHistoryPresentation.setValueText(result),
            accessibilityLabel: "\(caption)、\(title)、" + SessionHistoryPresentation.setAccessibilityLabel(result, label: label),
            repsInReserve: result.repsInReserve
        )
    }

    /// Why the timed set on screen cannot be completed yet; nil when it can,
    /// and always nil for a rep-counted set.
    var currentDurationIssue: DurationEntry.Issue? {
        guard !currentStepTracksReps else { return nil }
        return currentDuration.issue
    }

    /// The duration typed for the timed set on screen, kept as entered —
    /// an out-of-range value shows its reason rather than being corrected.
    func setCurrentDuration(_ entry: DurationEntry) {
        guard phase == .exercise, isRunning, !currentStepTracksReps else { return }
        currentDuration = entry
        saveState()
    }

    /// Sets the current set's load. Invalid values (negative, non-finite, over
    /// `SetWeight.maximumKg`) are ignored rather than clamped; `nil` clears it.
    func setCurrentWeight(_ kg: Double?) {
        guard phase == .exercise, isRunning, currentStepAcceptsWeight else { return }
        if let kg {
            guard let valid = SetWeight.validated(kg) else { return }
            currentWeightKg = valid
        } else {
            currentWeightKg = nil
        }
        saveState()
    }

    /// The set the plate calculator was opened for. nil when the set on screen
    /// takes no load from it (not exercising, a drop being entered, a timed
    /// or cardio step).
    struct PlateWeightTarget: Equatable {
        let sessionId: UUID
        let stepId: UUID
        let stepIndex: Int
        let setIndex: Int
    }

    var plateWeightTarget: PlateWeightTarget? {
        guard isRunning, phase == .exercise, drop == nil, currentStepAcceptsWeight,
              let sessionId, let step = currentStep else { return nil }
        return PlateWeightTarget(sessionId: sessionId, stepId: step.id, stepIndex: currentStepIndex, setIndex: currentSetIndex)
    }

    /// The calculator's "apply": the same as typing the weight, only while the
    /// same set of the same workout is still on screen. False when refused.
    func applyPlateWeight(_ kg: Double, expecting target: PlateWeightTarget) -> Bool {
        guard plateWeightTarget == target, let value = SetWeight.validated(kg) else { return false }
        setCurrentWeight(value)
        return currentWeightKg == value
    }

    /// Steps the current load; floors at 0. No-op while nothing is entered.
    func adjustCurrentWeight(by delta: Double) {
        guard let current = currentWeightKg else { return }
        setCurrentWeight(max(0, current + delta))
    }

    /// The same ±15 as Free Workout's rest.
    func shortenRest() {
        adjustRest(by: -15)
    }

    func appDidBecomeActive() {
        markActive()
        guard phase == .rest else { return }
        if let deadline = restDeadline, deadline > now() {
            startTimer()
            scheduleRestNotification()
        } else {
            // It ran out while the app was away: the notification's to
            // announce, so neither taken back nor sounded late here.
            onRestFinished()
        }
    }

    /// The arc's share still to run, 0...1: what is left over the rest as it
    /// now stands (its start to the current deadline) — the same measure as
    /// the Live Activity's ring and Free Workout's clock, so ±15 never pushes
    /// it past full or below empty and the two rings agree.
    var restFractionRemaining: Double {
        guard phase == .rest, let deadline = restDeadline else { return 0 }
        let start = min(restStartedAt ?? deadline, deadline)
        let total = deadline.timeIntervalSince(start)
        guard total.isFinite, total > 0 else { return 0 }
        return min(1, max(0, deadline.timeIntervalSince(now()) / total))
    }

    /// The running rest as its Live Activity shows it; nil outside a rest.
    /// Read only: the Activity never drives the Runner.
    var liveActivityRest: RestActivitySnapshot? {
        guard phase == .rest, let sessionId, let deadline = restDeadline else { return nil }
        return RestActivitySnapshot(kind: .runner, sessionId: sessionId, restId: restIdentity,
                                    startedAt: restStartedAt ?? deadline, deadline: deadline,
                                    exerciseTitle: currentStep?.title ?? "")
    }

    /// A Live Activity button for the rest (`sessionId`, `restId`): the same
    /// −15 / +15 / 休憩終了 as the Runner's own buttons, on the rest as it
    /// stands now — never on the deadline the Activity showed. False, and
    /// nothing changed, unless that is still the running rest of a session
    /// the current scope may see, before its deadline.
    @discardableResult
    func performLiveActivityCommand(_ command: RestActivityCommand, sessionId: UUID, restId: UUID) -> Bool {
        guard isConfigured, phase == .rest, self.sessionId == sessionId, restIdentity == restId,
              let session, scope.matches(ownerAccountID: session.ownerAccountID),
              let deadline = restDeadline, deadline > now()
        else { return false }
        switch command {
        case .adjust(let seconds):
            adjustRest(by: seconds)
        case .end:
            // As Complete during the rest: the person ends it, so its request
            // is taken back and nothing sounds.
            invalidateCompleteContext()
            finishRest()
        }
        return true
    }

    /// `liveActivityRest`, only if `scope` may see its session. The scope
    /// authority tells the Live Activity of a change before SwiftUI tells the
    /// Runner (`applyScope`), so this is checked against the authority's own
    /// scope, not the one the Runner last heard of.
    func liveActivityRest(visibleIn scope: WorkoutDataScope) -> RestActivitySnapshot? {
        guard let session, scope.matches(ownerAccountID: session.ownerAccountID) else { return nil }
        return liveActivityRest
    }

    func appDidEnterBackground() {
        saveState()
    }

    var currentStep: Step? {
        guard steps.indices.contains(currentStepIndex) else { return nil }
        return steps[currentStepIndex]
    }

    var nextStep: Step? {
        if supersetPlan != nil {
            guard let slot = nextSlot(), let index = stepIndex(of: slot.stepId) else { return nil }
            return steps[index]
        }
        let nextIndex = currentStepIndex + 1
        guard steps.indices.contains(nextIndex) else { return nil }
        return steps[nextIndex]
    }

    // MARK: - Exercise replacement

    /// The current exercise can be swapped only before any of its sets is
    /// recorded (and while actually exercising, not resting). Set 0 alone is
    /// not enough: Back after a Complete or Skip returns there too.
    var canReplaceCurrentExercise: Bool {
        guard isRunning, phase == .exercise, currentSetIndex == 0, let step = currentStep else { return false }
        return !hasRecordedResult(for: step)
    }

    /// The next exercise can be swapped whenever a workout is running and it
    /// has no result in this session yet.
    var canReplaceNextExercise: Bool {
        guard isRunning, let step = nextStep else { return false }
        return !hasRecordedResult(for: step)
    }

    /// Whether this session already holds any result — done or skipped — for
    /// `step`. Replacing such a step would make the screen disagree with the
    /// exercise snapshotted on its results. Other sessions' results do not
    /// count: history alone never blocks a swap.
    private func hasRecordedResult(for step: Step) -> Bool {
        // Undeterminable counts as recorded (fail closed), like a failed fetch.
        guard let modelContext, let sessionId else { return true }
        let stepId = step.id
        let descriptor = FetchDescriptor<StepResult>(
            predicate: #Predicate<StepResult> { $0.sessionId == sessionId && $0.stepId == stepId }
        )
        // A failed fetch counts as recorded: refuse rather than risk a mismatch.
        return ((try? modelContext.fetchCount(descriptor)) ?? 1) > 0
    }

    /// Ranked replacement candidates for `step`, from the active gym's
    /// available equipment, excluding the workout's other exercises. Empty
    /// when the step has no resolvable exercise (e.g. a custom machine) or the
    /// gym has nothing else available — the sheet then shows a no-alternative
    /// message rather than a dead end.
    func replacementCandidates(for step: Step) -> [GeneratedExercise] {
        guard let modelContext, let exercise = resolvedExercise(for: step) else { return [] }
        let repo = GymRepository(modelContext: modelContext)
        guard let gym = repo.activeGym() else { return [] }
        let equipment = repo.availableEquipment(for: gym, availableOnly: true)
        let originalMachineId = exercise.compatibleMachineIds.first ?? (step.exerciseId ?? "")
        let others = Set(steps.compactMap { other -> String? in
            guard other.id != step.id else { return nil }
            return resolvedExercise(for: other)?.compatibleMachineIds.first
        })
        return WorkoutPlanGenerator.alternatives(
            toMachineId: originalMachineId,
            bodyParts: Set(exercise.bodyParts),
            usableEquipment: equipment,
            excludingMachineIds: others
        )
    }

    /// Replaces the exercise on `step` with `candidate`, keeping the original
    /// sets / reps / rest. Allowed only for the current exercise before any
    /// set is completed, or an as-yet-unstarted later exercise — a completed
    /// or in-progress exercise — any step with a result in this session — is
    /// never rewritten, and no `StepResult` is touched. Returns whether the replacement applied.
    @discardableResult
    func replaceExercise(_ step: Step, with candidate: GeneratedExercise) -> Bool {
        guard isRunning else { return false }
        guard let index = steps.firstIndex(where: { $0.id == step.id }) else { return false }
        let isCurrentUnstarted = index == currentStepIndex && phase == .exercise && currentSetIndex == 0
        let isFutureUnstarted = index > currentStepIndex
        guard isCurrentUnstarted || isFutureUnstarted, !hasRecordedResult(for: step) else { return false }

        objectWillChange.send()
        step.title = candidate.exerciseName
        step.exerciseId = RoutineFactory.persistableExerciseId(candidate.exerciseId)
        step.note = candidate.cue
        // sets / repsTarget / restSeconds / order are intentionally preserved.

        // Drop any in-flight Complete bound to the old position, and refresh
        // the on-screen rep counter when the current exercise changed.
        invalidateCompleteContext()
        if index == currentStepIndex {
            currentReps = step.repsTarget
            currentWeightKg = nil
            currentDuration = DurationEntry()
        }
        try? modelContext?.save()
        saveState()
        if index == currentStepIndex { refreshExerciseInsight() }
        return true
    }

    // MARK: - Previous performance / progression (read-only)

    /// Recomputes `previousPerformance` and `progression` for the current
    /// exercise from History. Called on workout start, exercise change, and
    /// after a replacement — never per rest tick. Read-only: no `StepResult`,
    /// `Session`, or session state is modified.
    func refreshExerciseInsight() {
        guard let modelContext, let step = currentStep, let exerciseId = step.exerciseId else {
            previousPerformance = nil
            previousTimedPerformance = nil
            progression = nil
            return
        }
        let allSteps = (try? modelContext.fetch(FetchDescriptor<Step>())) ?? []
        // History in scope only: a previous-performance number is a claim about
        // what *you* lifted last time, and the current account's is the only
        // honest source for it.
        let allSessions = scope.visible((try? modelContext.fetch(FetchDescriptor<Session>())) ?? [])
        let allResults = scope.visible((try? modelContext.fetch(FetchDescriptor<StepResult>())) ?? [])

        let previous = PreviousPerformanceQuery.latest(
            exerciseId: exerciseId,
            excludingSessionId: sessionId,
            expectedSets: step.sets,
            currentStepOrder: step.order,
            steps: allSteps,
            sessions: allSessions,
            results: allResults
        )
        // Rep progression is inappropriate for cardio; custom machines (no
        // resolvable exercise) are treated as rep-trainable.
        let isCardio = resolvedExercise(for: step)?.movementPattern == .cardio
        previousPerformance = previous
        previousTimedPerformance = currentStepTracksReps ? nil : PreviousPerformanceQuery.lastTimedPerformance(
            exerciseId: exerciseId, excludingSessionId: sessionId,
            steps: allSteps, sessions: allSessions, results: allResults
        )
        let base = ProgressionRule.suggest(
            previous: previous,
            baselineReps: step.repsTarget,
            expectedSets: step.sets,
            allowsRepProgression: !isCardio,
            allowsWeightProgression: currentStepAcceptsWeight
        )
        // Only an external-load suggestion is refined, so a reps-only,
        // body-weight or assisted one costs nothing more.
        let evaluation = StrengthEvaluation.of(exerciseId: exerciseId)
        guard base?.previousWorkingWeightKg != nil, evaluation == .load else { progression = base; return }
        let recent = PreviousPerformanceQuery.recentComplete(
            exerciseId: exerciseId, excludingSessionId: sessionId, expectedSets: step.sets,
            currentStepOrder: step.order, limit: ProgressionPolicy.standard.missesBeforeDecrease,
            steps: allSteps, sessions: allSessions, results: allResults
        )
        // The trend only matters to a hold (deload); skip the history pass otherwise.
        let trend = base?.kind == .holdWeight
            ? StrengthProgressQuery.histories(
                steps: allSteps, sessions: allSessions, results: allResults, onlyExerciseId: exerciseId
            ).first.map { StrengthTrendAssessor.assess($0) } ?? .insufficientData
            : .insufficientData
        progression = ProgressionAdvisor.refine(
            base, latest: previous, recent: recent, trend: trend, evaluation: evaluation
        )
    }

    /// Copies the suggestion into the current set's on-screen reps and, for a
    /// load suggestion, its weight. Only on an explicit tap — never on
    /// exercise start. Transient only, like the ± buttons: no `StepResult`,
    /// `Step`, or `Routine` is touched; Complete records it as usual.
    func applyProgressionSuggestion() {
        guard phase == .exercise, isRunning, let suggestion = progression else { return }
        currentReps = max(0, suggestion.suggestedReps)
        if let weight = suggestion.suggestedWeightKg, currentStepAcceptsWeight,
           let valid = SetWeight.validated(weight) {
            currentWeightKg = valid
        }
        saveState()
    }

    /// Representative catalog machine id for a step's exercise, used by the
    /// replacement sheet's "same movement" relation label. Empty when the
    /// step has no resolvable exercise (e.g. a custom machine).
    func exerciseMachineId(for step: Step) -> String {
        resolvedExercise(for: step)?.compatibleMachineIds.first ?? ""
    }

    private func resolvedExercise(for step: Step) -> Exercise? {
        guard let idString = step.exerciseId else { return nil }
        return ExerciseLibrary.exercise(for: ExerciseID(rawValue: idString))
    }

    /// Set when a start was refused because a routine workout is running.
    @Published var startRefusedForRunningWorkout = false

    /// Set when `start(routine:)` refused because a Free Workout is in
    /// progress; the app shows why, then clears it.
    @Published var startRefusedForFreeWorkout = false

    var isRunning: Bool {
        phase != .done && sessionId != nil
    }

    private func completeCurrent() {
        guard phase != .done else { return }
        if phase == .rest {
            finishRest()
            return
        }
        guard let step = currentStep else {
            finishSession(completed: true)
            return
        }

        let duration: Int?
        if currentStepTracksReps {
            duration = nil
        } else {
            guard let seconds = currentDuration.totalSeconds else { return }
            duration = seconds
        }
        if drop != nil {
            closeDrop(done: true)
            return
        }
        let recorded = recordStepResult(
            done: true,
            actualReps: currentStepTracksReps ? currentReps : nil,
            weightKg: currentStepAcceptsWeight ? currentWeightKg : nil,
            actualDurationSeconds: duration
        )
        // A timed set clears the target: an older strength set is no longer
        // the one just done.
        lastCompletedSet = currentStepTracksReps ? loadLastCompletedSet(stepId: step.id, setIndex: currentSetIndex) : nil
        if queuedDropCount > 0, currentStepTracksReps, let parent = recorded {
            // The set is written before its first drop is entered, so the drop
            // names a set that is really there. Not saved: stay on the set.
            guard let modelContext, (try? saveContext(modelContext)) != nil else { return }
            queuedDropCount -= 1
            enterDrop(parent: parent)
            saveState()
            return
        }
        restAfterSet(step, anyDone: true)
    }

    private func skipCurrent() {
        guard phase != .done else { return }
        invalidateCompleteContext()
        invalidateAttention()
        cancelRestNotification()
        if phase == .rest {
            stopTimer()
            restDeadline = nil
            if isInSuperset {
                // A superset's rest ends; the next round starts.
                advanceAfterRest()
            } else {
                advanceToNextStepSkippingSets()
            }
            return
        }
        guard let step = currentStep else {
            finishSession(completed: true)
            return
        }
        if drop != nil {
            closeDrop(done: false)
            return
        }
        clearDrops()
        recordStepResult(done: false, actualReps: nil, weightKg: nil)
        if isInSuperset {
            // Only this set is skipped: it is processed, and the round goes
            // on. The round's rest still comes when anything in it was done.
            restAfterSet(step, anyDone: false, offerFinalSet: false)
            return
        }
        // A workout that ends on a skipped set has no final set to rate.
        advanceToNextStepSkippingSets(offerFinalSet: false)
    }

    private func extendRest() {
        adjustRest(by: 15)
    }

    private func adjustRest(by adjustment: Int) {
        guard phase == .rest, let deadline = restDeadline else { return }
        let adjustedRemaining = max(0, deadline.timeIntervalSince(now()) + TimeInterval(adjustment))
        // −15 to zero is the person ending the rest, not the deadline: its
        // request is taken back and nothing sounds.
        guard adjustedRemaining > 0 else {
            stopTimer()
            invalidateAttention()
            cancelRestNotification()
            phase = .exercise
            restDeadline = nil
            remainingSeconds = 0
            advanceAfterRest()
            return
        }
        restDeadline = now().addingTimeInterval(adjustedRemaining)
        tick()
        guard phase == .rest else { return }
        scheduleRestNotification()
        saveState()
    }

    private func goBack() {
        // A drop is left by completing, skipping or removing it.
        guard phase != .done, drop == nil else { return }
        // Going back re-opens a set for re-recording; its next Complete sets
        // the target again.
        if phase == .rest {
            lastCompletedSet = nil
            invalidateCompleteContext()
            invalidateAttention()
            cancelRestNotification()
            phase = .exercise
            restDeadline = nil
            stopTimer()
            currentReps = restoredRepsForCurrentPosition()
            restoreWeightForCurrentPosition()
            saveState()
            return
        }

        guard currentSetIndex > 0 || currentStepIndex > 0 else { return }
        invalidateAttention()
        cancelRestNotification()
        var moved = false
        if supersetPlan != nil {
            // The set before in run order, across a superset's rounds.
            guard let slot = previousSlot(), let index = stepIndex(of: slot.stepId) else { return }
            currentStepIndex = index
            currentSetIndex = slot.setIndex
            moved = true
        } else if currentSetIndex > 0 {
            currentSetIndex -= 1
            moved = true
        } else if currentStepIndex > 0 {
            currentStepIndex -= 1
            currentSetIndex = max(0, (currentStep?.sets ?? 1) - 1)
            moved = true
        }
        guard moved else { return }
        lastCompletedSet = nil
        invalidateCompleteContext()
        currentReps = restoredRepsForCurrentPosition()
        restoreWeightForCurrentPosition()
        saveState()
    }

    private func startRest(for step: Step) {
        startRest(seconds: step.restSeconds)
    }

    private func startRest(seconds: Int) {
        invalidateAttention()
        if seconds <= 0 {
            cancelRestNotification()
            advanceAfterRest()
            return
        }
        phase = .rest
        naturallyEndedRest = nil
        soundedDeadline = nil
        restIdentity = UUID()
        restStartedAt = now()
        restDeadline = now().addingTimeInterval(TimeInterval(seconds))
        startTimer()
        scheduleRestNotification()
        saveState()
    }

    private func finishRest() {
        invalidateAttention()
        restDeadline = nil
        stopTimer()
        cancelRestNotification()
        advanceAfterRest()
    }

    private func advanceAfterRest(offerFinalSet: Bool = true) {
        clearDrops()
        guard let step = currentStep else {
            finishSession(completed: true)
            return
        }

        if supersetPlan != nil {
            guard let slot = nextSlot(), let index = stepIndex(of: slot.stepId) else {
                finishSession(completed: true, offerFinalSet: offerFinalSet)
                return
            }
            move(toStepIndex: index, setIndex: slot.setIndex, from: step)
            return
        }

        if currentSetIndex + 1 < step.sets {
            // Same exercise: the load just used is the natural starting value.
            currentSetIndex += 1
        } else {
            currentSetIndex = 0
            currentStepIndex += 1
            currentWeightKg = nil
        }

        if currentStepIndex >= steps.count {
            finishSession(completed: true)
            return
        }

        phase = .exercise
        currentReps = currentStep?.repsTarget ?? 0
        currentDuration = DurationEntry()
        saveState()
    }

    private func advanceToNextStepSkippingSets(offerFinalSet: Bool = true) {
        clearDrops()
        if let plan = supersetPlan, let step = currentStep {
            // The rest of a plain exercise: the next set of another exercise.
            let after = slotsAfterCurrent(in: plan).first { $0.stepId != step.id }
            guard let slot = after, let index = stepIndex(of: slot.stepId) else {
                finishSession(completed: true, offerFinalSet: offerFinalSet)
                return
            }
            move(toStepIndex: index, setIndex: slot.setIndex, from: step)
            return
        }
        currentSetIndex = 0
        currentStepIndex += 1
        currentWeightKg = nil

        if currentStepIndex >= steps.count {
            finishSession(completed: true, offerFinalSet: offerFinalSet)
            return
        }

        phase = .exercise
        currentReps = currentStep?.repsTarget ?? 0
        currentDuration = DurationEntry()
        saveState()
    }

    private func finishSession(completed: Bool, offerFinalSet: Bool = true, endedAt: Date? = nil, confirmed: Bool = false) {
        guard let session else {
            resetState()
            return
        }
        if completed, !confirmed, endedAt == nil, let policy = endTimePolicy(now: now()) {
            stopTimer()
            pendingFinish = policy
            pendingFinishOptions = (offerFinalSet, advancingAfterNaturalEnd)
            return
        }

        WorkoutActivityLog.clear(session.id)
        session.endedAt = endedAt ?? Date()
        session.status = completed ? .completed : .abandoned
        session.totalSeconds = Int(session.endedAt!.timeIntervalSince(session.startedAt))
        // Debounced: the sync pass starts seconds later, after this is saved.
        NotificationCenter.default.post(name: .workoutRecordFinished, object: nil)

        // Snapshot after finalization but before `resetState()` clears the
        // session, so the Completion screen reports the finalized numbers.
        // A routine with no steps finishes instantly on start and has nothing
        // to celebrate, so it gets no Completion screen.
        let summary = (completed && !steps.isEmpty) ? completionSummary(for: session) : nil
        // The set that finished the workout, if it was a rep-counted
        // completion (a timed final clears `lastCompletedSet`; a skipped one
        // opts out). Fixed before `resetState()` clears the Runner.
        var finalTarget: (sessionId: UUID, step: Step, ownerAccountID: UUID?)?
        var finalSet: LastCompletedSet?
        if summary != nil, offerFinalSet, let last = lastCompletedSet,
           let step = steps.first(where: { $0.id == last.stepId }) {
            finalSet = loadCompletedSet(sessionId: session.id, step: step, setIndex: last.setIndex, caption: "最後のセット")
            finalTarget = finalSet == nil ? nil : (session.id, step, session.ownerAccountID)
        }

        resetState()
        completion = summary
        completionFinalSet = finalSet
        completionTarget = finalTarget
    }

    /// Reads the just-finalized session's completed work. Only `StepResult`s
    /// actually marked done are counted, so skipped sets never inflate the
    /// set count and an exercise counts only when at least one of its sets
    /// was completed.
    private func completionSummary(for session: Session) -> WorkoutCompletionSummary? {
        guard let modelContext else { return nil }
        let sessionId = session.id
        let results = (try? modelContext.fetch(FetchDescriptor<StepResult>(
            predicate: #Predicate<StepResult> { $0.sessionId == sessionId }
        ))) ?? []
        return WorkoutCompletionSummary.make(
            sessionId: sessionId,
            // The stored, truncated `totalSeconds` — what History shows too.
            duration: TimeInterval(session.totalSeconds),
            results: results,
            steps: steps,
            bodyWeightKg: WorkoutCalorieEstimator.bodyWeightKg(for: session, modelContext: modelContext)
        )
    }

    private func resetState() {
        stopTimer()
        if advancingAfterNaturalEnd {
            // The workout completed by its last rest running out: that
            // rest's request stays the system's to deliver.
            restNotificationGeneration &+= 1
        } else {
            cancelRestNotification()
        }
        invalidateAttention()
        clearDrops()
        phase = .done
        currentStepIndex = 0
        currentSetIndex = 0
        currentReps = 0
        currentWeightKg = nil
        currentDuration = DurationEntry()
        restDeadline = nil
        remainingSeconds = 0
        needsAttention = false
        sessionId = nil
        routineId = nil
        routine = nil
        steps = []
        supersetMembers = []
        supersetPlan = nil
        session = nil
        lastCompletedSet = nil
        RunnerPersistence.clear(scope: scope)
    }

    @discardableResult
    private func recordStepResult(done: Bool, actualReps: Int?, weightKg: Double?, actualDurationSeconds: Int? = nil) -> StepResult? {
        guard let modelContext, let sessionId, let step = currentStep else { return nil }
        // Snapshot rules (first-written planned sets, first-sibling exercise
        // identity, owner from the parent session) live in `StepResultWriter`,
        // shared with Free Workout.
        let result = StepResultWriter.record(
            in: modelContext,
            sessionId: sessionId,
            ownerAccountID: session?.ownerAccountID,
            step: step,
            setIndex: currentSetIndex,
            done: done,
            actualReps: actualReps,
            weightKg: weightKg,
            actualDurationSeconds: actualDurationSeconds,
            plannedSets: .firstWritten
        )
        // From the workout's frozen supersets, never the routine as it is now.
        let execution = supersetPlan?.execution(of: step.id)
        result.supersetGroupIdAtExecution = execution?.groupId
        result.supersetPositionAtExecution = execution?.position
        // A superset member's plan is the one frozen at the start.
        if execution != nil, let frozen = frozenSets(of: step.id) { result.plannedSetsAtExecution = frozen }
        // The end time offered when a long-running workout is ended early.
        if done { WorkoutActivityLog.recordSet(of: sessionId) }
        return result
    }

    private func restoredRepsForCurrentPosition() -> Int {
        guard let modelContext, let sessionId, let step = currentStep else {
            return currentStep?.repsTarget ?? 0
        }
        let stepId = step.id
        let setIndex = currentSetIndex
        let descriptor = FetchDescriptor<StepResult>(
            predicate: #Predicate<StepResult> {
                $0.sessionId == sessionId && $0.stepId == stepId && $0.setIndex == setIndex
            }
        )
        let recordedReps = (try? modelContext.fetch(descriptor).first)?.actualReps
        return max(0, recordedReps ?? step.repsTarget)
    }

    /// After moving back onto a set: a set that already has a result shows the
    /// weight recorded for it (`nil` if none); a set with no result keeps the
    /// value on screen, so going back never silently drops an entered load.
    private func restoreWeightForCurrentPosition() {
        guard let modelContext, let sessionId, let step = currentStep else { return }
        let stepId = step.id
        let setIndex = currentSetIndex
        let descriptor = FetchDescriptor<StepResult>(
            predicate: #Predicate<StepResult> {
                $0.sessionId == sessionId && $0.stepId == stepId && $0.setIndex == setIndex
            }
        )
        if let recorded = try? modelContext.fetch(descriptor).first {
            currentWeightKg = recorded.weightKg
            currentDuration = DurationEntry(totalSeconds: recorded.actualDurationSeconds)
        } else {
            currentDuration = DurationEntry()
        }
    }

    private func fetchSteps(routineId: UUID) -> [Step] {
        guard let modelContext else { return [] }
        let descriptor = FetchDescriptor<Step>(
            predicate: #Predicate<Step> { $0.routineId == routineId },
            sortBy: [SortDescriptor(\Step.order, order: .forward)]
        )
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    private func startTimer() {
        stopTimer()
        tick()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in
                self.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// Internal so tests can drive the countdown with their own clock.
    func tick() {
        guard phase == .rest, let deadline = restDeadline else {
            remainingSeconds = 0
            return
        }
        let remaining = max(0, Int(ceil(deadline.timeIntervalSince(now()))))
        remainingSeconds = remaining
        if remaining <= 0 {
            onRestFinished()
        }
    }

    /// The natural end: the deadline itself passed. The request is not taken
    /// back — the system may not have delivered it yet — only late
    /// authorization and add answers for it are dropped. The app sounds only
    /// when it was active across the deadline and is on time, since in the
    /// foreground the system shows nothing (there is no `willPresent`
    /// delegate). Manual ends go through `cancelRestNotification()` instead.
    private func onRestFinished() {
        let deadline = restDeadline
        stopTimer()
        restNotificationGeneration &+= 1
        if let sessionId, let deadline { naturallyEndedRest = (sessionId, deadline) }
        phase = .exercise
        restDeadline = nil
        if let deadline { signalExpiryIfOnTime(deadline: deadline) }
        advanceAfterNaturalEnd()
    }

    private func advanceAfterNaturalEnd() {
        advancingAfterNaturalEnd = true
        defer { advancingAfterNaturalEnd = false }
        advanceAfterRest()
    }

    private func signalExpiryIfOnTime(deadline: Date) {
        let onTime = now().timeIntervalSince(deadline) <= RestTimerStore.expiryFeedbackTolerance
        let activeAcrossDeadline = activeSince.map { $0 <= deadline } ?? false
        guard onTime, activeAcrossDeadline, soundedDeadline != deadline, let sessionId else { return }
        soundedDeadline = deadline
        attentionGeneration &+= 1
        let generation = attentionGeneration
        needsAttention = true
        if let expiryFeedback {
            expiryFeedback()
        } else {
            SoundHapticManager.playRestEndFeedback(
                soundEnabled: settings.soundEnabled, hapticsEnabled: settings.hapticsEnabled)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self,
                  generation == self.attentionGeneration,
                  self.phase == .exercise,
                  self.sessionId == sessionId
            else { return }
            self.needsAttention = false
        }
    }

    private func scheduleRestNotification() {
        guard let sessionId else { return }
        cancelRestNotification(for: sessionId)
        guard settings.notificationsEnabled, restDeadline != nil else { return }
        let generation = restNotificationGeneration
        notificationManager.getAuthorizationStatus { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self,
                      generation == self.restNotificationGeneration,
                      self.phase == .rest,
                      self.sessionId == sessionId,
                      let deadline = self.restDeadline,
                      deadline > self.now(),
                      self.settings.notificationsEnabled,
                      status == .authorized || status == .provisional
                else { return }
                self.notificationManager.scheduleRestNotification(
                    deadline: deadline,
                    identifier: self.restNotificationIdentifier(for: sessionId)
                ) { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let registrationIsCurrent =
                            generation == self.restNotificationGeneration &&
                            self.phase == .rest &&
                            self.sessionId == sessionId &&
                            self.restDeadline == deadline &&
                            self.settings.notificationsEnabled
                        guard !registrationIsCurrent else { return }
                        // This rest ran out on its own: its request is the
                        // system's to deliver, not to take back.
                        if let ended = self.naturallyEndedRest, ended.sessionId == sessionId,
                           ended.deadline == deadline, self.settings.notificationsEnabled {
                            return
                        }

                        self.notificationManager.removeNotification(
                            identifier: self.restNotificationIdentifier(for: sessionId)
                        )
                        let newerScheduleOwnsIdentifier =
                            self.phase == .rest &&
                            self.sessionId == sessionId &&
                            self.settings.notificationsEnabled &&
                            (self.restDeadline ?? .distantPast) > self.now()
                        if newerScheduleOwnsIdentifier {
                            self.scheduleRestNotification()
                        }
                    }
                }
            }
        }
    }

    private func cancelRestNotification(for sessionId: UUID? = nil) {
        restNotificationGeneration &+= 1
        // Taking the request back is explicit, so a late add goes too.
        naturallyEndedRest = nil
        guard let sessionId = sessionId ?? self.sessionId else { return }
        notificationManager.removeNotification(identifier: restNotificationIdentifier(for: sessionId))
    }

    private func invalidateCompleteContext() {
        completeGeneration &+= 1
    }

    private func restNotificationIdentifier(for sessionId: UUID) -> String {
        "rest.\(sessionId.uuidString)"
    }

    private func invalidateAttention() {
        attentionGeneration &+= 1
        needsAttention = false
    }

    // MARK: - Drop sets

    /// Whether a drop can be added now: to a rep-counted exercise's working
    /// set before it is completed, after the drop on screen, or during the
    /// rest of a completed working set.
    var canAddDrop: Bool {
        guard isRunning, currentStepTracksReps else { return false }
        switch phase {
        case .exercise: return true
        case .rest: return restParentResult() != nil
        case .done: return false
        }
    }

    /// Whether a drop added or on screen can be removed.
    var canRemoveDrop: Bool {
        isRunning && phase == .exercise && (drop != nil || queuedDropCount > 0)
    }

    /// Adds a drop to the current working set. Before the set is completed it
    /// is queued, so completing the set goes straight to it, with no rest.
    /// During that set's rest it ends the rest (kept, see `removeDrop`) and
    /// opens the drop at once.
    func addDrop() {
        guard canAddDrop else { return }
        switch phase {
        case .exercise:
            queuedDropCount += 1
            saveState()
        case .rest:
            guard let parent = restParentResult(), let deadline = restDeadline else { return }
            heldRest = (deadline, restStartedAt)
            invalidateCompleteContext()
            invalidateAttention()
            stopTimer()
            cancelRestNotification()
            restDeadline = nil
            remainingSeconds = 0
            phase = .exercise
            enterDrop(parent: parent)
            saveState()
        case .done:
            return
        }
    }

    /// Removes one drop not yet recorded: a queued one first, else the one on
    /// screen. Removing the last open drop ends the group: the rest it ended
    /// comes back with its own deadline when that is still ahead.
    func removeDrop() {
        guard canRemoveDrop else { return }
        if queuedDropCount > 0 {
            queuedDropCount -= 1
            saveState()
            return
        }
        guard let entry = drop else { return }
        invalidateCompleteContext()
        drop = nil
        finishDropGroup(parentResultId: entry.parentResultId, cancelled: true)
    }

    /// Writes the drop on screen (done or skipped) under its chosen id, then
    /// opens the next queued drop or ends the group. A write that is refused
    /// or not saved leaves the drop on screen, so nothing moves on as if it
    /// had been recorded.
    private func closeDrop(done: Bool) {
        guard let modelContext, let sessionId, let step = currentStep, let entry = drop else { return }
        // The id must be on disk before the row it names (#293): a relaunch
        // after the write then finds the row instead of writing a second
        // drop. When it cannot be saved, nothing is written.
        guard saveState() else {
            saveIssue = .recordNotSaved
            return
        }
        let outcome = StepResultWriter.insertDrop(
            in: modelContext, id: entry.resultId, sessionId: sessionId,
            ownerAccountID: session?.ownerAccountID, step: step, parentResultId: entry.parentResultId,
            done: done, actualReps: done ? currentReps : nil,
            weightKg: done && currentStepAcceptsWeight ? currentWeightKg : nil
        )
        let result: StepResult
        switch outcome {
        case .refused:
            return
        case let .alreadyRecorded(existing):
            result = existing
        case let .inserted(inserted):
            if done { WorkoutActivityLog.recordSet(of: sessionId) }
            // A drop runs in its working set's place in the superset.
            if let parent = parentResult(entry.parentResultId) {
                inserted.supersetGroupIdAtExecution = parent.supersetGroupIdAtExecution
                inserted.supersetPositionAtExecution = parent.supersetPositionAtExecution
            }
            do {
                try saveContext(modelContext)
            } catch {
                modelContext.delete(inserted)
                saveIssue = .recordNotSaved
                return
            }
            result = inserted
        }
        if done { lastCompletedSet = loadLastCompletedSet(stepId: step.id, setIndex: result.setIndex) }
        continueAfterDrop(parentResultId: entry.parentResultId)
    }

    /// After a drop was written: the next queued drop, or the group's end.
    private func continueAfterDrop(parentResultId: UUID) {
        guard let parent = parentResult(parentResultId) else {
            drop = nil
            queuedDropCount = 0
            finishDropGroup(parentResultId: parentResultId, cancelled: false)
            return
        }
        if queuedDropCount > 0 {
            queuedDropCount -= 1
            enterDrop(parent: parent)
            saveState()
            return
        }
        drop = nil
        finishDropGroup(parentResultId: parentResultId, cancelled: false)
    }

    /// The group has no open drop left. A rest held for a removed drop comes
    /// back with its own deadline, under a new identity, if still ahead (an
    /// expired one is over: the Runner moves on). Otherwise the group's rest
    /// starts once — when anything in it was done — or the Runner moves on.
    private func finishDropGroup(parentResultId: UUID, cancelled: Bool) {
        let held = heldRest
        heldRest = nil
        if cancelled, let held {
            if held.deadline > now() {
                resumeRest(held)
            } else {
                advanceAfterRest()
            }
            return
        }
        guard let step = currentStep else {
            finishSession(completed: true)
            return
        }
        restAfterSet(step, anyDone: groupHasDoneSet(parentResultId))
    }

    private func resumeRest(_ held: (deadline: Date, startedAt: Date?)) {
        invalidateAttention()
        phase = .rest
        naturallyEndedRest = nil
        soundedDeadline = nil
        restIdentity = UUID()
        restStartedAt = held.startedAt ?? now()
        restDeadline = held.deadline
        startTimer()
        scheduleRestNotification()
        saveState()
    }

    private func enterDrop(parent: StepResult) {
        let siblings = currentRecord()
        let existing = siblings.filter { DropParentLink.isDrop($0) && $0.dropParentResultId == parent.id }.count
        let labels = SetTypeNumbering.labels(forResults: siblings)
        var setNumber = parent.setIndex + 1
        if case let .working(n)? = labels[parent.id] { setNumber = n }
        drop = DropEntry(parentResultId: parent.id, resultId: UUID(), number: existing + 1, setNumber: setNumber)
        invalidateCompleteContext()
    }

    private func clearDrops() {
        drop = nil
        queuedDropCount = 0
        heldRest = nil
    }

    private func currentRecord() -> [StepResult] {
        guard let modelContext, let sessionId, let step = currentStep else { return [] }
        return StepResultWriter.results(in: modelContext, sessionId: sessionId, stepId: step.id)
    }

    /// A recorded working set of the current record and owner, by id.
    private func parentResult(_ id: UUID) -> StepResult? {
        currentRecord().first {
            $0.id == id && $0.ownerAccountID == session?.ownerAccountID && DropParentLink.isWorking($0)
        }
    }

    /// The working set whose rest is running: the planned set just completed.
    private func restParentResult() -> StepResult? {
        guard phase == .rest else { return nil }
        return currentRecord().first {
            $0.setIndex == currentSetIndex && $0.done && $0.ownerAccountID == session?.ownerAccountID
                && DropParentLink.isWorking($0)
        }
    }

    private func groupHasDoneSet(_ parentResultId: UUID) -> Bool {
        currentRecord().contains {
            $0.done && ($0.id == parentResultId || $0.dropParentResultId == parentResultId)
        }
    }

    /// Brings back the drop being entered after a relaunch. Both ids or none:
    /// half a drop is dropped. Its set must still be a working set of this
    /// record and owner, or the drop is dropped. A result already written
    /// under the drop's id means the write landed before the state did: it
    /// is not written again, and the Runner carries on from there.
    private func restoreDrop(_ state: RunnerPersistentState) {
        clearDrops()
        queuedDropCount = max(0, state.queuedDropCount ?? 0)
        guard let parentId = state.currentDropParentResultId, let resultId = state.currentDropResultId else { return }
        guard let parent = parentResult(parentId) else {
            queuedDropCount = 0
            return
        }
        heldRest = state.restDeadline.map { ($0, state.restStartedAt) }
        let record = currentRecord()
        if let written = record.first(where: { $0.id == resultId }) {
            guard DropParentLink.isDrop(written), written.dropParentResultId == parentId else {
                clearDrops()
                return
            }
            continueAfterDrop(parentResultId: parentId)
            return
        }
        enterDrop(parent: parent)
        // The id saved, not a new one: the write this drop is waiting for is
        // the one named in the state.
        if let entry = drop {
            drop = DropEntry(parentResultId: entry.parentResultId, resultId: resultId, number: entry.number, setNumber: entry.setNumber)
        }
    }

    /// A restored set that is already recorded comes back with what was
    /// recorded, not with older typed values the state may still carry — the
    /// state behind its row when the process ended (#293). Completing it
    /// again then rewrites the same values. The row decides; a drop sharing
    /// nothing with this set is never read as it.
    private func adoptRecordedValuesForCurrentSet() {
        guard let modelContext, let sessionId, let step = currentStep else { return }
        let stepId = step.id
        let setIndex = currentSetIndex
        let descriptor = FetchDescriptor<StepResult>(
            predicate: #Predicate<StepResult> {
                $0.sessionId == sessionId && $0.stepId == stepId && $0.setIndex == setIndex
            }
        )
        guard let recorded = (try? modelContext.fetch(descriptor))?.first(where: { !DropParentLink.isDrop($0) }) else { return }
        if let reps = recorded.actualReps { currentReps = max(0, reps) }
        currentWeightKg = SetWeight.validated(recorded.weightKg)
        if let seconds = recorded.actualDurationSeconds { currentDuration = DurationEntry(totalSeconds: seconds) }
    }

    /// True once the state is on disk (`RunnerPersistence.save`).
    @discardableResult
    private func saveState() -> Bool {
        guard let sessionId, let routineId else { return false }
        let state = RunnerPersistentState(
            sessionId: sessionId,
            routineId: routineId,
            phase: phase,
            stepIndex: currentStepIndex,
            setIndex: currentSetIndex,
            currentReps: currentReps,
            currentWeightKg: currentWeightKg,
            durationStepId: currentDuration == DurationEntry() ? nil : currentStep?.id,
            durationMinutes: currentDuration == DurationEntry() ? nil : currentDuration.minutes,
            durationSeconds: currentDuration == DurationEntry() ? nil : currentDuration.seconds,
            restDeadline: phase == .rest ? restDeadline : heldRest?.deadline,
            lastUpdatedAt: Date(),
            lastCompletedStepId: lastCompletedSet?.stepId,
            lastCompletedSetIndex: lastCompletedSet?.setIndex,
            restIdentity: phase == .rest ? restIdentity : nil,
            restStartedAt: phase == .rest ? restStartedAt : heldRest?.startedAt,
            currentDropParentResultId: drop?.parentResultId,
            currentDropResultId: drop?.resultId,
            queuedDropCount: queuedDropCount > 0 ? queuedDropCount : nil,
            supersetMembers: supersetMembers.isEmpty ? nil : supersetMembers
        )
        let saved = RunnerPersistence.save(state, scope: scope)
        if !saved, saveIssue == nil { saveIssue = .progressNotSaved }
        return saved
    }

    private func restoreIfPossible() {
        guard let modelContext, let state = RunnerPersistence.load(scope: scope) else { return }

        let sessionDescriptor = FetchDescriptor<Session>(predicate: #Predicate<Session> { $0.id == state.sessionId })
        let routineDescriptor = FetchDescriptor<Routine>(predicate: #Predicate<Routine> { $0.id == state.routineId })

        guard let session = try? modelContext.fetch(sessionDescriptor).first,
              let routine = try? modelContext.fetch(routineDescriptor).first else {
            cancelRestNotification(for: state.sessionId)
            RunnerPersistence.clear(scope: scope)
            return
        }

        if session.status != .inProgress {
            cancelRestNotification(for: state.sessionId)
            RunnerPersistence.clear(scope: scope)
            return
        }

        // Out of scope: somebody else's workout, or ours before the account is
        // confirmed. Return without clearing — unlike a finished or deleted
        // session, this one is still resumable, just not by whoever is holding
        // the phone right now.
        guard scope.matches(ownerAccountID: session.ownerAccountID) else { return }

        self.session = session
        self.routine = routine
        self.sessionId = session.id
        self.routineId = routine.id
        self.steps = fetchSteps(routineId: routine.id)
        // The supersets it started with; older state had none.
        self.supersetMembers = state.supersetMembers ?? []
        rebuildSupersetPlan()
        self.currentStepIndex = min(state.stepIndex, max(0, steps.count - 1))
        self.currentSetIndex = max(0, state.setIndex)
        self.currentReps = max(0, state.currentReps ?? currentStep?.repsTarget ?? 0)
        self.currentWeightKg = SetWeight.validated(state.currentWeightKg)
        // Only onto the step it was typed for: the saved position is the set
        // index, the step id guards against the steps having changed.
        if let stepId = state.durationStepId, stepId == currentStep?.id {
            self.currentDuration = DurationEntry(minutes: state.durationMinutes ?? "", seconds: state.durationSeconds ?? "")
        } else {
            self.currentDuration = DurationEntry()
        }
        self.phase = state.phase
        // Outside a rest the saved deadline is a held rest (a drop's), never
        // a running one.
        self.restDeadline = state.phase == .rest ? state.restDeadline : nil
        self.remainingSeconds = 0
        // Only a target that still names a done rep-counted set of this
        // session comes back; anything else is dropped.
        if let stepId = state.lastCompletedStepId, let setIndex = state.lastCompletedSetIndex {
            self.lastCompletedSet = loadLastCompletedSet(stepId: stepId, setIndex: setIndex)
        } else {
            self.lastCompletedSet = nil
        }

        if phase == .exercise {
            restoreDrop(state)
            if drop == nil { adoptRecordedValuesForCurrentSet() }
        }

        // The saved rest only: one a restored drop group just started is
        // already running under its own identity.
        if state.phase == .rest {
            if let deadline = restDeadline, deadline > now() {
                // The saved identity only: one is never made up to match an
                // Activity left by an earlier process.
                restIdentity = state.restIdentity ?? UUID()
                // Older state has no start; the step's rest is the best
                // estimate. Never later than now.
                let seconds = TimeInterval(currentRestSeconds)
                restStartedAt = min(now(), state.restStartedAt ?? deadline.addingTimeInterval(-seconds))
                startTimer()
                scheduleRestNotification()
                // A new identity is saved before any Activity is asked for it.
                if state.restIdentity == nil { saveState() }
            } else {
                // Ran out before this launch: the notification's, so it is
                // neither taken back nor sounded now.
                restDeadline = nil
                phase = .exercise
                restNotificationGeneration &+= 1
                advanceAfterNaturalEnd()
            }
        }
    }
}

// MARK: - Supersets (#295)

extension RunnerViewModel {
    /// What the superset on screen is, for the Runner: its letter, the round
    /// and how many rounds it has. Nil outside a superset.
    struct SupersetStatus: Equatable {
        let letter: String
        let round: Int
        let rounds: Int
        let position: Int
        let memberCount: Int
        /// The rest after this set: 0 inside a round.
        let restsAfter: Bool
    }

    var supersetStatus: SupersetStatus? {
        guard let plan = supersetPlan, let step = currentStep,
              let slot = plan.slot(step.id, setIndex: currentSetIndex),
              let groupId = slot.groupId, let round = slot.round, let position = slot.position else { return nil }
        var letters: [UUID: String] = [:]
        for case let .superset(group) in plan.blocks where letters[group.id] == nil {
            letters[group.id] = letters.count < 26 ? String(UnicodeScalar(65 + letters.count)!) : "\(letters.count + 1)"
        }
        guard let letter = letters[groupId],
              let group = plan.blocks.lazy.compactMap({ block -> SupersetPlan.Group? in
                  if case let .superset(group) = block, group.id == groupId { return group }
                  return nil
              }).first else { return nil }
        return SupersetStatus(letter: letter, round: round + 1, rounds: group.rounds, position: position,
                              memberCount: group.members.count, restsAfter: slot.endsRound)
    }

    /// The grouped steps of a routine as they are at the start: valid groups
    /// only (`SupersetPlan`), so invalid data runs as plain exercises.
    fileprivate static func freezeSupersets(_ steps: [Step], routineId: UUID) -> [RunnerSupersetMember] {
        let plan = SupersetPlan(routineId: routineId, steps: steps)
        return plan.blocks.flatMap { block -> [RunnerSupersetMember] in
            guard case let .superset(group) = block else { return [] }
            return group.members.map {
                RunnerSupersetMember(stepId: $0.stepId, groupId: group.id, order: $0.order, sets: $0.sets, restSeconds: $0.restSeconds)
            }
        }
    }

    /// The plan from the frozen members and the steps. A frozen member keeps
    /// its group, place, sets and rest; a step not frozen runs plain, as the
    /// routine has it. A member no longer in the routine drops out (a group
    /// left with one member runs plain, `SupersetPlan`).
    fileprivate func rebuildSupersetPlan() {
        guard !supersetMembers.isEmpty, let routineId else {
            supersetPlan = nil
            return
        }
        let frozen = Dictionary(supersetMembers.map { ($0.stepId, $0) }, uniquingKeysWith: { first, _ in first })
        // A group stands where its first member stands now; inside it, the
        // members keep their frozen order.
        var anchors: [UUID: Int] = [:]
        for (index, step) in steps.enumerated() {
            if let member = frozen[step.id], anchors[member.groupId] == nil { anchors[member.groupId] = index }
        }
        let ranks = Dictionary(supersetMembers.sorted { ($0.order, $0.stepId.uuidString) < ($1.order, $1.stepId.uuidString) }
            .enumerated().map { ($0.element.stepId, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let width = supersetMembers.count + 1
        let items = steps.enumerated().map { index, step -> SupersetPlan.Item in
            if let member = frozen[step.id], let anchor = anchors[member.groupId] {
                return SupersetPlan.Item(stepId: step.id, routineId: routineId, order: anchor * width + (ranks[step.id] ?? 0),
                                         sets: member.sets, restSeconds: member.restSeconds, groupId: member.groupId)
            }
            return SupersetPlan.Item(stepId: step.id, routineId: routineId, order: index * width,
                                     sets: step.sets, restSeconds: step.restSeconds, groupId: nil)
        }
        let plan = SupersetPlan(routineId: routineId, items: items)
        let hasGroup = plan.blocks.contains { if case .superset = $0 { return true } else { return false } }
        supersetPlan = hasGroup ? plan : nil
    }

    /// The planned sets of the exercise on screen: a superset member's frozen
    /// count, else the routine's, as before.
    var currentPlannedSets: Int {
        guard let step = currentStep else { return 0 }
        return plannedSets(for: step)
    }

    func plannedSets(for step: Step) -> Int {
        frozenSets(of: step.id) ?? step.sets
    }

    /// A grouped member's sets as frozen at the start (nil for a plain step
    /// or no superset).
    fileprivate func frozenSets(of stepId: UUID) -> Int? {
        guard let plan = supersetPlan, plan.execution(of: stepId) != nil else { return nil }
        return supersetMembers.first { $0.stepId == stepId }?.sets
    }

    fileprivate var isInSuperset: Bool {
        guard let plan = supersetPlan, let step = currentStep else { return false }
        return plan.slot(step.id, setIndex: currentSetIndex)?.groupId != nil
    }

    /// The rest after the current set, as it would start.
    fileprivate var currentRestSeconds: Int {
        guard let step = currentStep else { return 0 }
        if let slot = supersetPlan?.slot(step.id, setIndex: currentSetIndex), slot.groupId != nil {
            return slot.restAfterSeconds
        }
        return step.restSeconds
    }

    fileprivate func stepIndex(of stepId: UUID) -> Int? {
        steps.firstIndex { $0.id == stepId }
    }

    /// The slots after the current position. Off the plan (the routine
    /// changed under a restored workout), the slots of later exercises and of
    /// later sets of this one.
    fileprivate func slotsAfterCurrent(in plan: SupersetPlan) -> ArraySlice<SupersetPlan.Slot> {
        guard let step = currentStep else { return [] }
        if let index = plan.slots.firstIndex(where: { $0.stepId == step.id && $0.setIndex == currentSetIndex }) {
            return plan.slots[(index + 1)...]
        }
        let current = currentStepIndex
        let set = currentSetIndex
        guard let first = plan.slots.firstIndex(where: { slot in
            guard let index = stepIndex(of: slot.stepId) else { return false }
            return index > current || (index == current && slot.setIndex > set)
        }) else { return [] }
        return plan.slots[first...]
    }

    fileprivate func nextSlot() -> SupersetPlan.Slot? {
        guard let plan = supersetPlan else { return nil }
        return slotsAfterCurrent(in: plan).first
    }

    fileprivate func previousSlot() -> SupersetPlan.Slot? {
        guard let plan = supersetPlan, let step = currentStep else { return nil }
        if let index = plan.slots.firstIndex(where: { $0.stepId == step.id && $0.setIndex == currentSetIndex }) {
            return index > 0 ? plan.slots[index - 1] : nil
        }
        let current = currentStepIndex
        let set = currentSetIndex
        return plan.slots.last { slot in
            guard let index = stepIndex(of: slot.stepId) else { return false }
            return index < current || (index == current && slot.setIndex < set)
        }
    }

    /// Onto a planned set in superset order. Changing exercise brings that
    /// exercise's last recorded load back, never the other exercise's.
    fileprivate func move(toStepIndex index: Int, setIndex: Int, from step: Step) {
        let changesExercise = steps[index].id != step.id
        currentStepIndex = index
        currentSetIndex = setIndex
        if changesExercise { currentWeightKg = lastRecordedWeight(for: steps[index]) }
        phase = .exercise
        currentReps = currentStep?.repsTarget ?? 0
        currentDuration = DurationEntry()
        saveState()
    }

    private func lastRecordedWeight(for step: Step) -> Double? {
        guard let modelContext, let sessionId else { return nil }
        return StepResultWriter.results(in: modelContext, sessionId: sessionId, stepId: step.id)
            .filter { $0.done && DropParentLink.isWorking($0) && $0.weightKg != nil }
            .max { $0.setIndex < $1.setIndex }?.weightKg
    }

    /// After a set (and its drops) is processed. In a superset there is no
    /// rest inside a round; at the round's end its rest starts once, when
    /// anything in the round was done, and is skipped when all of it was
    /// skipped. A plain exercise rests as before when anything was done.
    fileprivate func restAfterSet(_ step: Step, anyDone: Bool, offerFinalSet: Bool = true) {
        if let plan = supersetPlan, let slot = plan.slot(step.id, setIndex: currentSetIndex), slot.groupId != nil {
            if slot.endsRound, roundHasDoneSet(slot, in: plan) {
                startRest(seconds: slot.restAfterSeconds)
            } else {
                advanceAfterRest(offerFinalSet: offerFinalSet)
            }
            return
        }
        if anyDone {
            startRest(for: step)
        } else {
            advanceAfterRest(offerFinalSet: offerFinalSet)
        }
    }

    /// Whether a working set or a drop of this round was done, by this
    /// session's owner. A drop counts for its parent's round.
    private func roundHasDoneSet(_ slot: SupersetPlan.Slot, in plan: SupersetPlan) -> Bool {
        guard let modelContext, let sessionId, let groupId = slot.groupId, let round = slot.round else { return false }
        let members = Set(plan.slots.filter { $0.groupId == groupId }.map(\.stepId))
        let owner = session?.ownerAccountID
        let results = members.flatMap { StepResultWriter.results(in: modelContext, sessionId: sessionId, stepId: $0) }
            .filter { $0.ownerAccountID == owner }
        let records = results.map(SupersetPlan.RecordedSet.init)
        return results.contains { result in
            guard result.done,
                  let owning = plan.owningSlot(of: SupersetPlan.RecordedSet(result), among: records, numbering: .setIndex)
            else { return false }
            return owning.groupId == groupId && owning.round == round
        }
    }
}

