//
//  StrengthProgress.swift
//  Pulse Cue
//
//  Read-only strength history per exercise — heaviest set, estimated 1RM,
//  volume and best reps for every workout — and the personal records found
//  in it. Built from the same History source of truth and the same rules as
//  `WorkoutProgressQuery`: completed sessions only, the exercise a record was
//  when it ran (`HistoricalExerciseIdentity`), working sets for performance
//  (`WorkingSetSelection`), and the Completion screen's volume definition
//  (`WorkoutSetSemantics.volumeWeight` × reps over every done set). Nothing is
//  persisted and nothing writes.
//

import Foundation

// MARK: - Estimated 1RM

enum OneRepMax {
    /// Above this many reps an estimate says more about endurance than
    /// strength, so none is given.
    static let maxReps = 12

    /// Epley: `weight × (1 + reps / 30)`; a single is the weight itself.
    /// `nil` without a positive weight or for reps outside 1...12.
    static func estimate(weightKg: Double, reps: Int) -> Double? {
        guard weightKg > 0, (1...maxReps).contains(reps) else { return nil }
        let value = reps == 1 ? weightKg : weightKg * (1 + Double(reps) / 30)
        return (value * 10).rounded() / 10
    }
}

// MARK: - Model

/// How an exercise's strength is judged.
enum StrengthEvaluation: Equatable {
    /// External load: heaviest set and estimated 1RM.
    case load
    /// Every compatible piece of equipment is body weight: added weight is not
    /// the whole load, so reps are what is compared.
    case bodyweight
    /// The recorded weight helps rather than loads; reps are compared.
    case assisted

    var judgesLoad: Bool { self == .load }

    static func of(exerciseId: String) -> StrengthEvaluation {
        guard let exercise = ExerciseLibrary.exercise(for: ExerciseID(rawValue: exerciseId)) else { return .load }
        if exercise.loadSemantics == .assistance { return .assisted }
        let types = exercise.compatibleEquipment.compactMap { equipment -> EquipmentType? in
            switch equipment {
            case let .machine(id): return MachineCatalog.entry(for: id)?.equipmentType
            case let .anyOfType(type): return type
            }
        }
        if !types.isEmpty, types.allSatisfy({ $0 == .bodyweight }) { return .bodyweight }
        return .load
    }
}

enum StrengthMetric: String, CaseIterable, Identifiable {
    case estimatedOneRepMax
    case topWeight
    case volume
    case bestReps

    var id: String { rawValue }

    var title: String {
        switch self {
        case .estimatedOneRepMax: return "推定1RM"
        case .topWeight: return "最大重量"
        case .volume: return "ボリューム"
        case .bestReps: return "最多回数"
        }
    }

    /// What can be shown for an exercise judged this way.
    static func available(for evaluation: StrengthEvaluation) -> [StrengthMetric] {
        switch evaluation {
        case .load: return [.estimatedOneRepMax, .topWeight, .volume, .bestReps]
        case .bodyweight: return [.bestReps, .volume]
        // Assistance never counts toward volume, so the tab would always be empty.
        case .assisted: return [.bestReps]
        }
    }
}

/// One workout's figures for one exercise.
struct StrengthSessionPoint: Equatable, Identifiable {
    let sessionId: UUID
    let date: Date
    /// Heaviest working set and its reps; nil when none carried a weight (or
    /// the exercise is not judged by load).
    let topWeightKg: Double?
    let topWeightReps: Int?
    /// Best estimate over the working sets; nil when none qualified.
    let estimatedOneRepMaxKg: Double?
    /// Most reps in one working set.
    let bestReps: Int?
    /// Completion-screen volume for this exercise in this workout.
    let volumeKg: Double
    /// Done working sets.
    let workingSetCount: Int

    var id: UUID { sessionId }

    func value(_ metric: StrengthMetric) -> Double? {
        switch metric {
        case .estimatedOneRepMax: return estimatedOneRepMaxKg
        case .topWeight: return topWeightKg
        case .volume: return volumeKg > 0 ? volumeKg : nil
        case .bestReps: return bestReps.map(Double.init)
        }
    }
}

/// A workout that beat every earlier workout of the same exercise on one
/// metric. A first workout is never a record: there is nothing to beat.
struct PersonalRecord: Equatable, Identifiable {
    let exerciseId: String
    let exerciseName: String
    let metric: StrengthMetric
    let sessionId: UUID
    let date: Date
    let value: Double
    let previousBest: Double
    /// Reps of the heaviest set, for a top-weight record ("80 kg × 5").
    let reps: Int?

    var id: String { "\(exerciseId)|\(metric.rawValue)|\(sessionId.uuidString)" }
}

struct ExerciseStrengthHistory: Equatable, Identifiable {
    let exerciseId: String
    let exerciseName: String
    let evaluation: StrengthEvaluation
    /// Oldest first.
    let points: [StrengthSessionPoint]

