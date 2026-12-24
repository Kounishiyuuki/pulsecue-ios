//
//  WorkoutProgress.swift
//  Pulse Cue
//
//  Pure, read-only derivations for the Home / Progress experience, built from
//  the existing History source of truth (`Session` + `StepResult` + `Routine`
//  + `Step`). No new persisted model, no schema change, nothing writes. The
//  callers fetch the snapshots once (on screen appear / History change) and
//  hand them to these functions — never per body render.
//
//  Every figure here is count / reps / duration based; strength figures from
//  recorded weights live in `StrengthProgress`. Nothing is invented (no
//  calories, no "muscle growth").
//

import Foundation

// MARK: - Home / weekly summary

/// A compact "recent training" snapshot for Home: this calendar week's volume
/// plus the most recent completed workout (which also drives "repeat").
struct HomeProgressSummary: Equatable {
    struct LastWorkout: Equatable {
        let date: Date
        let routineId: UUID
        let routineName: String
        let durationSeconds: Int
    }

    let weeklyWorkoutCount: Int
    let weeklyTrainingDays: Int
    let weeklyCompletedSets: Int
    let weeklyDurationSeconds: Int
    let lastWorkout: LastWorkout?

    var hasHistory: Bool { lastWorkout != nil }

    static let empty = HomeProgressSummary(
        weeklyWorkoutCount: 0, weeklyTrainingDays: 0, weeklyCompletedSets: 0,
        weeklyDurationSeconds: 0, lastWorkout: nil
    )

    /// Only `completed` sessions count as workouts. "This week" is the calendar
    /// week (`.weekOfYear`) containing `now`.
    /// A value that changes whenever this summary would.
    ///
    /// The screens observed `sessions.count` and `stepResults.count`, and the
    /// event that matters most changes neither: finishing a workout flips an
    /// existing `Session` to `.completed` and writes its duration, and marking
    /// a set done flips an existing `StepResult`. Both leave the arrays the
    /// same length, so Home and Training went on showing the previous workout
    /// as the last one and last week's totals as this week's.
    ///
    /// The fields below are exactly what `make` reads — including the routine
    /// names, because the summary *displays* one. Renaming the routine behind
    /// the last workout, or deleting it so the display falls back to
    /// 「ワークアウト」, changes what is on screen and must therefore change
    /// this. Nothing else about a routine is included: `make` never looks at
    /// the rest, and a signature that serialised whole models would recompute
    /// the summary every time an unrelated field was edited.
    ///
    /// An `Equatable` value rather than a hash. A hash of these fields would
    /// be smaller, but `Hasher` is seeded per process and collisions fail
    /// silently — and a collision here does not produce a wrong number, it
    /// produces a screen that never refreshes, which is the bug this exists to
    /// prevent.
    struct ChangeSignature: Equatable {
        fileprivate let sessions: [SessionMark]
        fileprivate let results: [ResultMark]
        fileprivate let routines: [RoutineMark]
    }

    fileprivate struct SessionMark: Equatable {
        let id: UUID
        let status: SessionStatus
        let startedAt: Date
        let totalSeconds: Int
        let routineId: UUID
    }

    fileprivate struct ResultMark: Equatable {
        let id: UUID
        let done: Bool
        let sessionId: UUID
    }

    /// Only the id and the name: the id decides which routine a session
    /// belongs to, the name is the only thing displayed.
    fileprivate struct RoutineMark: Equatable {
        let id: UUID
        let name: String
    }

    /// - Parameter routines: the same array passed to `make`. Order is the
    ///   query's and is stable; a reordering would cost one recompute, never a
    ///   missed one.
    static func changeSignature(
        sessions: [Session],
        results: [StepResult],
        routines: [Routine]
    ) -> ChangeSignature {
        ChangeSignature(
            sessions: sessions.map {
                SessionMark(
                    id: $0.id,
                    status: $0.status,
                    startedAt: $0.startedAt,
                    totalSeconds: $0.totalSeconds,
                    routineId: $0.routineId
                )
            },
            results: results.map {
                ResultMark(id: $0.id, done: $0.done, sessionId: $0.sessionId)
            },
            routines: routines.map {
                RoutineMark(id: $0.id, name: $0.name)
            }
        )
    }

