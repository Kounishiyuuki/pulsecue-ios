//
//  ProgressionAdvisorTests.swift
//  Pulse CueTests
//
//  Progressive overload v2: RIR, repeated misses, deload and the trend
//  assessment, on top of the unchanged `ProgressionRule`.
//

import Foundation
import Testing
@testable import Pulse_Cue

@MainActor
struct ProgressionAdvisorTests {

    private let day: TimeInterval = 86_400
    private let origin = Date(timeIntervalSinceReferenceDate: 790_000_000)

    private func record(daysAgo: Double, weight: Double?, reps: [Int], rir: [Int?] = [], planned: Int? = nil) -> PreviousPerformance {
        PreviousPerformance(
            date: origin.addingTimeInterval(-daysAgo * day),
            sets: reps.enumerated().map { index, r in
                PreviousSetPerformance(reps: r, weightKg: weight, repsInReserve: index < rir.count ? rir[index] : nil)
            },
            plannedSetCount: planned ?? reps.count
        )
    }

    private func base(_ latest: PreviousPerformance?, baseline: Int = 8, sets: Int = 3, load: Bool = true) -> ProgressionSuggestion? {
        ProgressionRule.suggest(previous: latest, baselineReps: baseline, expectedSets: sets,
                                allowsRepProgression: true, allowsWeightProgression: load)
    }

    // MARK: - RIR

    @Test
    func aMaxedOutLastSetHoldsTheWeightInsteadOfAdding() {
        let latest = record(daysAgo: 3, weight: 80, reps: [8, 8, 8], rir: [2, 1, 0])
        let refined = ProgressionAdvisor.refine(base(latest), latest: latest, recent: [latest], trend: .insufficientData)
        #expect(base(latest)?.kind == .increaseWeight)
        #expect(refined?.kind == .holdWeight)
        #expect(refined?.suggestedWeightKg == 80)
        #expect(refined?.basis == .noReserve)
        #expect(ProgressionPresentation.reasonText(refined!)?.contains("RIR 0") == true)
    }

    @Test
    func reserveOnEverySetKeepsTheIncreaseAndSaysWhy() {
        let latest = record(daysAgo: 3, weight: 80, reps: [8, 8, 8], rir: [3, 2, 2])
        let refined = ProgressionAdvisor.refine(base(latest), latest: latest, recent: [latest], trend: .insufficientData)
        #expect(refined?.kind == .increaseWeight)
        #expect(refined?.suggestedWeightKg == 82.5)
        #expect(refined?.basis == .achievedWithReserve)
    }

    @Test
    func withoutRIRTheBaseRuleStandsUnchanged() {
        let latest = record(daysAgo: 3, weight: 80, reps: [8, 8, 8])
        let refined = ProgressionAdvisor.refine(base(latest), latest: latest, recent: [latest], trend: .insufficientData)
        #expect(refined == base(latest))
    }

    // MARK: - Misses

    @Test
    func twoClearMissesAtOneWeightOfferALighterLoad() {
        let latest = record(daysAgo: 3, weight: 80, reps: [6, 5, 5])
        let before = record(daysAgo: 7, weight: 80, reps: [6, 6, 5])
        let refined = ProgressionAdvisor.refine(base(latest), latest: latest, recent: [latest, before], trend: .insufficientData)
        #expect(refined?.kind == .decreaseWeight)
        #expect(refined?.suggestedWeightKg == 77.5)
        #expect(ProgressionPresentation.reasonText(refined!)?.contains("任意") == true)
    }

    @Test
    func oneBadDayOrANearMissOnlyHolds() {
        let bad = record(daysAgo: 3, weight: 80, reps: [6, 5, 5])
        let good = record(daysAgo: 7, weight: 80, reps: [8, 8, 7])
        #expect(ProgressionAdvisor.refine(base(bad), latest: bad, recent: [bad, good], trend: .insufficientData)?.kind == .holdWeight)
        let near = record(daysAgo: 3, weight: 80, reps: [8, 8, 6])
        let near2 = record(daysAgo: 7, weight: 80, reps: [8, 7, 7])
        #expect(ProgressionAdvisor.refine(base(near), latest: near, recent: [near, near2], trend: .insufficientData)?.kind == .holdWeight)
        // A miss at a different weight is not "the same weight again".
        let other = record(daysAgo: 7, weight: 77.5, reps: [5, 5, 5])
        #expect(ProgressionAdvisor.refine(base(bad), latest: bad, recent: [bad, other], trend: .insufficientData)?.kind == .holdWeight)
    }

