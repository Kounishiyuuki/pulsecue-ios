//
//  WorkoutCompletionSummary.swift
//  Pulse Cue
//
//  Transient snapshot of a workout that has just finished. It exists only to
//  drive the Workout Completion screen: it is never persisted, has no
//  SwiftData model, and adds nothing to the schema. Every value is derived
//  from the already-finalized `Session` and its `StepResult`s at the moment
//  the session ends, before the Runner resets its state.
//

import Foundation
import SwiftData

struct WorkoutCompletionSummary: Equatable {
    let sessionId: UUID
    /// The finalized session's duration (`Session.totalSeconds`), never
    /// recomputed from the current time.
    let duration: TimeInterval
    /// Exercises with at least one completed set. A skipped exercise (no set
    /// marked done) is not counted. Counted per step, so the same exercise
    /// added twice counts twice.
    let completedExerciseCount: Int
    /// `StepResult`s actually marked done. Skipped sets are not counted.
    let completedSetCount: Int
    /// Sum of `actualReps` over done sets of rep-counted exercises (see
    /// `WorkoutSetSemantics`); a set with no reps adds 0.
    let totalReps: Int
    /// Sum of weight × reps, in kg, over done sets of load-bearing exercises
    /// that recorded both (see `WorkoutSetSemantics`).
    let totalVolumeKg: Double
    /// Estimated energy burned, whole kcal (see `WorkoutCalorieEstimator`);
    /// `nil` when no body weight was logged by the workout's day or the
    /// duration is not positive — never a guess.
    let estimatedCalories: Int?

    init(
        sessionId: UUID,
        duration: TimeInterval,
        completedExerciseCount: Int,
        completedSetCount: Int,
        totalReps: Int = 0,
        totalVolumeKg: Double = 0,
        estimatedCalories: Int? = nil
    ) {
        self.sessionId = sessionId
        self.duration = duration
        self.completedExerciseCount = completedExerciseCount
        self.completedSetCount = completedSetCount
        self.totalReps = totalReps
        self.totalVolumeKg = totalVolumeKg
        self.estimatedCalories = estimatedCalories
    }

    /// The one calculation behind the Completion screen and History detail,
    /// for Runner and Free Workout sessions alike. `duration` is the
    /// finalized session's, supplied by the caller. `results` are the
    /// session's current results — an overwritten set counts with its new
    /// values, a deleted one not at all. `steps` only resolve the exercise of
    /// results that predate the V14 snapshot. `bodyWeightKg` comes from
    /// `WorkoutCalorieEstimator.bodyWeightKg(for:modelContext:)`.
    static func make(
        sessionId: UUID,
        duration: TimeInterval,
        results: [StepResult],
        steps: [Step],
        bodyWeightKg: Double? = nil
    ) -> WorkoutCompletionSummary {
        let done = results.filter { $0.sessionId == sessionId && $0.done }
        let stepById = Dictionary(steps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reps = 0
        var volume = 0.0
        for result in done {
            let exerciseId = result.exerciseIdAtExecution ?? stepById[result.stepId]?.exerciseId
            guard WorkoutSetSemantics.countsReps(exerciseId: exerciseId), let setReps = result.actualReps
            else { continue }
            reps += max(0, setReps)
            if let weight = WorkoutSetSemantics.volumeWeight(exerciseId: exerciseId, weightKg: result.weightKg) {
                volume += weight * Double(max(0, setReps))
            }
        }
        return WorkoutCompletionSummary(
            sessionId: sessionId,
            duration: max(0, duration),
            completedExerciseCount: Set(done.map(\.stepId)).count,
            completedSetCount: done.count,
            totalReps: reps,
            // Weights are stored to 0.01 kg; rounding the sum drops float noise.
            totalVolumeKg: (volume * 100).rounded() / 100,
            estimatedCalories: WorkoutCalorieEstimator.estimatedCalories(bodyWeightKg: bodyWeightKg, duration: duration)
        )
    }

    /// "6,420 kg", "6,420.5 kg" — grouped, no forced trailing zero.
    static func volumeText(_ kg: Double) -> String {
        "\(kg.formatted(.number.precision(.fractionLength(0...2)).grouping(.automatic).locale(Locale(identifier: "en_US")))) kg"
    }
}

/// Estimated energy of a finished workout, from body weight and duration.
///
/// One workout-level MET for every session, whatever its exercises: sets do
/// not record how long a timed exercise actually ran, so a per-exercise MET
/// (running for a treadmill, say) would be a guess dressed up as precision.
/// 3.5 is the Compendium of Physical Activities value for resistance training,
/// multiple exercises, 8–15 repetitions at varied resistance (code 02054).
/// It is the conservative v1 choice over 6.0 for power lifting / body
/// building at vigorous effort (code 02050), since a session includes rest.
/// Derived, never stored, so it can be recalculated if the inputs change.
enum WorkoutCalorieEstimator {
    static let met = 3.5

    /// `MET × 3.5 × kg / 200 × minutes`, rounded to whole kcal (half away
    /// from zero). `nil` without a positive weight and duration.
    static func estimatedCalories(bodyWeightKg: Double?, duration: TimeInterval) -> Int? {
        guard let bodyWeightKg, bodyWeightKg > 0, duration > 0 else { return nil }
        let kcal = met * 3.5 * bodyWeightKg / 200 * (duration / 60)
        return Int(kcal.rounded())
    }