    static func make(
        sessions: [Session],
        results: [StepResult],
        routines: [Routine],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> HomeProgressSummary {
        let completed = sessions.filter { $0.status == .completed }
        guard !completed.isEmpty else { return .empty }

        let week = calendar.dateInterval(of: .weekOfYear, for: now)
        let thisWeek = completed.filter { week?.contains($0.startedAt) ?? false }
        let weekSessionIds = Set(thisWeek.map(\.id))

        let days = Set(thisWeek.map { calendar.startOfDay(for: $0.startedAt) }).count
        let sets = results.filter { $0.done && weekSessionIds.contains($0.sessionId) }.count
        let duration = thisWeek.reduce(0) { $0 + $1.totalSeconds }

        // Most recent completed workout overall (id tie-break → deterministic).
        let last = completed.max {
            ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString)
        }
        let lastWorkout = last.map { session in
            LastWorkout(
                date: session.startedAt,
                routineId: session.routineId,
                routineName: routines.first { $0.id == session.routineId }?.name ?? "ワークアウト",
                durationSeconds: session.totalSeconds
            )
        }

        return HomeProgressSummary(
            weeklyWorkoutCount: thisWeek.count,
            weeklyTrainingDays: days,
            weeklyCompletedSets: sets,
            weeklyDurationSeconds: duration,
            lastWorkout: lastWorkout
        )
    }
}

// MARK: - Per-exercise progress

/// Recent progress for one exercise, matched by stable `exerciseId` (never
/// display name) — the same identity rule as `PreviousPerformanceQuery`.
struct ExerciseProgressInsight: Equatable, Identifiable {
    enum Trend: Equatable { case up, flat, down, unknown }

    let exerciseId: String
    let exerciseName: String
    /// Completed-set reps of the most recent session, in set order.
    let latestReps: [Int]
    /// The session before that, if any.
    let previousReps: [Int]?
    /// Best single completed set ever (a truthful reps-only personal best).
    let personalBestReps: Int

    var id: String { exerciseId }

    /// Best set of latest vs best set of previous.
    var trend: Trend {
        guard let previous = previousReps, let last = latestReps.max(), let prev = previous.max() else {
            return previousReps == nil ? .unknown : .flat
        }
        if last > prev { return .up }
        if last < prev { return .down }
        return .flat
    }
}

/// Recent progress for one timed exercise: how long it ran per workout.
/// A workout's figure is the sum of `actualDurationSeconds` over the done
/// sets of every step of that exercise in that session — the same "one
/// workout's total" the set editor's 前回 line reads. Only recorded
/// durations count: a done timed set from before durations were entered
/// reads as "実施済み" elsewhere and is never turned into a time here.
struct ExerciseDurationProgressInsight: Equatable, Identifiable {
    let exerciseId: String
    let exerciseName: String
    /// The most recent workout with a recorded duration, in seconds.
    let latestSeconds: Int
    /// The one before that, if any.
    let previousSeconds: Int?
    /// The longest workout total ever.
    let bestSeconds: Int

    var id: String { exerciseId }

    /// Longer than last time reads as up.
    var trend: ExerciseProgressInsight.Trend {
        guard let previousSeconds else { return .unknown }
        if latestSeconds > previousSeconds { return .up }
        if latestSeconds < previousSeconds { return .down }
        return .flat
    }
}

enum WorkoutProgressQuery {

    /// A value that changes whenever `exerciseInsights` would return something
    /// different.
    ///
    /// Separate from `HomeProgressSummary.ChangeSignature` because the two
    /// derivations read different things. The weekly summary never looks at a
    /// rep count or at which step a set belonged to; these insights are built
    /// from almost nothing else. Folding them into one signature would make
    /// Home recompute its totals every time a rep was edited, and — the way it
    /// actually went wrong — left the insights cache blind to every edit that
    /// kept the row count the same.
    ///
    /// The session side is deliberately absent: `exerciseInsights` reads a
    /// session's `status` and `startedAt`, both already carried by the summary
    /// signature that travels alongside this one.
    struct InsightSignature: Equatable {
        fileprivate let results: [ResultMark]
        fileprivate let steps: [StepMark]
    }

    /// What a set contributes: whether it counts, how many reps, and which
    /// exercise and position it belongs to. Editing any of them changes a
    /// number on screen while leaving the array the same length.
    fileprivate struct ResultMark: Equatable {
        let id: UUID
        let done: Bool
        let actualReps: Int?
        let actualDurationSeconds: Int?
        /// The strength figures on the Progress screen are built from it.
        let weightKg: Double?
        let sessionId: UUID
        let stepId: UUID
        let setIndex: Int
        let exerciseIdAtExecution: String?
        let exerciseTitleAtExecution: String?
        /// Whether a set counts as working performance changes the insights.
        let setTypeRaw: String?
    }

    /// A step reaches the insights only as "which exercise, called what".
    /// Sets, rest and notes are not read here, so they are not included — a
    /// signature that serialised whole models would recompute on every
    /// unrelated edit.
    fileprivate struct StepMark: Equatable {
        let id: UUID
        let exerciseId: String?
        let title: String
    }

