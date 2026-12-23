//
//  ProgressionAdvisor.swift
//  Pulse Cue
//
//  Progressive overload v2: refines the like-for-like suggestion of
//  `ProgressionRule` with what one session cannot show — reps in reserve,
//  the last few comparable sessions, and the strength trend — and assesses
//  that trend for the Progress screen.
//
//  The base rule decides first and is never contradicted on thin evidence:
//  every refinement needs the records it names, all thresholds live in
//  `ProgressionPolicy`, and anything uncertain is worded as an option, never
//  an instruction. Nothing here writes; a suggestion only becomes a set's
//  value when the person taps 目安を適用.
//

import Foundation

/// Every threshold the advisor uses, in one place so it can be tuned.
struct ProgressionPolicy: Equatable {
    /// A last working set at or below this RIR left nothing in the tank.
    var noReserveRIR = 0
    /// A session short of `missRatio` × target reps counts as a clear miss.
    var missRatio = 0.85
    /// Consecutive clear misses at one weight before a lighter load is offered.
    var missesBeforeDecrease = 2
    /// Comparable sessions needed before a trend is judged at all.
    var minimumTrendSessions = 4
    /// …and the span they must cover, so one busy week is not a trend.
    var minimumTrendDays = 14
    /// The newest sessions compared against the best before them.
    var recentWindow = 3
    /// Within this fraction of the earlier best counts as "no gain".
    var plateauTolerance = 0.01
    /// Recent average this far below the earlier best counts as a decline.
    var declineFraction = 0.05
    /// A deload is this fraction of the working weight.
    var deloadFactor = 0.9

    static let standard = ProgressionPolicy()
}

// MARK: - Trend

/// How an exercise has been going over its recent comparable sessions.
enum StrengthTrend: Equatable {
    /// Not enough comparable sessions, or not spread over enough days.
    case insufficientData
    case progressing
    /// Recent sessions have not beaten the earlier best.
    case plateau(sessions: Int)
    /// Recent sessions are clearly and consistently below the earlier best.
    case declining(sessions: Int)

    /// A hedged one-liner for the Progress screen; nil when there is nothing
    /// worth saying.
    func summary(metric: StrengthMetric) -> String? {
        switch self {
        case .insufficientData:
            return nil
        case .progressing:
            return "直近の記録で\(metric.title)が伸びています。"
        case let .plateau(count):
            return "直近\(count)回、\(metric.title)が以前のベストを超えていません。停滞しているかもしれません。回数を増やす、種目を入れ替える、軽めの週を挟むといった方法があります。"
        case let .declining(count):
            return "直近\(count)回、\(metric.title)が以前のベストを下回っています。疲れがたまっている可能性があります。重量を1割ほど下げた軽めの週を挟むことを検討できます。"
        }
    }
}

enum StrengthTrendAssessor {

    /// The metric a trend is judged on: estimated 1RM when the exercise is
    /// judged by load and has it, else best reps.
    static func metric(for history: ExerciseStrengthHistory) -> StrengthMetric {
        history.evaluation.judgesLoad && history.points.contains { $0.estimatedOneRepMaxKg != nil }
            ? .estimatedOneRepMax : .bestReps
    }

    /// Judged on completed workouts only (`StrengthProgressQuery`), oldest
    /// first. One bad day is never a trend: a plateau needs every one of the
    /// recent sessions to stay at or under the earlier best, a decline needs
    /// all of them below it, their average clearly below, and the newest no
    /// better than the one before.
    static func assess(_ history: ExerciseStrengthHistory, policy: ProgressionPolicy = .standard) -> StrengthTrend {
        let metric = metric(for: history)
        let points = history.points.filter { $0.value(metric) != nil }
        guard points.count >= policy.minimumTrendSessions,
              let first = points.first?.date, let last = points.last?.date,
              last.timeIntervalSince(first) >= Double(policy.minimumTrendDays) * 86_400
        else { return .insufficientData }
        let values = points.map { $0.value(metric)! }
        let window = min(policy.recentWindow, values.count - 1)
        let earlier = values.dropLast(window), recent = Array(values.suffix(window))
        guard let earlierBest = earlier.max(), earlierBest > 0 else { return .insufficientData }

        if recent.contains(where: { $0 > earlierBest * (1 + policy.plateauTolerance) }) { return .progressing }
        let average = recent.reduce(0, +) / Double(recent.count)
        let allBelow = recent.allSatisfy { $0 < earlierBest }
        let newestNotBetter = recent.count < 2 || recent[recent.count - 1] <= recent[recent.count - 2]
        if allBelow, newestNotBetter, average <= earlierBest * (1 - policy.declineFraction) {
            return .declining(sessions: window)
        }
        return .plateau(sessions: window)
    }
}