    var id: String { exerciseId }
    var latest: StrengthSessionPoint? { points.last }
    var lastTrained: Date { points.last?.date ?? .distantPast }
    var metrics: [StrengthMetric] { StrengthMetric.available(for: evaluation) }
    /// The headline metric: estimated 1RM when any set produced one, else
    /// the next thing this exercise actually has.
    var primaryMetric: StrengthMetric {
        metrics.first { metric in points.contains { $0.value(metric) != nil } } ?? .bestReps
    }

    func best(_ metric: StrengthMetric) -> StrengthSessionPoint? {
        points.filter { $0.value(metric) != nil }.max { lhs, rhs in
            let l = lhs.value(metric)!, r = rhs.value(metric)!
            return l != r ? l < r : lhs.date > rhs.date // earliest wins a tie
        }
    }

    /// Latest workout against the one before it that has this metric.
    func trend(_ metric: StrengthMetric) -> ExerciseProgressInsight.Trend {
        let values = points.compactMap { $0.value(metric) }
        guard values.count >= 2 else { return .unknown }
        let last = values[values.count - 1], previous = values[values.count - 2]
        if last > previous { return .up }
        if last < previous { return .down }
        return .flat
    }

    /// Every record this history contains, oldest first. Once any set of a
    /// load-judged exercise carries a weight, more reps is not a record on its
    /// own: twelve light reps after five heavy ones is not progress.
    var personalRecords: [PersonalRecord] {
        var out: [PersonalRecord] = []
        let hasLoad = points.contains { $0.topWeightKg != nil }
        for metric in metrics where !(metric == .bestReps && evaluation.judgesLoad && hasLoad) {
            var best: Double?
            for point in points {
                guard let value = point.value(metric) else { continue }
                if let previous = best, value > previous {
                    out.append(PersonalRecord(
                        exerciseId: exerciseId, exerciseName: exerciseName, metric: metric,
                        sessionId: point.sessionId, date: point.date, value: value, previousBest: previous,
                        reps: metric == .topWeight ? point.topWeightReps : nil
                    ))
                }
                best = max(best ?? value, value)
            }
        }
        return out.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }
}

// MARK: - Query

enum StrengthProgressQuery {