    static func insightSignature(
        steps: [Step],
        results: [StepResult]
    ) -> InsightSignature {
        InsightSignature(
            results: results.map {
                ResultMark(
                    id: $0.id,
                    done: $0.done,
                    actualReps: $0.actualReps,
                    actualDurationSeconds: $0.actualDurationSeconds,
                    weightKg: $0.weightKg,
                    sessionId: $0.sessionId,
                    stepId: $0.stepId,
                    setIndex: $0.setIndex,
                    exerciseIdAtExecution: $0.exerciseIdAtExecution,
                    exerciseTitleAtExecution: $0.exerciseTitleAtExecution,
                    setTypeRaw: $0.setTypeRaw
                )
            },
            steps: steps.map {
                StepMark(id: $0.id, exerciseId: $0.exerciseId, title: $0.title)
            }
        )
    }

    /// Per-exercise insights, most-recently-trained first, limited to `limit`.
    /// Only completed working sets with a rep count are used (warm-ups are
    /// excluded, see `WorkingSetSelection`); exercises with no
    /// resolvable id (custom machines) are skipped. Deterministic.
    static func exerciseInsights(
        steps: [Step],
        sessions: [Session],
        results: [StepResult],
        limit: Int = 5
    ) -> [ExerciseProgressInsight] {
        let completed = Set(sessions.filter { $0.status == .completed }.map(\.id))
        let startedAt = Dictionary(sessions.map { ($0.id, $0.startedAt) }, uniquingKeysWith: { first, _ in first })

        // (session, step) → the exercise it was when it ran
        // (`HistoricalExerciseIdentity`), never the step's current exercise.
        // Records with no id — a custom machine, a title-only snapshot, or
        // inconsistent snapshots — are skipped, as id-less steps always were.
        let stepById = Dictionary(steps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        struct Record: Hashable { let sessionId: UUID; let stepId: UUID }
        let byRecord = Dictionary(grouping: results.filter { completed.contains($0.sessionId) }) {
            Record(sessionId: $0.sessionId, stepId: $0.stepId)
        }

        // exerciseId → [sessionId: [setIndex-ordered reps]]
        struct Agg { var bySession: [UUID: [(set: Int, reps: Int)]] = [:]; var best = 0; var lastActivity = Date.distantPast; var name: String?; var nameDate = Date.distantPast }
        var byExercise: [String: Agg] = [:]

        for (record, recordResults) in byRecord {
            let identity = HistoricalExerciseIdentity.resolve(results: recordResults, step: stepById[record.stepId])
            // Timed movements have no reps; see `durationInsights`.
            guard let exerciseId = identity.exerciseId,
                  WorkoutSetSemantics.countsReps(exerciseId: exerciseId) else { continue }
            let date = startedAt[record.sessionId] ?? .distantPast
            var agg = byExercise[exerciseId] ?? Agg()
            var performed = false
            // Working sets only: a warm-up is never latest / previous / best,
            // and a warm-up-only record is not a session of this exercise here.
            for result in WorkingSetSelection.performedWorkingSets(recordResults) {
                guard let reps = result.actualReps else { continue }
                performed = true
                agg.bySession[record.sessionId, default: []].append((result.setIndex, reps))
                agg.best = max(agg.best, reps)
                agg.lastActivity = max(agg.lastActivity, date)
            }
            // Name as most recently performed; a stable tie-break on the title.
            // A Skip-only record was not performed, so it never names it.
            if performed, let title = identity.title,
               agg.name == nil || date > agg.nameDate || (date == agg.nameDate && title < agg.name!) {
                agg.name = title
                agg.nameDate = date
            }
            byExercise[exerciseId] = agg
        }
        byExercise = byExercise.filter { !$0.value.bySession.isEmpty }

        let insights: [ExerciseProgressInsight] = byExercise.compactMap { exerciseId, agg in
            // Sessions for this exercise, newest first (date, then id tie-break).
            let orderedSessions = agg.bySession.keys.sorted { lhs, rhs in
                let l = startedAt[lhs] ?? .distantPast
                let r = startedAt[rhs] ?? .distantPast
                if l != r { return l > r }
                return lhs.uuidString > rhs.uuidString
            }
            guard let latestId = orderedSessions.first else { return nil }
            let latest = agg.bySession[latestId]!.sorted { $0.set < $1.set }.map(\.reps)
            let previous = orderedSessions.dropFirst().first.map { agg.bySession[$0]!.sorted { $0.set < $1.set }.map(\.reps) }
            return ExerciseProgressInsight(
                exerciseId: exerciseId,
                exerciseName: agg.name ?? exerciseId,
                latestReps: latest,
                previousReps: previous,
                personalBestReps: agg.best
            )
        }

        // Most recently trained first; exercise id as a stable tie-break.
        return insights.sorted { lhs, rhs in
            let l = byExercise[lhs.exerciseId]?.lastActivity ?? .distantPast
            let r = byExercise[rhs.exerciseId]?.lastActivity ?? .distantPast
            if l != r { return l > r }
            return lhs.exerciseId < rhs.exerciseId
        }
        .prefix(limit)
        .map { $0 }
    }

    /// Per-timed-exercise insights, most-recently-trained first, limited to
    /// `limit`. Same inputs, identity and session rules as `exerciseInsights`
    /// (completed sessions only, the exercise a set was when it ran); timed is
    /// `WorkoutSetSemantics`' call, never a list kept here. Deterministic.
    static func durationInsights(
        steps: [Step],
        sessions: [Session],
        results: [StepResult],
        limit: Int = 5
    ) -> [ExerciseDurationProgressInsight] {
        let completed = Set(sessions.filter { $0.status == .completed }.map(\.id))
        let startedAt = Dictionary(sessions.map { ($0.id, $0.startedAt) }, uniquingKeysWith: { first, _ in first })
        let stepById = Dictionary(steps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        struct Record: Hashable { let sessionId: UUID; let stepId: UUID }
        let byRecord = Dictionary(grouping: results.filter { completed.contains($0.sessionId) }) {
            Record(sessionId: $0.sessionId, stepId: $0.stepId)
        }

        // exerciseId → [sessionId: total seconds]; two steps of the same
        // exercise in one workout add up.
        struct Agg { var bySession: [UUID: Int] = [:]; var lastActivity = Date.distantPast; var name: String?; var nameDate = Date.distantPast }
        var byExercise: [String: Agg] = [:]

        for (record, recordResults) in byRecord {
            let identity = HistoricalExerciseIdentity.resolve(results: recordResults, step: stepById[record.stepId])
            guard let exerciseId = identity.exerciseId,
                  !WorkoutSetSemantics.countsReps(exerciseId: exerciseId) else { continue }
            let seconds = recordResults
                .filter(\.done)
                .compactMap { SetDuration.validated($0.actualDurationSeconds) }
            guard !seconds.isEmpty else { continue }
            let date = startedAt[record.sessionId] ?? .distantPast
            var agg = byExercise[exerciseId] ?? Agg()
            agg.bySession[record.sessionId, default: 0] += seconds.reduce(0, +)
            agg.lastActivity = max(agg.lastActivity, date)
            if let title = identity.title,
               agg.name == nil || date > agg.nameDate || (date == agg.nameDate && title < agg.name!) {
                agg.name = title
                agg.nameDate = date
            }
            byExercise[exerciseId] = agg
        }

        let insights: [ExerciseDurationProgressInsight] = byExercise.compactMap { exerciseId, agg in
            let ordered = agg.bySession.keys.sorted { lhs, rhs in
                let l = startedAt[lhs] ?? .distantPast
                let r = startedAt[rhs] ?? .distantPast
                if l != r { return l > r }
                return lhs.uuidString > rhs.uuidString
            }
            guard let latestId = ordered.first, let latest = agg.bySession[latestId],
                  let best = agg.bySession.values.max() else { return nil }
            return ExerciseDurationProgressInsight(
                exerciseId: exerciseId,
                exerciseName: agg.name ?? exerciseId,
                latestSeconds: latest,
                previousSeconds: ordered.dropFirst().first.flatMap { agg.bySession[$0] },
                bestSeconds: best
            )
        }

        return insights.sorted { lhs, rhs in
            let l = byExercise[lhs.exerciseId]?.lastActivity ?? .distantPast
            let r = byExercise[rhs.exerciseId]?.lastActivity ?? .distantPast
            if l != r { return l > r }
            return lhs.exerciseId < rhs.exerciseId
        }
        .prefix(limit)
        .map { $0 }
    }
}

// MARK: - Saved weekly plan progress

/// How a saved weekly plan has been followed, week by week.
///
/// The target is the plan's `daysPerWeek`, which never changes after saving,
/// so editing or renaming a Day never rewrites an earlier week. A week counts
/// the calendar days with a completed workout of one of the plan's Days —
/// doing a Day twice on two days counts twice (the plan is a frequency), two
/// workouts on one day count once, and nothing beyond the target counts, so
/// the rate never rewards training more than planned. Abandoned workouts are
/// not counted; workouts outside the plan (other routines, free workouts) are
/// shown on their own and never change the rate.
struct WeeklyPlanProgress: Equatable {
    struct Week: Equatable, Identifiable {
        let weekStart: Date
        let target: Int
        /// Capped at `target`.
        let completedDays: Int
        let outsidePlanWorkouts: Int
        var id: Date { weekStart }
        var isAchieved: Bool { target > 0 && completedDays >= target }
        var rate: Double { target > 0 ? Double(completedDays) / Double(target) : 0 }
    }

    /// Newest first; the first is the current week.
    let weeks: [Week]
    /// Day routines done this week (completed), for the per-Day checkmarks.
    let doneThisWeek: Set<UUID>
    /// Consecutive achieved weeks ending last week — plus this week once it
    /// is achieved. An unfinished current week never breaks the streak.
    let streakWeeks: Int

    var thisWeek: Week? { weeks.first }
    var pastWeeks: [Week] { Array(weeks.dropFirst()) }
}

enum WeeklyPlanProgressQuery {

    /// `dayRoutineIds` should include Days that have since been deleted
    /// (`WeeklyPlanDayMemory`) so their past workouts keep counting.
    /// Weeks before the plan was saved are not included; at most `maxWeeks`
    /// (long enough for the streak — screens show only the newest few).
    static func make(
        planCreatedAt: Date,
        target: Int,
        dayRoutineIds: Set<UUID>,
        sessions: [Session],
        now: Date = .now,
        calendar: Calendar = .current,
        maxWeeks: Int = 104
    ) -> WeeklyPlanProgress {
        guard let current = calendar.dateInterval(of: .weekOfYear, for: now)?.start,
              let first = calendar.dateInterval(of: .weekOfYear, for: min(planCreatedAt, now))?.start
        else { return WeeklyPlanProgress(weeks: [], doneThisWeek: [], streakWeeks: 0) }

        var starts: [Date] = []
        var cursor = current
        while cursor >= first, starts.count < maxWeeks {
            starts.append(cursor)
            guard let previous = calendar.date(byAdding: .weekOfYear, value: -1, to: cursor) else { break }
            cursor = previous
        }

        var planDays: [Date: Set<Date>] = [:]
        var outside: [Date: Int] = [:]
        var doneThisWeek = Set<UUID>()
        for session in sessions where session.status == .completed {
            guard let week = calendar.dateInterval(of: .weekOfYear, for: session.startedAt)?.start else { continue }
            if dayRoutineIds.contains(session.routineId) {
                planDays[week, default: []].insert(calendar.startOfDay(for: session.startedAt))
                if week == current { doneThisWeek.insert(session.routineId) }
            } else {
                outside[week, default: 0] += 1
            }
        }

        let weeks = starts.map { start in
            WeeklyPlanProgress.Week(
                weekStart: start, target: target,
                completedDays: min(planDays[start]?.count ?? 0, target),
                outsidePlanWorkouts: outside[start] ?? 0
            )
        }
        var streak = 0
        for (index, week) in weeks.enumerated() {
            if week.isAchieved { streak += 1 } else if index > 0 { break }
        }
        return WeeklyPlanProgress(weeks: weeks, doneThisWeek: doneThisWeek, streakWeeks: streak)
    }
}

/// Remembers which routines have been Days of a plan, so deleting a Day later
/// does not erase its past workouts from the plan's earlier weeks. Grows until
/// the plan is deleted. Device-scoped like the plan itself (plans carry no
/// owner and are not synced); local backups carry it with the plan and a
/// restore merges it in. It holds routine IDs only, and the workouts it
/// counts are filtered by the current data scope, so it never shows one
/// person's records to another.
struct WeeklyPlanDayMemory {
    var defaults: UserDefaults = .standard

    private func key(_ planId: UUID) -> String { "weeklyPlanProgress.dayRoutineIds.\(planId.uuidString)" }

    /// Every routine remembered as a Day of the plan.
    func remembered(for planId: UUID) -> Set<UUID> {
        Set((defaults.stringArray(forKey: key(planId)) ?? []).compactMap(UUID.init(uuidString:)))
    }

    /// Adds `current` to what was remembered and returns the union.
    func remember(_ current: Set<UUID>, for planId: UUID) -> Set<UUID> {
        let stored = remembered(for: planId)
        let union = stored.union(current)
        if union != stored { defaults.set(union.map(\.uuidString).sorted(), forKey: key(planId)) }
        return union
    }

    func forget(planId: UUID) { defaults.removeObject(forKey: key(planId)) }
}