// MARK: - Suggestion refinement

enum ProgressionAdvisor {

    /// `base` is `ProgressionRule.suggest` for `latest` (what `PreviousPerformanceQuery.latest`
    /// returned). `recent` are
    /// this exercise's latest complete records, newest first
    /// (`PreviousPerformanceQuery.recentComplete`); `trend` the assessment
    /// of its completed history. Returns `base` unchanged whenever the extra
    /// evidence is missing — load refinements only apply to a load suggestion.
    static func refine(
        _ base: ProgressionSuggestion?,
        latest: PreviousPerformance?,
        recent: [PreviousPerformance],
        trend: StrengthTrend,
        evaluation: StrengthEvaluation = .load,
        policy: ProgressionPolicy = .standard
    ) -> ProgressionSuggestion? {
        // Lighter only means easier under external load: for an assisted
        // movement less assistance is harder, and body-weight load is not the
        // recorded weight. A changed set count already has its own reason line.
        guard evaluation == .load,
              base?.previousSetCount == nil || base?.previousSetCount == base?.expectedSetCount,
              var suggestion = base, let weight = suggestion.previousWorkingWeightKg, weight > 0,
              // The base rule judged `latest`; refine only when that is also the
              // newest complete record, so the two never speak about different days.
              let latest, latest == recent.first, latest.uniformWeightKg == weight
        else { return base }

        switch suggestion.kind {
        case .increaseWeight:
            // Every set made it, but the last one took everything: hold.
            if let lastRIR = latest.sets.last?.repsInReserve, lastRIR <= policy.noReserveRIR {
                suggestion.kind = .holdWeight
                suggestion.suggestedWeightKg = weight
                suggestion.basis = .noReserve
            } else if latest.sets.allSatisfy({ ($0.repsInReserve ?? -1) >= 2 }) {
                suggestion.basis = .achievedWithReserve
            }
        case .holdWeight:
            // A deload is offered only on a real decline that the latest
            // sessions at this weight also show, so a move to lighter,
            // higher-rep work is not read as fatigue.
            let atThisWeight = recent.count >= policy.missesBeforeDecrease
                && recent.prefix(policy.missesBeforeDecrease).allSatisfy { $0.uniformWeightKg == weight }
            if case .declining = trend, atThisWeight {
                let step = ProgressionRule.weightIncrementKg
                var lighter = (weight * policy.deloadFactor / step).rounded() * step
                if lighter >= weight { lighter -= step }
                if lighter > 0, lighter < weight {
                    suggestion.kind = .deload
                    suggestion.suggestedWeightKg = lighter
                    suggestion.basis = .decliningTrend
                    return suggestion
                }
            }
            // Clear misses at this same weight, session after session.
            let misses = recent.prefix(policy.missesBeforeDecrease)
            if misses.count == policy.missesBeforeDecrease,
               misses.allSatisfy({ $0.uniformWeightKg == weight && isClearMiss($0, baseline: suggestion.baselineReps, policy: policy) }) {
                let lighter = weight - ProgressionRule.weightIncrementKg
                if lighter > 0 {
                    suggestion.kind = .decreaseWeight
                    suggestion.suggestedWeightKg = lighter
                    suggestion.basis = .repeatedMisses(policy.missesBeforeDecrease)
                }
            }
        default:
            break
        }
        return suggestion
    }

    static func isClearMiss(_ record: PreviousPerformance, baseline: Int, policy: ProgressionPolicy) -> Bool {
        let target = baseline * record.sets.count
        guard target > 0 else { return false }
        let done = record.sets.reduce(0) { $0 + $1.reps }
        return Double(done) < Double(target) * policy.missRatio
    }
}