    /// Every rep-counted exercise with at least one done set in a completed
    /// session, most recently trained first (exercise id breaks ties).
    /// Timed exercises and records without a resolvable id are skipped.
    static func histories(
        steps: [Step],
        sessions: [Session],
        results: [StepResult],
        onlyExerciseId: String? = nil
    ) -> [ExerciseStrengthHistory] {
        let completed = sessions.filter { $0.status == .completed }
        let startedAt = Dictionary(completed.map { ($0.id, $0.startedAt) }, uniquingKeysWith: { first, _ in first })
        let stepById = Dictionary(steps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        struct Record: Hashable { let sessionId: UUID; let stepId: UUID }
        let byRecord = Dictionary(grouping: results.filter { startedAt[$0.sessionId] != nil }) {
            Record(sessionId: $0.sessionId, stepId: $0.stepId)
        }

        // Two steps of one exercise in one workout are one workout of it.
        struct Partial {
            var topWeight: (kg: Double, reps: Int)?
            var oneRepMax: Double?
            var bestReps: Int?
            var volume = 0.0
            var workingSets = 0
            var performed = false
        }
        struct Agg { var bySession: [UUID: Partial] = [:]; var name: String?; var nameDate = Date.distantPast }
        var byExercise: [String: Agg] = [:]

        for (record, recordResults) in byRecord {
            let identity = HistoricalExerciseIdentity.resolve(results: recordResults, step: stepById[record.stepId])
            guard let exerciseId = identity.exerciseId,
                  onlyExerciseId == nil || exerciseId == onlyExerciseId,
                  WorkoutSetSemantics.countsReps(exerciseId: exerciseId) else { continue }
            let evaluation = StrengthEvaluation.of(exerciseId: exerciseId)
            let date = startedAt[record.sessionId] ?? .distantPast
            var agg = byExercise[exerciseId] ?? Agg()
            var part = agg.bySession[record.sessionId] ?? Partial()

            for result in recordResults where result.done {
                guard let reps = result.actualReps.map({ max(0, $0) }) else { continue }
                part.performed = true
                if let weight = WorkoutSetSemantics.volumeWeight(exerciseId: exerciseId, weightKg: result.weightKg) {
                    part.volume += weight * Double(reps)
                }
            }
            for result in WorkingSetSelection.performedWorkingSets(recordResults) {
                guard let reps = result.actualReps, reps > 0 else { continue }
                part.workingSets += 1
                part.bestReps = max(part.bestReps ?? reps, reps)
                guard evaluation.judgesLoad,
                      let weight = WorkoutSetSemantics.volumeWeight(exerciseId: exerciseId, weightKg: result.weightKg),
                      weight > 0 else { continue }
                if part.topWeight == nil || weight > part.topWeight!.kg || (weight == part.topWeight!.kg && reps > part.topWeight!.reps) {
                    part.topWeight = (weight, reps)
                }
                if let estimate = OneRepMax.estimate(weightKg: weight, reps: reps) {
                    part.oneRepMax = max(part.oneRepMax ?? estimate, estimate)
                }
            }
            guard part.performed else { continue }
            agg.bySession[record.sessionId] = part
            if let title = identity.title,
               agg.name == nil || date > agg.nameDate || (date == agg.nameDate && title < agg.name!) {
                agg.name = title
                agg.nameDate = date
            }
            byExercise[exerciseId] = agg
        }

        let histories = byExercise.map { exerciseId, agg -> ExerciseStrengthHistory in
            let points = agg.bySession.map { sessionId, part in
                StrengthSessionPoint(
                    sessionId: sessionId,
                    date: startedAt[sessionId] ?? .distantPast,
                    topWeightKg: part.topWeight?.kg,
                    topWeightReps: part.topWeight?.reps,
                    estimatedOneRepMaxKg: part.oneRepMax,
                    bestReps: part.bestReps,
                    // Weights are stored to 0.01 kg; rounding drops float noise.
                    volumeKg: (part.volume * 100).rounded() / 100,
                    workingSetCount: part.workingSets
                )
            }
            .sorted { ($0.date, $0.sessionId.uuidString) < ($1.date, $1.sessionId.uuidString) }
            return ExerciseStrengthHistory(
                exerciseId: exerciseId,
                exerciseName: agg.name ?? exerciseId,
                evaluation: StrengthEvaluation.of(exerciseId: exerciseId),
                points: points
            )
        }
        return histories.sorted { lhs, rhs in
            lhs.lastTrained != rhs.lastTrained ? lhs.lastTrained > rhs.lastTrained : lhs.exerciseId < rhs.exerciseId
        }
    }

    /// Records set in one workout, in display order (exercise, then metric).
    static func records(in sessionId: UUID, histories: [ExerciseStrengthHistory]) -> [PersonalRecord] {
        histories
            .flatMap { $0.personalRecords.filter { $0.sessionId == sessionId } }
            .sorted { ($0.exerciseName, metricOrder($0.metric)) < ($1.exerciseName, metricOrder($1.metric)) }
    }

    /// Records from the last `days` days, newest first.
    static func recentRecords(
        histories: [ExerciseStrengthHistory],
        days: Int = 30,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [PersonalRecord] {
        guard let start = calendar.date(byAdding: .day, value: -days, to: now) else { return [] }
        return histories
            .flatMap(\.personalRecords)
            .filter { $0.date >= start && $0.date <= now }
            .sorted { lhs, rhs in
                lhs.date != rhs.date ? lhs.date > rhs.date : (lhs.exerciseName, metricOrder(lhs.metric)) < (rhs.exerciseName, metricOrder(rhs.metric))
            }
    }

    private static func metricOrder(_ metric: StrengthMetric) -> Int {
        StrengthMetric.allCases.firstIndex(of: metric) ?? 0
    }
}

// MARK: - Weekly volume

struct WeeklyVolume: Equatable, Identifiable {
    let weekStart: Date
    let volumeKg: Double
    let workoutCount: Int

    var id: Date { weekStart }
}

enum WeeklyVolumeQuery {
    /// The last `weeks` calendar weeks ending with the one containing `now`,
    /// oldest first, empty weeks included. A workout's volume is exactly what
    /// its Completion screen showed (`WorkoutCompletionSummary.make`).
    static func weeks(
        steps: [Step],
        sessions: [Session],
        results: [StepResult],
        weeks count: Int = 8,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [WeeklyVolume] {
        guard count > 0, let current = calendar.dateInterval(of: .weekOfYear, for: now) else { return [] }
        let starts: [Date] = (0..<count).reversed().compactMap {
            calendar.date(byAdding: .weekOfYear, value: -$0, to: current.start)
        }
        guard let first = starts.first else { return [] }
        let completed = sessions.filter { $0.status == .completed && $0.startedAt >= first && $0.startedAt < current.end }
        let resultsBySession = Dictionary(grouping: results.filter { $0.done }, by: \.sessionId)
        // Built once: `WorkoutCompletionSummary.make` would rebuild it per session.
        let stepById = Dictionary(steps.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var volume: [Date: Double] = [:]
        var workouts: [Date: Int] = [:]
        for session in completed {
            guard let week = calendar.dateInterval(of: .weekOfYear, for: session.startedAt)?.start else { continue }
            // The Completion screen's rule (`WorkoutCompletionSummary.make`).
            var sessionVolume = 0.0
            for result in resultsBySession[session.id] ?? [] {
                let exerciseId = result.exerciseIdAtExecution ?? stepById[result.stepId]?.exerciseId
                guard WorkoutSetSemantics.countsReps(exerciseId: exerciseId), let reps = result.actualReps,
                      let weight = WorkoutSetSemantics.volumeWeight(exerciseId: exerciseId, weightKg: result.weightKg)
                else { continue }
                sessionVolume += weight * Double(max(0, reps))
            }
            volume[week, default: 0] += (sessionVolume * 100).rounded() / 100
            workouts[week, default: 0] += 1
        }
        return starts.map { start in
            WeeklyVolume(
                weekStart: start,
                volumeKg: ((volume[start] ?? 0) * 100).rounded() / 100,
                workoutCount: workouts[start] ?? 0
            )
        }
    }
}