    @Test
    func aPartialLatestRecordIsNeverRefined() {
        let partial = record(daysAgo: 1, weight: 80, reps: [5], planned: 3)
        let older = record(daysAgo: 3, weight: 80, reps: [6, 5, 5])
        let olderStill = record(daysAgo: 7, weight: 80, reps: [6, 5, 5])
        let suggestion = base(partial)
        #expect(ProgressionAdvisor.refine(suggestion, latest: partial, recent: [older, olderStill], trend: .insufficientData) == suggestion)
    }

    // MARK: - Deload

    @Test
    func aSustainedDeclineOffersAnOptionalDeload() {
        let latest = record(daysAgo: 3, weight: 100, reps: [5, 4, 4])
        let before = record(daysAgo: 7, weight: 100, reps: [5, 5, 4])
        let refined = ProgressionAdvisor.refine(base(latest, baseline: 5), latest: latest, recent: [latest, before], trend: .declining(sessions: 3))
        #expect(refined?.kind == .deload)
        #expect(refined?.suggestedWeightKg == 90)
        #expect(ProgressionPresentation.reasonText(refined!)?.contains("任意") == true)
        // A decline never overrides an achieved session.
        let achieved = record(daysAgo: 3, weight: 100, reps: [5, 5, 5])
        #expect(ProgressionAdvisor.refine(base(achieved, baseline: 5), latest: achieved, recent: [achieved], trend: .declining(sessions: 3))?.kind == .increaseWeight)
    }

    @Test
    func aDeclineAfterMovingToALighterWeightIsNotReadAsFatigue() {
        let latest = record(daysAgo: 3, weight: 80, reps: [5, 4, 4])
        let heavier = record(daysAgo: 7, weight: 100, reps: [5, 5, 5])
        let refined = ProgressionAdvisor.refine(base(latest, baseline: 5), latest: latest, recent: [latest, heavier], trend: .declining(sessions: 3))
        #expect(refined?.kind != .deload)
    }

    @Test
    func aDeloadFromAnOddWeightStaysCloseToTenPercent() {
        let latest = record(daysAgo: 3, weight: 21, reps: [5, 4, 4])
        let before = record(daysAgo: 7, weight: 21, reps: [5, 4, 4])
        let refined = ProgressionAdvisor.refine(base(latest, baseline: 5), latest: latest, recent: [latest, before], trend: .declining(sessions: 3))
        #expect(refined?.kind == .deload)
        #expect(refined?.suggestedWeightKg == 20)
    }

    @Test
    func assistedMovementsAreNeverRefined() {
        // Less assistance is harder: "lighter" advice would be backwards.
        let latest = record(daysAgo: 3, weight: 20, reps: [6, 5, 5])
        let before = record(daysAgo: 7, weight: 20, reps: [6, 5, 5])
        let b = base(latest)
        #expect(ProgressionAdvisor.refine(b, latest: latest, recent: [latest, before], trend: .declining(sessions: 3), evaluation: .assisted) == b)
        #expect(ProgressionAdvisor.refine(b, latest: latest, recent: [latest, before], trend: .declining(sessions: 3), evaluation: .bodyweight) == b)
    }

    @Test
    func aChangedSetCountKeepsTheBaseReason() {
        let latest = record(daysAgo: 3, weight: 100, reps: [5, 4])
        let before = record(daysAgo: 7, weight: 100, reps: [5, 4])
        let b = base(latest, baseline: 5, sets: 3)
        #expect(ProgressionAdvisor.refine(b, latest: latest, recent: [latest, before], trend: .declining(sessions: 3)) == b)
    }

    @Test
    func repsOnlyAndBodyweightSuggestionsAreLeftAlone() {
        let noLoad = record(daysAgo: 3, weight: nil, reps: [8, 8, 8], rir: [0, 0, 0])
        #expect(ProgressionAdvisor.refine(base(noLoad), latest: noLoad, recent: [noLoad], trend: .declining(sessions: 3)) == base(noLoad))
        let loadNotTracked = record(daysAgo: 3, weight: 20, reps: [8, 8, 8], rir: [0, 0, 0])
        let suggestion = base(loadNotTracked, load: false)
        #expect(ProgressionAdvisor.refine(suggestion, latest: loadNotTracked, recent: [loadNotTracked], trend: .declining(sessions: 3)) == suggestion)
    }

    // MARK: - Trend

    private func history(_ e1rms: [Double], spacingDays: Double = 4) -> ExerciseStrengthHistory {
        ExerciseStrengthHistory(
            exerciseId: "bench_press", exerciseName: "ベンチプレス", evaluation: .load,
            points: e1rms.enumerated().map { index, value in
                StrengthSessionPoint(sessionId: UUID(), date: origin.addingTimeInterval(Double(index) * spacingDays * day),
                                     topWeightKg: value * 0.85, topWeightReps: 5, estimatedOneRepMaxKg: value,
                                     bestReps: 5, volumeKg: value * 10, workingSetCount: 3)
            }
        )
    }