    /// The weight the workout was done at: the session owner's newest
    /// weigh-in on or before its start — never the target weight, another
    /// owner's log, or one from a later day. Keyed by the session's owner,
    /// not whoever is signed in now, so History reads what Completion did.
    @MainActor
    static func bodyWeightKg(for session: Session, modelContext: ModelContext) -> Double? {
        LatestBodyWeightResolver.latestWeightKg(
            scope: .owning(session.ownerAccountID),
            onOrBefore: session.startedAt,
            modelContext: modelContext
        )
    }

    static let disclaimer = "体重と運動時間から算出した推定値です"

    /// "245 kcal".
    static func text(_ kcal: Int) -> String { "\(kcal) kcal" }
}

/// What a done set of an exercise contributes to the summary. Read from
/// catalog metadata keyed by the persisted exercise id, so stored results
/// are never rewritten — an older timed set that still carries reps, or an
/// assisted set that carries its assistance weight, is simply not counted.
enum WorkoutSetSemantics {
    /// Timed movements have no repetitions; any stored count is ignored.
    /// Custom / unknown exercises count what they recorded.
    static func countsReps(exerciseId: String?) -> Bool {
        guard let exercise = exercise(exerciseId) else { return true }
        return !exercise.isDurationBased
    }

    /// The weight that counts toward volume, or `nil` when the set adds none.
    /// Only external load counts: a body weight is never guessed in, so a
    /// bodyweight movement contributes just the weight added to it (none
    /// recorded → 0). Assistance helps rather than loads, and timed sets have
    /// no reps. Custom / unknown exercises count whatever weight they recorded.
    static func volumeWeight(exerciseId: String?, weightKg: Double?) -> Double? {
        guard let weightKg else { return nil }
        guard let exercise = exercise(exerciseId) else { return weightKg }
        if exercise.isDurationBased || exercise.loadSemantics == .assistance { return nil }
        return weightKg
    }

    private static func exercise(_ id: String?) -> Exercise? {
        id.flatMap { ExerciseLibrary.exercise(for: ExerciseID(rawValue: $0)) }
    }
}

// MARK: - End time of a workout left running

/// Which end times a workout may be finished at when it has been running
/// long enough that it was probably left open by mistake.
///
/// The workout's duration (and so its estimated calories) is `end − start`.
/// Finishing hours later at "now" records the forgotten hours as training,
/// so past `confirmationThreshold` the finish asks for the end time. It never
/// shortens a workout by itself: "now" stays a valid choice, because some
/// people do train that long.
struct WorkoutEndTimePolicy: Equatable, Identifiable {
    var id: Date { now }
    static let confirmationThreshold: TimeInterval = 6 * 60 * 60

    let startedAt: Date
    /// When the last set was recorded, if this device saw it happen.
    let lastActivityAt: Date?
    let now: Date

    enum Issue: Equatable {
        case beforeStart
        case beforeLastActivity
        case inFuture
    }

    var needsConfirmation: Bool {
        now.timeIntervalSince(startedAt) >= Self.confirmationThreshold
    }

    /// The last recorded set, offered as the end time. Nil when there is no
    /// trustworthy time; the user then picks one, nothing is guessed.
    var suggestedEnd: Date? {
        guard let lastActivityAt, lastActivityAt >= startedAt, lastActivityAt <= now else { return nil }
        return lastActivityAt
    }

    /// The earliest end that keeps every recorded set inside the workout.
    var earliestEnd: Date { suggestedEnd ?? startedAt }

    func issue(for end: Date) -> Issue? {
        if end > now { return .inFuture }
        if end < startedAt { return .beforeStart }
        if let last = suggestedEnd, end < last { return .beforeLastActivity }
        return nil
    }

    /// `end` as it would be saved, or nil when it is not allowed. A time
    /// picker works in whole minutes, so a pick in the same minute as the
    /// earliest end (just before it, by seconds) means that end.
    func resolved(_ end: Date) -> Date? {
        let earliest = earliestEnd
        let candidate = (end < earliest && earliest.timeIntervalSince(end) < 60) ? earliest : end
        return issue(for: candidate) == nil ? candidate : nil
    }
}

/// When the last set of an in-progress workout was recorded, kept on this
/// device only (UserDefaults) so a relaunch still knows it. Not part of the
/// record: nothing is synced or backed up, and a workout without an entry
/// (recorded before this existed, or on another device) simply has none.
enum WorkoutActivityLog {
    private static let prefix = "workoutActivity.lastSetAt."

    private static func key(_ sessionId: UUID) -> String {
        prefix + sessionId.uuidString
    }

    static func recordSet(of sessionId: UUID, at date: Date = Date().addingTimeInterval(-(PulseCueUITestSupport.longWorkoutBackdate()?.sets ?? 0)),
                          defaults: UserDefaults = .standard) {
        defaults.set(date.timeIntervalSinceReferenceDate, forKey: key(sessionId))
    }

    static func lastSet(of sessionId: UUID, defaults: UserDefaults = .standard) -> Date? {
        guard let seconds = defaults.object(forKey: key(sessionId)) as? Double else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    static func clear(_ sessionId: UUID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(sessionId))
    }

    /// Drops entries of workouts no longer in progress here — ended on
    /// another device, deleted with an account's data — so none is left
    /// behind for good. Entries are per workout id, so none can apply to
    /// another workout either way.
    static func prune(keepingInProgress ids: Set<UUID>, defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let id = UUID(uuidString: String(key.dropFirst(prefix.count)))
            if id.map({ !ids.contains($0) }) ?? true { defaults.removeObject(forKey: key) }
        }
    }

    static func hasEntries(defaults: UserDefaults = .standard) -> Bool {
        defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix(prefix) }
    }
}