    @Test
    func trendNeedsEnoughSessionsOverEnoughDays() {
        #expect(StrengthTrendAssessor.assess(history([100, 100, 100])) == .insufficientData)
        #expect(StrengthTrendAssessor.assess(history([100, 100, 100, 100], spacingDays: 2)) == .insufficientData)
    }

    @Test
    func trendTellsProgressPlateauAndDeclineApart() {
        #expect(StrengthTrendAssessor.assess(history([90, 95, 100, 102, 105])) == .progressing)
        #expect(StrengthTrendAssessor.assess(history([100, 104, 103, 104, 103.5])) == .plateau(sessions: 3))
        #expect(StrengthTrendAssessor.assess(history([100, 105, 98, 97, 96])) == .declining(sessions: 3))
        // One bad day after a flat run is a plateau, not a decline.
        #expect(StrengthTrendAssessor.assess(history([100, 105, 104, 105, 92])) == .plateau(sessions: 3))
        // Recovering on the newest session is not a decline either.
        #expect(StrengthTrendAssessor.assess(history([100, 105, 95, 94, 99])) == .plateau(sessions: 3))
    }

    @Test
    func trendWordingIsHedged() {
        let text = StrengthTrend.declining(sessions: 3).summary(metric: .estimatedOneRepMax) ?? ""
        #expect(text.contains("可能性") && text.contains("検討"))
        #expect(StrengthTrend.insufficientData.summary(metric: .estimatedOneRepMax) == nil)
    }

    // MARK: - Recent records

    @Test
    func recentCompleteSkipsPartialAndInProgressAndKeepsOnePerSession() {
        let step = Step(routineId: UUID(), order: 0, title: "ベンチ", sets: 3, repsTarget: 8, restSeconds: 90, exerciseId: "bench_press")
        func session(_ daysAgo: Double, _ status: SessionStatus = .completed) -> Session {
            Session(routineId: step.routineId, dayDate: origin, startedAt: origin.addingTimeInterval(-daysAgo * day), status: status)
        }
        let a = session(1), b = session(5), c = session(9), live = session(0, .inProgress)
        func sets(_ s: Session, _ count: Int) -> [StepResult] {
            (0..<count).map { StepResult(sessionId: s.id, stepId: step.id, setIndex: $0, done: true, actualReps: 8,
                                          weightKg: 60, plannedSetsAtExecution: 3, exerciseIdAtExecution: "bench_press",
                                          exerciseTitleAtExecution: "ベンチ") }
        }
        let results = sets(a, 2) + sets(b, 3) + sets(c, 3) + sets(live, 3)
        let recent = PreviousPerformanceQuery.recentComplete(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3, limit: 5,
            steps: [step], sessions: [a, b, c, live], results: results
        )
        #expect(recent.map(\.date) == [b.startedAt, c.startedAt])
        // `latest` is unchanged by the refactor: the newest complete record.
        let latest = PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
                                                     steps: [step], sessions: [a, b, c, live], results: results)
        #expect(latest?.date == b.startedAt)
    }
}

@MainActor
struct ProgressionAdvisorScaleTests {
    /// Three years at four workouts a week, six exercises × 4 sets: the
    /// Runner's extra queries must stay well under a frame budget per step.
    @Test
    func aLongHistoryStaysFast() {
        let origin = Date(timeIntervalSinceReferenceDate: 790_000_000)
        let ids = ["bench_press", "squat", "deadlift", "overhead_press", "barbell_row", "pull_up"]
        let routineId = UUID()
        let steps = ids.enumerated().map { Step(routineId: routineId, order: $0.offset, title: $0.element, sets: 4, repsTarget: 8, restSeconds: 90, exerciseId: $0.element) }
        var sessions: [Session] = [], results: [StepResult] = []
        for n in 0..<624 {
            let s = Session(routineId: routineId, dayDate: origin, startedAt: origin.addingTimeInterval(Double(-n) * 86_400 * 1.75), status: .completed)
            sessions.append(s)
            for step in steps { for i in 0..<4 {
                results.append(StepResult(sessionId: s.id, stepId: step.id, setIndex: i, done: true, actualReps: 8, weightKg: 60,
                                          plannedSetsAtExecution: 4, exerciseIdAtExecution: step.exerciseId, exerciseTitleAtExecution: step.title))
            } }
        }
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            _ = PreviousPerformanceQuery.recentComplete(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 4, limit: 2,
                                                         steps: steps, sessions: sessions, results: results)
            _ = StrengthProgressQuery.histories(steps: steps, sessions: sessions, results: results, onlyExerciseId: "bench_press")
        }
        print("ProgressionAdvisorScaleTests: \(results.count) results in \(elapsed)")
        #expect(elapsed < .seconds(3))
    }
}
