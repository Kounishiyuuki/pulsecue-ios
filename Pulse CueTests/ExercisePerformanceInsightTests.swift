//
//  ExercisePerformanceInsightTests.swift
//  Pulse CueTests
//
//  Unit tests for the pure Previous Performance query and Progression rule:
//  exercise matching by stable exerciseId, latest-session selection,
//  completed-set filtering, current-session exclusion, determinism, and the
//  conservative reps guidance (achieve → +1, miss → hold, no data / cardio →
//  none). Fixtures are plain model objects; no ModelContext / persistence.
//

import Foundation
import Testing
@testable import Pulse_Cue

@MainActor
struct ExercisePerformanceInsightTests {

    private func step(_ exerciseId: String?, id: UUID = UUID(), order: Int = 0) -> Step {
        Step(id: id, routineId: UUID(), order: order, title: "x", sets: 3, repsTarget: 10, restSeconds: 60, exerciseId: exerciseId)
    }

    private func session(_ id: UUID, daysAgo: Int, status: SessionStatus = .completed) -> Session {
        Session(id: id, routineId: UUID(), dayDate: .now, startedAt: Date().addingTimeInterval(TimeInterval(-daysAgo * 86_400)), status: status)
    }

    private func result(_ sessionId: UUID, _ stepId: UUID, set: Int, reps: Int?, done: Bool = true) -> StepResult {
        StepResult(sessionId: sessionId, stepId: stepId, setIndex: set, done: done, actualReps: reps)
    }

    // MARK: - Previous Performance

    @Test
    func noHistoryYieldsNil() {
        let s = step("bench_press")
        let result = PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
            steps: [s], sessions: [], results: []
        )
        #expect(result == nil)
    }

    @Test
    func matchesExerciseByStableIdAndReturnsCompletedReps() {
        let bench = step("bench_press")
        let sess = session(UUID(), daysAgo: 2)
        let results = [
            result(sess.id, bench.id, set: 0, reps: 10),
            result(sess.id, bench.id, set: 1, reps: 10),
            result(sess.id, bench.id, set: 2, reps: 9),
        ]
        let perf = PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
            steps: [bench], sessions: [sess], results: results
        )
        #expect(perf?.setReps == [10, 10, 9])
    }

    @Test
    func selectsLatestSessionAndIgnoresOlder() {
        let bench = step("bench_press")
        let older = session(UUID(), daysAgo: 7)
        let newer = session(UUID(), daysAgo: 2)
        let results = [
            result(older.id, bench.id, set: 0, reps: 8),
            result(newer.id, bench.id, set: 0, reps: 10),
            result(newer.id, bench.id, set: 1, reps: 10),
        ]
        let perf = PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
            steps: [bench], sessions: [older, newer], results: results
        )
        #expect(perf?.setReps == [10, 10]) // newer session, not the older 8
    }

    @Test
    func ignoresIncompleteSetsAndOtherExercises() {
        let bench = step("bench_press")
        let chest = step("chest_press")
        let sess = session(UUID(), daysAgo: 1)
        let results = [
            result(sess.id, bench.id, set: 0, reps: 10),
            result(sess.id, bench.id, set: 1, reps: nil, done: false), // skipped
            result(sess.id, chest.id, set: 0, reps: 12),               // other exercise
        ]
        let perf = PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3,
            steps: [bench, chest], sessions: [sess], results: results
        )
        #expect(perf?.setReps == [10]) // only the completed bench set
    }

    @Test
    func excludesTheInProgressSession() {
        let bench = step("bench_press")
        let past = session(UUID(), daysAgo: 3)
        let current = session(UUID(), daysAgo: 0)
        let results = [
            result(past.id, bench.id, set: 0, reps: 9),
            result(current.id, bench.id, set: 0, reps: 10), // this session, must be ignored
        ]
        let perf = PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: current.id, expectedSets: 3,
            steps: [bench], sessions: [past, current], results: results
        )
        #expect(perf?.setReps == [9]) // the past session, not the current 10
    }

    @Test
    func matchesReplacedExerciseIdentityAcrossRoutines() {
        // A later routine's step carries the same exerciseId (e.g. after an
        // Exercise Replacement swapped to it): history is still found by id.
        let originalStep = step("chest_press")
        let swappedInStep = step("chest_press") // different Step object / routine
        let sess = session(UUID(), daysAgo: 2)
        let results = [result(sess.id, originalStep.id, set: 0, reps: 11)]
        let perf = PreviousPerformanceQuery.latest(
            exerciseId: "chest_press", excludingSessionId: nil, expectedSets: 3,
            steps: [originalStep, swappedInStep], sessions: [sess], results: results
        )
        #expect(perf?.setReps == [11])
    }

    @Test
    func queryIsDeterministic() {
        let bench = step("bench_press")
        let a = session(UUID(), daysAgo: 2)
        let b = session(UUID(), daysAgo: 2) // same date → id tie-break
        let results = [
            result(a.id, bench.id, set: 0, reps: 10),
            result(b.id, bench.id, set: 0, reps: 8),
        ]
        let first = PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3, steps: [bench], sessions: [a, b], results: results)
        let second = PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3, steps: [bench], sessions: [a, b], results: results)
        #expect(first == second)
    }

    // MARK: - Which session counts as "last time"

    /// `count` done sets of 10 reps (and 60 kg) for `stepId` in `sessionId`.
    private func sets(_ sessionId: UUID, _ stepId: UUID, done count: Int, skipped: Int = 0) -> [StepResult] {
        (0..<count).map { StepResult(sessionId: sessionId, stepId: stepId, setIndex: $0, done: true, actualReps: 10, weightKg: 60) }
            + (count..<(count + skipped)).map { StepResult(sessionId: sessionId, stepId: stepId, setIndex: $0, done: false, actualReps: nil) }
    }

    private func latest(_ bench: Step, _ sessions: [Session], _ results: [StepResult], excluding: UUID? = nil) -> PreviousPerformance? {
        PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: excluding, expectedSets: 3, steps: [bench], sessions: sessions, results: results)
    }

    @Test
    func newerAbandonedPartialDoesNotHideAnOlderFullRecord() {
        let bench = step("bench_press")
        let full = session(UUID(), daysAgo: 5)
        let partial = session(UUID(), daysAgo: 3, status: .abandoned)
        let perf = latest(bench, [full, partial], sets(full.id, bench.id, done: 3) + sets(partial.id, bench.id, done: 1))
        #expect(perf?.date == full.startedAt)
        #expect(perf?.sets.count == 3)
    }

    @Test
    func inProgressSessionIsNeverLastTime() {
        let bench = step("bench_press")
        let full = session(UUID(), daysAgo: 5)
        let running = session(UUID(), daysAgo: 1, status: .inProgress)
        let perf = latest(bench, [full, running], sets(full.id, bench.id, done: 3) + sets(running.id, bench.id, done: 3))
        #expect(perf?.date == full.startedAt)
        // Only an in-progress record → nothing to show.
        #expect(latest(bench, [running], sets(running.id, bench.id, done: 3)) == nil)
    }

    @Test
    func abandonedSessionWithThisExerciseFullyDoneCounts() {
        let bench = step("bench_press")
        let older = session(UUID(), daysAgo: 7)
        let abandoned = session(UUID(), daysAgo: 2, status: .abandoned)
        let perf = latest(bench, [older, abandoned], sets(older.id, bench.id, done: 3) + sets(abandoned.id, bench.id, done: 3))
        #expect(perf?.date == abandoned.startedAt)
    }

    @Test
    func withoutAnyFullRecordTheNewestPartialIsShownAndHeld() throws {
        let bench = step("bench_press")
        let older = session(UUID(), daysAgo: 7, status: .abandoned)
        let newer = session(UUID(), daysAgo: 2, status: .abandoned)
        let perf = try #require(latest(bench, [older, newer], sets(older.id, bench.id, done: 1) + sets(newer.id, bench.id, done: 2)))
        #expect(perf.date == newer.startedAt)
        #expect(perf.sets.count == 2)
        let s = ProgressionRule.suggest(previous: perf, baselineReps: 10, expectedSets: 3, allowsRepProgression: true, allowsWeightProgression: true)
        #expect(s?.kind == .holdReps)
        #expect(s?.suggestedWeightKg == nil)
    }

    @Test
    func resumedSessionCountsOnlyOnceFinished() {
        let bench = step("bench_press")
        let older = session(UUID(), daysAgo: 7)
        let resumed = session(UUID(), daysAgo: 1, status: .inProgress)
        let olderSets = sets(older.id, bench.id, done: 3)
        #expect(latest(bench, [older, resumed], olderSets + sets(resumed.id, bench.id, done: 1))?.date == older.startedAt)
        resumed.status = .completed
        #expect(latest(bench, [older, resumed], olderSets + sets(resumed.id, bench.id, done: 3))?.date == resumed.startedAt)
    }

    @Test
    func completedSessionWithSkippedSetsIsNotAFullRecord() {
        let bench = step("bench_press")
        let full = session(UUID(), daysAgo: 7)
        let skipped = session(UUID(), daysAgo: 2) // .completed, but 2 of 3 skipped
        let perf = latest(bench, [full, skipped], sets(full.id, bench.id, done: 3) + sets(skipped.id, bench.id, done: 1, skipped: 2))
        #expect(perf?.date == full.startedAt)
    }

    @Test
    func newestOfSeveralFullRecordsWins() {
        let bench = step("bench_press")
        let a = session(UUID(), daysAgo: 9)
        let b = session(UUID(), daysAgo: 4)
        let c = session(UUID(), daysAgo: 6, status: .abandoned)
        let perf = latest(bench, [a, b, c], sets(a.id, bench.id, done: 3) + sets(b.id, bench.id, done: 3) + sets(c.id, bench.id, done: 3))
        #expect(perf?.date == b.startedAt)
    }

    // MARK: Duplicated steps of one exercise in one session

    /// `count` done sets for `stepId`, each at `weight` and `reps`.
    private func stepSets(_ sessionId: UUID, _ stepId: UUID, done count: Int, weight: Double = 60, reps: Int = 10) -> [StepResult] {
        (0..<count).map { StepResult(sessionId: sessionId, stepId: stepId, setIndex: $0, done: true, actualReps: reps, weightKg: weight) }
    }

    private func latest(_ steps: [Step], _ sessions: [Session], _ results: [StepResult], order: Int?) -> PreviousPerformance? {
        PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3, currentStepOrder: order, steps: steps, sessions: sessions, results: results)
    }

    @Test
    func fullStepWinsOverItsPartialDuplicateInTheSameSession() {
        let a = step("bench_press", order: 0), b = step("bench_press", order: 1)
        let sess = session(UUID(), daysAgo: 2)
        let perf = latest([a, b], [sess], stepSets(sess.id, a.id, done: 3, weight: 80) + stepSets(sess.id, b.id, done: 1, weight: 50), order: 1)
        #expect(perf?.sets.count == 3)
        #expect(perf?.setWeightsKg == [80, 80, 80])
    }

    @Test
    func twoPartialStepsNeverAddUpToAFullRecord() throws {
        let a = step("bench_press", order: 0), b = step("bench_press", order: 1)
        let sess = session(UUID(), daysAgo: 2)
        let perf = try #require(latest([a, b], [sess], stepSets(sess.id, a.id, done: 2) + stepSets(sess.id, b.id, done: 1), order: 0))
        #expect(perf.sets.count == 2) // step A alone, not 2 + 1
        let s = ProgressionRule.suggest(previous: perf, baselineReps: 10, expectedSets: 3, allowsRepProgression: true, allowsWeightProgression: true)
        #expect(s?.kind == .holdReps)
        #expect(s?.suggestedWeightKg == nil)
    }

    @Test
    func twoFullStepsAreNotSixSetsAndThePickIsStable() {
        let a = step("bench_press", id: UUID(), order: 0), b = step("bench_press", id: UUID(), order: 1)
        let sess = session(UUID(), daysAgo: 2)
        let results = stepSets(sess.id, a.id, done: 3, weight: 80) + stepSets(sess.id, b.id, done: 3, weight: 50)
        // No order match → lowest order (A), regardless of input order.
        let first = latest([a, b], [sess], results, order: 5)
        let second = latest([b, a], [sess], results.reversed(), order: 5)
        #expect(first?.sets.count == 3)
        #expect(first?.setWeightsKg == [80, 80, 80])
        #expect(first == second)
    }

    @Test
    func twoPartialStepsAreNotMixedIntoFourSets() {
        let a = step("bench_press", order: 0), b = step("bench_press", order: 1)
        let sess = session(UUID(), daysAgo: 2)
        let perf = latest([a, b], [sess], stepSets(sess.id, a.id, done: 2, weight: 80) + stepSets(sess.id, b.id, done: 2, weight: 50), order: 0)
        #expect(perf?.sets.count == 2)
        #expect(perf?.setWeightsKg == [80, 80])
    }

    @Test
    func matchingStepOrderWinsAmongFullDuplicates() {
        let a = step("bench_press", order: 0), b = step("bench_press", order: 1)
        let sess = session(UUID(), daysAgo: 2)
        let results = stepSets(sess.id, a.id, done: 3, weight: 80) + stepSets(sess.id, b.id, done: 3, weight: 50)
        #expect(latest([a, b], [sess], results, order: 1)?.setWeightsKg == [50, 50, 50])
        #expect(latest([a, b], [sess], results, order: 0)?.setWeightsKg == [80, 80, 80])
    }

    @Test
    func fullDuplicateInAnOlderSessionBeatsANewerPartialStep() {
        let a = step("bench_press", order: 0), b = step("bench_press", order: 1)
        let older = session(UUID(), daysAgo: 7)
        let newer = session(UUID(), daysAgo: 2, status: .abandoned)
        let results = stepSets(older.id, a.id, done: 3) + stepSets(newer.id, a.id, done: 2) + stepSets(newer.id, b.id, done: 1)
        let perf = latest([a, b], [older, newer], results, order: 0)
        #expect(perf?.date == older.startedAt)
        #expect(perf?.sets.count == 3)
    }

    @Test
    func otherExercisesNeverCountTowardTheSetTotal() {
        let bench = step("bench_press")
        let squat = step("barbell_squat")
        let full = session(UUID(), daysAgo: 7)
        let newer = session(UUID(), daysAgo: 2, status: .abandoned)
        // The newer session has 3 done sets in total, but only 1 is bench.
        let results = sets(full.id, bench.id, done: 3) + sets(newer.id, bench.id, done: 1) + sets(newer.id, squat.id, done: 2)
        let perf = PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 3, steps: [bench, squat], sessions: [full, newer], results: results)
        #expect(perf?.date == full.startedAt)
    }

    // MARK: Set counts other than 3, and session recency vs step order

    @Test
    func twoSetPlanPrefersTheOlderFullRecordAndProgresses() throws {
        let bench = step("bench_press")
        let full = session(UUID(), daysAgo: 7)
        let partial = session(UUID(), daysAgo: 2, status: .abandoned)
        let perf = try #require(PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 2,
            steps: [bench], sessions: [full, partial],
            results: stepSets(full.id, bench.id, done: 2) + stepSets(partial.id, bench.id, done: 1)
        ))
        #expect(perf.date == full.startedAt)
        #expect(perf.sets.count == 2)
        let s = ProgressionRule.suggest(previous: perf, baselineReps: 10, expectedSets: 2, allowsRepProgression: true, allowsWeightProgression: true)
        #expect(s?.kind == .increaseWeight)
        #expect(s?.suggestedWeightKg == 62.5)
    }

    @Test
    func fourSetPlanPrefersTheOlderFullRecord() {
        let bench = step("bench_press")
        let full = session(UUID(), daysAgo: 7)
        let partial = session(UUID(), daysAgo: 2, status: .abandoned)
        let perf = PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 4,
            steps: [bench], sessions: [full, partial],
            results: stepSets(full.id, bench.id, done: 4) + stepSets(partial.id, bench.id, done: 3)
        )
        #expect(perf?.date == full.startedAt)
        #expect(perf?.sets.count == 4)
    }

    @Test
    func newerSessionBeatsAnOlderOneWhoseStepOrderMatches() {
        let a = step("bench_press", order: 0), b = step("bench_press", order: 1)
        let older = session(UUID(), daysAgo: 5)
        let newer = session(UUID(), daysAgo: 3)
        let results = stepSets(older.id, a.id, done: 3, weight: 80) + stepSets(newer.id, b.id, done: 3, weight: 50)
        // currentStepOrder only breaks ties inside one session; it never
        // reorders sessions by recency.
        let perf = latest([a, b], [older, newer], results, order: 0)
        #expect(perf?.date == newer.startedAt)
        #expect(perf?.setWeightsKg == [50, 50, 50])
    }

    // MARK: - Progression

    @Test
    func achievingEverySetSuggestsOneMoreRep() {
        let prev = PreviousPerformance(date: .now, setReps: [10, 10, 10])
        let s = ProgressionRule.suggest(previous: prev, baselineReps: 10, expectedSets: 3, allowsRepProgression: true, allowsWeightProgression: true)
        #expect(s?.suggestedReps == 11)
        #expect(s?.isProgression == true)
    }

    @Test
    func missingASetHoldsTheTarget() {
        let prev = PreviousPerformance(date: .now, setReps: [10, 10, 8])
        let s = ProgressionRule.suggest(previous: prev, baselineReps: 10, expectedSets: 3, allowsRepProgression: true, allowsWeightProgression: true)
        #expect(s?.suggestedReps == 10)
        #expect(s?.isProgression == false)
    }

    @Test
    func clearRegressionHoldsTheTarget() {
        let prev = PreviousPerformance(date: .now, setReps: [6, 5, 5])
        let s = ProgressionRule.suggest(previous: prev, baselineReps: 10, expectedSets: 3, allowsRepProgression: true, allowsWeightProgression: true)
        #expect(s?.suggestedReps == 10)
    }

    @Test
    func noPreviousDataYieldsNoSuggestion() {
        #expect(ProgressionRule.suggest(previous: nil, baselineReps: 10, expectedSets: 3, allowsRepProgression: true, allowsWeightProgression: true) == nil)
    }

    @Test
    func nonRepExerciseYieldsNoSuggestion() {
        // e.g. cardio — rep progression makes no sense.
        let prev = PreviousPerformance(date: .now, setReps: [10, 10, 10])
        #expect(ProgressionRule.suggest(previous: prev, baselineReps: 10, expectedSets: 3, allowsRepProgression: false, allowsWeightProgression: true) == nil)
    }
}

/// Weighted progression: load increase only when last time is unambiguous,
/// reps-only fallback otherwise, and the Runner card wording.
struct WeightedProgressionRuleTests {

    private func prev(_ reps: [Int], _ weights: [Double?]) -> PreviousPerformance {
        PreviousPerformance(date: .now, sets: zip(reps, weights).map { PreviousSetPerformance(reps: $0, weightKg: $1) })
    }

    private func suggest(_ p: PreviousPerformance?, sets: Int = 3, reps: Bool = true, weight: Bool = true) -> ProgressionSuggestion? {
        ProgressionRule.suggest(previous: p, baselineReps: 10, expectedSets: sets, allowsRepProgression: reps, allowsWeightProgression: weight)
    }

    @Test func sameWeightEverySetAtTargetIncreasesWeight() {
        let s = suggest(prev([10, 10, 10], [60, 60, 60]))
        #expect(s?.kind == .increaseWeight)
        #expect(s?.suggestedWeightKg == 62.5)
        #expect(s?.suggestedReps == 10)
        #expect(s?.previousWorkingWeightKg == 60)
    }

    @Test func aMissedSetHoldsTheWeightNeverDeloads() {
        let s = suggest(prev([10, 10, 9], [60, 60, 60]))
        #expect(s?.kind == .holdWeight)
        #expect(s?.suggestedWeightKg == 60)
        #expect(s?.suggestedReps == 10)
        let worse = suggest(prev([10, 9, 8], [60, 60, 60]))
        #expect(worse?.suggestedWeightKg == 60)
    }

    @Test func fewerSetsThanExpectedNeverProgresses() {
        for p in [prev([10, 10], [60, 60]), prev([10], [60]), prev([10, 10], [nil, nil])] {
            let s = suggest(p)
            #expect(s?.kind == .holdReps)
            #expect(s?.suggestedReps == 10)
            #expect(s?.suggestedWeightKg == nil)
        }
    }

    @Test func moreSetsThanExpectedNeverProgresses() {
        let s = suggest(prev([10, 10, 10, 10], [60, 60, 60, 60]))
        #expect(s?.kind == .holdReps)
        #expect(s?.suggestedWeightKg == nil)
    }

    @Test func mixedWeightsNeverPickAWorkingWeight() {
        let s = suggest(prev([10, 10, 10], [60, 60, 57.5]))
        #expect(s?.suggestedWeightKg == nil)
        #expect(s?.kind == .increaseReps)
        #expect(s?.suggestedReps == 11)
    }

    @Test func partlyMissingWeightNeverIncreasesLoad() {
        let s = suggest(prev([10, 10, 10], [60, nil, 60]))
        #expect(s?.suggestedWeightKg == nil)
        #expect(s?.kind != .increaseWeight)
    }

    @Test func legacyHistoryWithoutWeightKeepsTheRepRule() {
        let up = suggest(prev([10, 10, 10], [nil, nil, nil]))
        #expect(up?.kind == .increaseReps)
        #expect(up?.suggestedReps == 11)
        #expect(up?.suggestedWeightKg == nil)
        let hold = suggest(prev([10, 10, 8], [nil, nil, nil]))
        #expect(hold?.kind == .holdReps)
        #expect(hold?.suggestedReps == 10)
    }

    @Test func zeroKilogramsFallsBackToReps() {
        let s = suggest(prev([10, 10, 10], [0, 0, 0]))
        #expect(s?.kind == .increaseReps)
        #expect(s?.suggestedWeightKg == nil)
        #expect(s?.suggestedReps == 11)
    }

    @Test func incrementLandingExactlyOnTheMaximumIsAllowed() {
        let s = suggest(prev([10, 10, 10], [997.5, 997.5, 997.5]))
        #expect(s?.kind == .increaseWeight)
        #expect(s?.suggestedWeightKg == 1000.0)
    }

    @Test func neverSuggestsAboveTheMaximum() {
        let s = suggest(prev([10, 10, 10], [SetWeight.maximumKg, SetWeight.maximumKg, SetWeight.maximumKg]))
        #expect(s?.kind == .holdWeight)
        #expect(s?.suggestedWeightKg == SetWeight.maximumKg)
        let near = suggest(prev([10, 10, 10], [999, 999, 999]))
        #expect((near?.suggestedWeightKg ?? 0) <= SetWeight.maximumKg)
        #expect(near?.kind == .holdWeight)
    }

    @Test func cardioOrNonRepYieldsNoSuggestion() {
        #expect(suggest(prev([10, 10, 10], [60, 60, 60]), reps: false) == nil)
    }

    @Test func weightUntrackedExerciseUsesTheRepRuleOnly() {
        // e.g. a duration-based exercise: load never drives the suggestion.
        let s = suggest(prev([10, 10, 10], [60, 60, 60]), weight: false)
        #expect(s?.kind == .increaseReps)
        #expect(s?.suggestedWeightKg == nil)
    }

    @Test func insufficientHistoryYieldsNothing() {
        #expect(suggest(nil) == nil)
        #expect(suggest(PreviousPerformance(date: .now, sets: [])) == nil)
    }

    @Test func incrementIsOneConstant() {
        #expect(ProgressionRule.weightIncrementKg == 2.5)
    }

    @Test func repsAndWeightStayPairedPerSet() {
        let p = PreviousPerformance(date: .now, setReps: [10, 9], setWeightsKg: [60])
        #expect(p.sets == [PreviousSetPerformance(reps: 10, weightKg: 60), PreviousSetPerformance(reps: 9, weightKg: nil)])
        #expect(p.setReps == [10, 9])
        #expect(p.setWeightsKg == [60, nil])
    }

    // MARK: - Presentation

    @Test func weightIncreaseText() throws {
        let s = try #require(suggest(prev([10, 10, 10], [60, 60, 60])))
        #expect(ProgressionPresentation.suggestionText(s) == "62.5\u{00A0}kg・各セット 10 回")
        #expect(ProgressionPresentation.reasonText(s) == "前回は同じ重量で全セット目標回数を達成")
        #expect(ProgressionPresentation.applyAccessibilityLabel(s) == "目安の重量とレップ数を適用")
        #expect(ProgressionPresentation.previousText(prev([10, 10, 10], [60, 60, 60])) == "60\u{00A0}kg × 10 / 10 / 10 回")
    }

    @Test func weightedHoldText() throws {
        let s = try #require(suggest(prev([10, 10, 9], [60, 60, 60])))
        #expect(ProgressionPresentation.suggestionText(s) == "60\u{00A0}kg・各セット 10 回")
        #expect(ProgressionPresentation.reasonText(s) == nil)
    }

    @Test func legacyRepTextIsUnchanged() throws {
        let up = try #require(suggest(prev([10, 10, 10], [nil, nil, nil])))
        #expect(ProgressionPresentation.suggestionText(up) == "各セット 10〜11 回")
        #expect(ProgressionPresentation.applyAccessibilityLabel(up) == "目安のレップ数を適用")
        #expect(ProgressionPresentation.previousText(prev([10, 10, 10], [nil, nil, nil])) == "10 / 10 / 10 回")
        let hold = try #require(suggest(prev([10, 10], [nil, nil])))
        #expect(ProgressionPresentation.suggestionText(hold) == "各セット 10 回")
    }

    @Test func weightTextNeverSplitsNumberFromUnit() {
        #expect(ProgressionPresentation.weightText(62.5) == "62.5\u{00A0}kg")
        #expect(ProgressionPresentation.weightText(60) == "60\u{00A0}kg")
    }

    @Test func mixedWeightTextKeepsEachSetPaired() {
        #expect(ProgressionPresentation.previousText(prev([10, 10, 9], [60, 60, 57.5])) == "60\u{00A0}kg×10 / 60\u{00A0}kg×10 / 57.5\u{00A0}kg×9")
        #expect(ProgressionPresentation.previousText(prev([10, 8], [60, nil])) == "60\u{00A0}kg×10 / 8回")
    }
}


/// 案F: a changed set count judged against what last time actually planned
/// (`StepResult.plannedSetsAtExecution`), with legacy records kept on the
/// pre-V13 rule and anything ambiguous held.
struct PlannedSetsProgressionRuleTests {

    private func prev(_ reps: [Int], _ weights: [Double?]? = nil, planned: Int?) -> PreviousPerformance {
        let w = weights ?? Array(repeating: nil, count: reps.count)
        return PreviousPerformance(
            date: .now,
            sets: zip(reps, w).map { PreviousSetPerformance(reps: $0, weightKg: $1) },
            plannedSetCount: planned
        )
    }

    private func suggest(_ p: PreviousPerformance, sets: Int, weight: Bool = true) -> ProgressionSuggestion? {
        ProgressionRule.suggest(previous: p, baselineReps: 10, expectedSets: sets, allowsRepProgression: true, allowsWeightProgression: weight)
    }

    // MARK: weighted

    @Test func a_fourToThreeAllAchievedIncreasesWeight() {
        let s = suggest(prev([10, 10, 10, 10], [60, 60, 60, 60], planned: 4), sets: 3)
        #expect(s?.kind == .increaseWeight)
        #expect(s?.suggestedWeightKg == 62.5)
        #expect(s?.suggestedReps == 10)
    }

    @Test func b_fourToThreeLastSetMissedHoldsWeight() {
        let s = suggest(prev([10, 10, 10, 8], [60, 60, 60, 60], planned: 4), sets: 3)
        #expect(s?.kind == .holdWeight)
        #expect(s?.suggestedWeightKg == 60)
        #expect(s?.suggestedReps == 10)
    }

    @Test func c_threeToFourAllAchievedHoldsWeight() {
        let s = suggest(prev([10, 10, 10], [60, 60, 60], planned: 3), sets: 4)
        #expect(s?.kind == .holdWeight)
        #expect(s?.suggestedWeightKg == 60)
        #expect(s?.suggestedReps == 10)
    }

    @Test func d_threeToFourWithMissHoldsWeightNeverDown() {
        let s = suggest(prev([10, 10, 8], [60, 60, 60], planned: 3), sets: 4)
        #expect(s?.kind == .holdWeight)
        #expect(s?.suggestedWeightKg == 60)
    }

    @Test func e_twoToFourHoldsWeight() {
        let s = suggest(prev([10, 10], [60, 60], planned: 2), sets: 4)
        #expect(s?.kind == .holdWeight)
        #expect(s?.suggestedWeightKg == 60)
    }

    @Test func f_fourToTwoAllAchievedIncreasesWeight() {
        let s = suggest(prev([10, 10, 10, 10], [60, 60, 60, 60], planned: 4), sets: 2)
        #expect(s?.kind == .increaseWeight)
        #expect(s?.suggestedWeightKg == 62.5)
    }

    @Test func g_fourToTwoLastSetMissedHoldsWeight() {
        let s = suggest(prev([10, 10, 10, 9], [60, 60, 60, 60], planned: 4), sets: 2)
        #expect(s?.kind == .holdWeight)
        #expect(s?.suggestedWeightKg == 60)
    }

    @Test func sameSnapshotKeepsTheExistingRuleAndCeiling() {
        #expect(suggest(prev([10, 10, 10], [60, 60, 60], planned: 3), sets: 3)?.kind == .increaseWeight)
        #expect(suggest(prev([10, 10, 9], [60, 60, 60], planned: 3), sets: 3)?.kind == .holdWeight)
        let top = suggest(prev([10, 10, 10, 10], [999, 999, 999, 999], planned: 4), sets: 3)
        #expect(top?.kind == .holdWeight)
        #expect(top?.suggestedWeightKg == 999)
    }

    // MARK: reps-only

    @Test func h_repsOnlyThreeToFourHoldsReps() {
        let s = suggest(prev([10, 10, 10], planned: 3), sets: 4)
        #expect(s?.kind == .holdReps)
        #expect(s?.suggestedReps == 10)
    }

    @Test func i_repsOnlyFourToThreeAllAchievedAddsARep() {
        let s = suggest(prev([10, 10, 10, 10], planned: 4), sets: 3)
        #expect(s?.kind == .increaseReps)
        #expect(s?.suggestedReps == 11)
    }

    @Test func j_repsOnlyFourToThreeLastSetMissedHoldsReps() {
        let s = suggest(prev([10, 10, 10, 8], planned: 4), sets: 3)
        #expect(s?.kind == .holdReps)
        #expect(s?.suggestedReps == 10)
    }

    @Test func k_mixedWeightThreeToFourHoldsReps() {
        let s = suggest(prev([10, 10, 10], [60, 57.5, 60], planned: 3), sets: 4)
        #expect(s?.kind == .holdReps)
        #expect(s?.suggestedWeightKg == nil)
    }

    @Test func l_zeroKgThreeToFourHoldsReps() {
        let s = suggest(prev([10, 10, 10], [0, 0, 0], planned: 3), sets: 4)
        #expect(s?.kind == .holdReps)
        #expect(s?.suggestedReps == 10)
    }

    @Test func m_mixedWeightFourToThreeAllAchievedAddsARep() {
        let s = suggest(prev([10, 10, 10, 10], [60, 57.5, 60, 60], planned: 4), sets: 3)
        #expect(s?.kind == .increaseReps)
        #expect(s?.suggestedReps == 11)
    }

    // MARK: partial / inconsistent

    @Test func n_partialSnapshotWeightedHoldsWeight() {
        let s = suggest(prev([10, 10], [60, 60], planned: 4), sets: 4)
        #expect(s?.kind == .holdWeight)
        #expect(s?.suggestedWeightKg == 60)
        // Also when today's count happens to equal the done count.
        #expect(suggest(prev([10, 10], [60, 60], planned: 4), sets: 2)?.kind == .holdWeight)
    }

    @Test func o_partialSnapshotRepsOnlyHoldsReps() {
        #expect(suggest(prev([10, 10], planned: 4), sets: 4)?.kind == .holdReps)
        #expect(suggest(prev([10, 10], planned: 4), sets: 2)?.kind == .holdReps)
    }

    @Test func inconsistentSnapshotNeverProgresses() {
        let p = PreviousPerformance(
            date: .now,
            sets: [10, 10, 10].map { PreviousSetPerformance(reps: $0, weightKg: 60) },
            plannedSetCount: 3,
            hasInconsistentPlannedSets: true
        )
        #expect(p.plannedSetCount == nil)
        #expect(!p.isComplete(expectedSets: 3))
        let s = suggest(p, sets: 3)
        #expect(s?.kind == .holdWeight)
        #expect(s?.suggestedWeightKg == 60)
        #expect(suggest(p, sets: 3, weight: false)?.kind == .holdReps)
    }

    // MARK: legacy

    @Test func p_legacySameCountKeepsTheExistingRule() {
        #expect(suggest(prev([10, 10, 10], [60, 60, 60], planned: nil), sets: 3)?.kind == .increaseWeight)
        #expect(suggest(prev([10, 10, 10], planned: nil), sets: 3)?.kind == .increaseReps)
        let s = suggest(prev([10, 10, 10], [60, 60, 60], planned: nil), sets: 3)
        #expect(s?.previousSetCount == nil)
        #expect(s.flatMap(ProgressionPresentation.reasonText) == "前回は同じ重量で全セット目標回数を達成")
    }

    @Test func q_legacyDifferentCountHoldsAsBefore() {
        // Same data that progresses with a snapshot of 4 → held without one.
        let s = suggest(prev([10, 10, 10, 10], [60, 60, 60, 60], planned: nil), sets: 3)
        #expect(s?.kind == .holdReps)
        #expect(s?.suggestedWeightKg == nil)
        #expect(s.flatMap(ProgressionPresentation.reasonText) == nil)
        #expect(suggest(prev([10, 10, 10], planned: nil), sets: 4)?.kind == .holdReps)
    }

    // MARK: reason

    @Test func reasonNamesTheSetCountChange() {
        let down = suggest(prev([10, 10, 10, 10], [60, 60, 60, 60], planned: 4), sets: 3)
        #expect(down?.previousSetCount == 4)
        #expect(down?.expectedSetCount == 3)
        #expect(down.flatMap(ProgressionPresentation.reasonText) == "前回は4セットをすべて達成。今回は3セット")
        let up = suggest(prev([10, 10, 10], [60, 60, 60], planned: 3), sets: 4)
        #expect(up.flatMap(ProgressionPresentation.reasonText) == "前回は3セット、今回は4セットのため重量を維持")
        let upReps = suggest(prev([10, 10, 10], planned: 3), sets: 4)
        #expect(upReps.flatMap(ProgressionPresentation.reasonText) == "前回は3セット、今回は4セットのため回数を維持")
        let downMiss = suggest(prev([10, 10, 10, 8], [60, 60, 60, 60], planned: 4), sets: 3)
        #expect(downMiss.flatMap(ProgressionPresentation.reasonText) == "前回は4セット中に未達あり。今回は3セットのため重量を維持")
        let downRepsMiss = suggest(prev([10, 10, 10, 8], planned: 4), sets: 3)
        #expect(downRepsMiss.flatMap(ProgressionPresentation.reasonText) == "前回は4セット中に未達あり。今回は3セットのため回数を維持")
        let repsDown = suggest(prev([10, 10, 10, 10], planned: 4), sets: 3)
        #expect(repsDown.flatMap(ProgressionPresentation.reasonText) == "前回は4セットをすべて達成。今回は3セット")
    }

    @Test func noNewReasonWithoutASetCountChangeOrForPartials() {
        #expect(suggest(prev([10, 10, 10], [60, 60, 60], planned: 3), sets: 3).flatMap(ProgressionPresentation.reasonText) == "前回は同じ重量で全セット目標回数を達成")
        #expect(suggest(prev([10, 10, 9], [60, 60, 60], planned: 3), sets: 3).flatMap(ProgressionPresentation.reasonText) == nil)
        #expect(suggest(prev([10, 10], [60, 60], planned: 4), sets: 3).flatMap(ProgressionPresentation.reasonText) == nil)
    }

    @Test func applyLabelUnchanged() throws {
        let w = try #require(suggest(prev([10, 10, 10], [60, 60, 60], planned: 3), sets: 4))
        #expect(ProgressionPresentation.applyAccessibilityLabel(w) == "目安の重量とレップ数を適用")
        let r = try #require(suggest(prev([10, 10, 10], planned: 3), sets: 4))
        #expect(ProgressionPresentation.applyAccessibilityLabel(r) == "目安のレップ数を適用")
    }
}

/// 案F selection: completeness against each record's own snapshot.
@MainActor
struct PlannedSetsPreviousPerformanceQueryTests {

    private func session(daysAgo: Int, status: SessionStatus = .completed) -> Session {
        Session(routineId: UUID(), dayDate: .now, startedAt: Date().addingTimeInterval(TimeInterval(-daysAgo * 86_400)), status: status)
    }

    private func sets(_ s: Session, _ stepId: UUID, reps: [Int], planned: [Int?], weight: Double? = 60) -> [StepResult] {
        zip(reps, planned).enumerated().map { i, pair in
            StepResult(sessionId: s.id, stepId: stepId, setIndex: i, done: true, actualReps: pair.0, weightKg: weight, plannedSetsAtExecution: pair.1)
        }
    }

    private func latest(_ steps: [Step], _ sessions: [Session], _ results: [StepResult], expected: Int, order: Int? = nil) -> PreviousPerformance? {
        PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: expected, currentStepOrder: order,
            steps: steps, sessions: sessions, results: results
        )
    }

    private let bench = Step(routineId: UUID(), order: 0, title: "x", sets: 3, repsTarget: 10, restSeconds: 60, exerciseId: "bench_press")

    @Test func s_olderThreeOfThreeBeatsNewerOneOfFour() throws {
        let old = session(daysAgo: 3), new = session(daysAgo: 1)
        let r = sets(old, bench.id, reps: [10, 10, 10], planned: [3, 3, 3]) + sets(new, bench.id, reps: [10], planned: [4])
        let p = try #require(latest([bench], [old, new], r, expected: 4))
        #expect(p.plannedSetCount == 3)
        #expect(p.sets.count == 3)
        #expect(p.isComplete(expectedSets: 4))
    }

    @Test func t_olderFourOfFourBeatsNewerOneOfThree() throws {
        let old = session(daysAgo: 3), new = session(daysAgo: 1)
        let r = sets(old, bench.id, reps: [10, 10, 10, 10], planned: [4, 4, 4, 4]) + sets(new, bench.id, reps: [10], planned: [3])
        let p = try #require(latest([bench], [old, new], r, expected: 3))
        #expect(p.plannedSetCount == 4)
        #expect(p.sets.count == 4)
    }

    @Test func u_abandonedThreeOfThreeIsComplete() throws {
        let old = session(daysAgo: 3), new = session(daysAgo: 1, status: .abandoned)
        let r = sets(old, bench.id, reps: [10, 10, 10], planned: [3, 3, 3]) + sets(new, bench.id, reps: [9, 9, 9], planned: [3, 3, 3])
        let p = try #require(latest([bench], [old, new], r, expected: 4))
        #expect(p.setReps == [9, 9, 9])
        #expect(p.isComplete(expectedSets: 4))
    }

    @Test func v_completedSessionWithThreeOfFourIsPartial() throws {
        let old = session(daysAgo: 3), new = session(daysAgo: 1)
        // Newer: 3 of 4 done — partial even though today's expectedSets is 3.
        let r = sets(old, bench.id, reps: [10, 10, 10], planned: [3, 3, 3]) + sets(new, bench.id, reps: [11, 11, 11], planned: [4, 4, 4])
        let p = try #require(latest([bench], [old, new], r, expected: 3))
        #expect(p.setReps == [10, 10, 10])
        // Alone, the partial one is the fallback and does not progress.
        let only = try #require(latest([bench], [new], sets(new, bench.id, reps: [11, 11, 11], planned: [4, 4, 4]), expected: 3))
        #expect(!only.isComplete(expectedSets: 3))
        #expect(ProgressionRule.suggest(previous: only, baselineReps: 10, expectedSets: 3, allowsRepProgression: true, allowsWeightProgression: true)?.kind == .holdWeight)
    }

    @Test func w_twoStepsOfOneExerciseAreNotMerged() throws {
        let other = Step(routineId: bench.routineId, order: 1, title: "x", sets: 2, repsTarget: 10, restSeconds: 60, exerciseId: "bench_press")
        let s = session(daysAgo: 1)
        let r = sets(s, bench.id, reps: [10, 10], planned: [2, 2]) + sets(s, other.id, reps: [10, 10], planned: [2, 2])
        let p = try #require(latest([bench, other], [s], r, expected: 4))
        #expect(p.sets.count == 2)
        #expect(p.plannedSetCount == 2)
    }

    @Test func x_rankingByStartedAtThenCurrentOrderIsKept() throws {
        let second = Step(routineId: bench.routineId, order: 1, title: "x", sets: 3, repsTarget: 10, restSeconds: 60, exerciseId: "bench_press")
        let old = session(daysAgo: 3), new = session(daysAgo: 1)
        let r = sets(old, bench.id, reps: [12, 12, 12], planned: [3, 3, 3])
            + sets(new, bench.id, reps: [10, 10, 10], planned: [3, 3, 3])
            + sets(new, second.id, reps: [8, 8, 8], planned: [3, 3, 3])
        #expect(latest([bench, second], [old, new], r, expected: 3, order: 1)?.setReps == [8, 8, 8])
        #expect(latest([bench, second], [old, new], r, expected: 3, order: 0)?.setReps == [10, 10, 10])
        #expect(latest([bench, second], [old, new], r, expected: 3)?.setReps == [10, 10, 10])
    }

    @Test func r_newerLegacyPartialDoesNotHideOlderSnapshotComplete() throws {
        let old = session(daysAgo: 3), new = session(daysAgo: 1)
        let r = sets(old, bench.id, reps: [10, 10, 10, 10], planned: [4, 4, 4, 4]) + sets(new, bench.id, reps: [10, 10], planned: [nil, nil])
        let p = try #require(latest([bench], [old, new], r, expected: 3))
        #expect(p.plannedSetCount == 4)
        // A newer legacy record that is full by the old rule still wins (compatibility).
        let r2 = sets(old, bench.id, reps: [10, 10, 10, 10], planned: [4, 4, 4, 4]) + sets(new, bench.id, reps: [9, 9, 9], planned: [nil, nil, nil])
        let p2 = try #require(latest([bench], [old, new], r2, expected: 3))
        #expect(p2.plannedSetCount == nil)
        #expect(p2.setReps == [9, 9, 9])
    }

    @Test func legacyRecordStaysUnknown() throws {
        let s = session(daysAgo: 1)
        let p = try #require(latest([bench], [s], sets(s, bench.id, reps: [10, 10, 10], planned: [nil, nil, nil]), expected: 3))
        #expect(p.plannedSetCount == nil)
        #expect(!p.hasInconsistentPlannedSets)
        #expect(p.isComplete(expectedSets: 3))
    }

    @Test func inconsistentSnapshotIsUnknownPartialAndHeld() throws {
        let old = session(daysAgo: 3), new = session(daysAgo: 1)
        let bad = sets(new, bench.id, reps: [10, 10, 10], planned: [3, 4, 3])
        let alone = try #require(latest([bench], [new], bad, expected: 3))
        #expect(alone.hasInconsistentPlannedSets)
        #expect(alone.plannedSetCount == nil)
        #expect(ProgressionRule.suggest(previous: alone, baselineReps: 10, expectedSets: 3, allowsRepProgression: true, allowsWeightProgression: true)?.kind == .holdWeight)
        #expect(ProgressionRule.suggest(previous: alone, baselineReps: 10, expectedSets: 4, allowsRepProgression: true, allowsWeightProgression: true)?.kind == .holdWeight)
        // nil mixed with a value is also inconsistent.
        let mixed = try #require(latest([bench], [new], sets(new, bench.id, reps: [10, 10, 10], planned: [3, nil, 3]), expected: 3))
        #expect(mixed.hasInconsistentPlannedSets)
        // An older consistent complete record is preferred over it.
        let withGood = bad + sets(old, bench.id, reps: [10, 10, 10], planned: [3, 3, 3])
        #expect(latest([bench], [old, new], withGood, expected: 3)?.plannedSetCount == 3)
    }
}

/// Hardening of 案F: inconsistent snapshots (skipped results included), the
/// snapshot-partial vs legacy-complete conflict, and the miss reason line.
@MainActor
struct PlannedSetsHardeningTests {

    private let bench = Step(routineId: UUID(), order: 0, title: "x", sets: 3, repsTarget: 10, restSeconds: 60, exerciseId: "bench_press")

    private func session(daysAgo: Int) -> Session {
        Session(routineId: UUID(), dayDate: .now, startedAt: Date().addingTimeInterval(TimeInterval(-daysAgo * 86_400)), status: .completed)
    }

    private func result(_ s: Session, set: Int, planned: Int?, done: Bool = true, reps: Int? = 10, weight: Double? = 60) -> StepResult {
        StepResult(sessionId: s.id, stepId: bench.id, setIndex: set, done: done, actualReps: done ? reps : nil, weightKg: done ? weight : nil, plannedSetsAtExecution: planned)
    }

    private func latest(_ sessions: [Session], _ results: [StepResult], expected: Int = 3) -> PreviousPerformance? {
        PreviousPerformanceQuery.latest(
            exerciseId: "bench_press", excludingSessionId: nil, expectedSets: expected,
            steps: [bench], sessions: sessions, results: results
        )
    }

    private func suggest(_ p: PreviousPerformance, expected: Int = 3, weight: Bool = true) -> ProgressionSuggestion? {
        ProgressionRule.suggest(previous: p, baselineReps: 10, expectedSets: expected, allowsRepProgression: true, allowsWeightProgression: weight)
    }

    /// Full sets at 60 kg × 10, every one at target, with the given snapshots.
    private func assertInconsistentHolds(_ planned: [Int?]) throws {
        let s = session(daysAgo: 1)
        let p = try #require(latest([s], planned.enumerated().map { result(s, set: $0, planned: $1) }))
        #expect(p.sets.count == 3)
        #expect(p.setReps == [10, 10, 10])
        #expect(p.hasInconsistentPlannedSets)
        #expect(p.plannedSetCount == nil)
        #expect(!p.isComplete(expectedSets: 3))

        let weighted = try #require(suggest(p))
        #expect(weighted.kind == .holdWeight)
        #expect(weighted.suggestedWeightKg == 60)
        #expect(weighted.suggestedReps == 10)
        #expect(!weighted.isProgression)
        #expect(weighted.previousSetCount == nil)
        #expect(ProgressionPresentation.reasonText(weighted) == nil)

        let reps = try #require(suggest(p, weight: false))
        #expect(reps.kind == .holdReps)
        #expect(reps.suggestedReps == 10)
        #expect(reps.suggestedWeightKg == nil)
    }

    @Test func a_valueNilValueIsInconsistentAndHeld() throws { try assertInconsistentHolds([3, nil, 3]) }
    @Test func b_nilValueNilIsInconsistentAndHeld() throws { try assertInconsistentHolds([nil, 3, nil]) }
    @Test func c_twoValuesAreInconsistentAndHeld() throws { try assertInconsistentHolds([3, 4, 3]) }

    @Test func skippedResultJoinsTheConsistencyCheck() throws {
        let s = session(daysAgo: 1)
        let r = [
            result(s, set: 0, planned: 3),
            result(s, set: 1, planned: 4, done: false),
            result(s, set: 2, planned: 3),
        ]
        let p = try #require(latest([s], r, expected: 2))
        // Sets still come from completed results only.
        #expect(p.setReps == [10, 10])
        #expect(p.hasInconsistentPlannedSets)
        #expect(p.plannedSetCount == nil)
        #expect(!p.isComplete(expectedSets: 2))
        let sug = try #require(suggest(p, expected: 2))
        #expect(sug.kind == .holdWeight)
        #expect(sug.suggestedWeightKg == 60)
        #expect(suggest(p, expected: 2, weight: false)?.kind == .holdReps)
    }

    @Test func consistentSkippedResultKeepsTheSnapshot() throws {
        // Normal V13 data: a skipped set carries the same snapshot.
        let s = session(daysAgo: 1)
        let r = [result(s, set: 0, planned: 3), result(s, set: 1, planned: 3), result(s, set: 2, planned: 3, done: false)]
        let p = try #require(latest([s], r))
        #expect(!p.hasInconsistentPlannedSets)
        #expect(p.plannedSetCount == 3)
        #expect(!p.isComplete(expectedSets: 3))
        #expect(suggest(p)?.kind == .holdWeight)
    }

    @Test func conflictC_newerSnapshotPartialLosesToOlderLegacyComplete() throws {
        let old = session(daysAgo: 5), new = session(daysAgo: 1)
        let r = [result(old, set: 0, planned: nil, reps: 12), result(old, set: 1, planned: nil, reps: 12), result(old, set: 2, planned: nil, reps: 12),
                 result(new, set: 0, planned: 4), result(new, set: 1, planned: 4)]
        let p = try #require(latest([old, new], r, expected: 3))
        #expect(p.date == old.startedAt)
        #expect(p.setReps == [12, 12, 12])
        #expect(p.plannedSetCount == nil)
        #expect(!p.hasInconsistentPlannedSets)
        #expect(p.isComplete(expectedSets: 3))
        // Legacy rule then applies unchanged.
        #expect(suggest(p)?.kind == .increaseWeight)
        #expect(suggest(p)?.suggestedWeightKg == 62.5)
    }

    // MARK: reason

    private func prev(_ reps: [Int], weight: Double? = 60, planned: Int) -> PreviousPerformance {
        PreviousPerformance(date: .now, sets: reps.map { PreviousSetPerformance(reps: $0, weightKg: weight) }, plannedSetCount: planned)
    }

    @Test func d_fewerSetsWithAMissNamesItWeighted() throws {
        let s = try #require(suggest(prev([10, 10, 10, 8], planned: 4)))
        #expect(s.kind == .holdWeight)
        #expect(s.suggestedWeightKg == 60)
        let reason = try #require(ProgressionPresentation.reasonText(s))
        #expect(reason.contains("未達"))
        #expect(reason.contains("重量を維持"))
        #expect(reason == "前回は4セット中に未達あり。今回は3セットのため重量を維持")
    }

    @Test func e_fewerSetsWithAMissNamesItRepsOnly() throws {
        let s = try #require(suggest(prev([10, 10, 10, 8], weight: nil, planned: 4)))
        #expect(s.kind == .holdReps)
        #expect(s.suggestedReps == 10)
        let reason = try #require(ProgressionPresentation.reasonText(s))
        #expect(reason.contains("未達"))
        #expect(reason.contains("回数を維持"))
    }

    @Test func f_fewerSetsAllAchievedSaysSo() throws {
        for w in [Double?(60), nil] {
            let s = try #require(suggest(prev([10, 10, 10, 10], weight: w, planned: 4)))
            #expect(s.isProgression)
            let reason = try #require(ProgressionPresentation.reasonText(s))
            #expect(reason.contains("すべて達成"))
            #expect(!reason.contains("未達"))
        }
    }

    @Test func g_moreSetsReasonUnchanged() {
        #expect(suggest(prev([10, 10, 10], planned: 3), expected: 4).flatMap(ProgressionPresentation.reasonText) == "前回は3セット、今回は4セットのため重量を維持")
        #expect(suggest(prev([10, 10, 8], weight: nil, planned: 3), expected: 4).flatMap(ProgressionPresentation.reasonText) == "前回は3セット、今回は4セットのため回数を維持")
    }

    @Test func ceilingHoldAfterFewerSetsNeverClaimsAMiss() throws {
        let s = try #require(suggest(prev([10, 10, 10, 10], weight: 999, planned: 4)))
        #expect(s.kind == .holdWeight)
        #expect(s.suggestedWeightKg == 999)
        #expect(ProgressionPresentation.reasonText(s) == "前回は4セット、今回は3セット")
    }

    @Test func legacyAndPartialStillShowNoSetCountReason() {
        let legacy = PreviousPerformance(date: .now, setReps: [10, 10, 10, 8], setWeightsKg: [60, 60, 60, 60])
        #expect(suggest(legacy).flatMap(ProgressionPresentation.reasonText) == nil)
        #expect(suggest(prev([10, 8], planned: 4)).flatMap(ProgressionPresentation.reasonText) == nil)
    }
}

// MARK: - Historical exercise identity (V14 snapshot)

/// Past records resolve their exercise from the V14 snapshot on their results,
/// never from the step's current exercise. States: A = id snapshot,
/// B = title-only snapshot, C = legacy nil/nil (live-step fallback), plus
/// inconsistent snapshots within one record (never counted).
@MainActor
struct HistoricalExerciseIdentityTests {

    private static let bench = ("bench_press", "ベンチプレス")
    private static let chest = ("machine_chest_press", "チェストプレス")

    private func step(_ exerciseId: String?, title: String, order: Int = 0) -> Step {
        Step(routineId: UUID(), order: order, title: title, sets: 3, repsTarget: 10, restSeconds: 60, exerciseId: exerciseId)
    }

    private func session(daysAgo: Int, status: SessionStatus = .completed) -> Session {
        Session(routineId: UUID(), dayDate: .now, startedAt: Date().addingTimeInterval(TimeInterval(-daysAgo * 86_400)), status: status)
    }

    /// `count` done sets of 10 reps at 60 kg, planned for `count`.
    private func sets(_ session: Session, _ step: Step, count: Int = 3, id: String?, title: String?, reps: Int = 10) -> [StepResult] {
        (0..<count).map {
            StepResult(sessionId: session.id, stepId: step.id, setIndex: $0, done: true, actualReps: reps, weightKg: 60,
                       plannedSetsAtExecution: count, exerciseIdAtExecution: id, exerciseTitleAtExecution: title)
        }
    }

    private func latest(_ exerciseId: String, steps: [Step], sessions: [Session], results: [StepResult]) -> PreviousPerformance? {
        PreviousPerformanceQuery.latest(exerciseId: exerciseId, excludingSessionId: nil, expectedSets: 3,
                                        steps: steps, sessions: sessions, results: results)
    }

    // MARK: Resolver

    @Test
    func resolverDistinguishesTheFourStates() {
        let live = step("machine_chest_press", title: "チェストプレス")
        let s = session(daysAgo: 1)
        let a = HistoricalExerciseIdentity.resolve(results: sets(s, live, id: "bench_press", title: "ベンチプレス"), step: live)
        #expect(a == HistoricalExerciseIdentity(exerciseId: "bench_press", title: "ベンチプレス", source: .snapshot))
        let b = HistoricalExerciseIdentity.resolve(results: sets(s, live, id: nil, title: "ダンベルプレス"), step: live)
        #expect(b == HistoricalExerciseIdentity(exerciseId: nil, title: "ダンベルプレス", source: .snapshot))
        let c = HistoricalExerciseIdentity.resolve(results: sets(s, live, id: nil, title: nil), step: live)
        #expect(c == HistoricalExerciseIdentity(exerciseId: "machine_chest_press", title: "チェストプレス", source: .legacyFallback))
        let cOrphan = HistoricalExerciseIdentity.resolve(results: sets(s, live, id: nil, title: nil), step: nil)
        #expect(cOrphan == HistoricalExerciseIdentity(exerciseId: nil, title: nil, source: .legacyFallback))
        let mixed = sets(s, live, count: 1, id: "bench_press", title: "ベンチプレス")
            + [StepResult(sessionId: s.id, stepId: live.id, setIndex: 1, done: true, actualReps: 10,
                          exerciseIdAtExecution: "machine_chest_press", exerciseTitleAtExecution: "チェストプレス")]
        #expect(HistoricalExerciseIdentity.resolve(results: mixed, step: live)
                == HistoricalExerciseIdentity(exerciseId: nil, title: nil, source: .inconsistent))
        let halfLegacy = sets(s, live, count: 1, id: "bench_press", title: "ベンチプレス")
            + [StepResult(sessionId: s.id, stepId: live.id, setIndex: 1, done: false)]
        #expect(HistoricalExerciseIdentity.resolve(results: halfLegacy, step: live).source == .inconsistent)
    }

    // MARK: Original bug: a replaced step keeps its old history

    @Test
    func aReplacedStepKeepsItsHistoryOnTheOriginalExercise() {
        let s = step("bench_press", title: "ベンチプレス")
        let past = session(daysAgo: 2)
        let results = sets(past, s, id: "bench_press", title: "ベンチプレス")
        // The routine step is replaced after the session.
        s.exerciseId = "machine_chest_press"
        s.title = "チェストプレス"

        let bench = latest("bench_press", steps: [s], sessions: [past], results: results)
        #expect(bench?.setReps == [10, 10, 10])
        #expect(bench?.sets.map(\.weightKg) == [60, 60, 60])
        #expect(latest("machine_chest_press", steps: [s], sessions: [past], results: results) == nil)

        let insights = WorkoutProgressQuery.exerciseInsights(steps: [s], sessions: [past], results: results)
        #expect(insights.map(\.exerciseId) == ["bench_press"])
        #expect(insights.map(\.exerciseName) == ["ベンチプレス"])

        let groups = SessionHistoryPresentation.groupedResults(results: results, steps: [s])
        #expect(groups.map(\.title) == ["ベンチプレス"])
        #expect(groups.map(\.isOrphaned) == [false])
    }

    // MARK: Title-only snapshot (B)

    @Test
    func aTitleOnlySnapshotIsNeverMatchedToTheLiveStepsExercise() {
        let s = step("machine_chest_press", title: "チェストプレス")
        let past = session(daysAgo: 2)
        let results = sets(past, s, id: nil, title: "ダンベルプレス")
        #expect(latest("machine_chest_press", steps: [s], sessions: [past], results: results) == nil)
        #expect(WorkoutProgressQuery.exerciseInsights(steps: [s], sessions: [past], results: results).isEmpty)
        #expect(SessionHistoryPresentation.groupedResults(results: results, steps: [s]).map(\.title) == ["ダンベルプレス"])
    }

    // MARK: Legacy (C)

    @Test
    func legacyRecordsStillFallBackToTheLiveStep() {
        let s = step("bench_press", title: "ベンチプレス")
        let past = session(daysAgo: 2)
        let results = sets(past, s, id: nil, title: nil)
        #expect(latest("bench_press", steps: [s], sessions: [past], results: results)?.setReps == [10, 10, 10])
        let insights = WorkoutProgressQuery.exerciseInsights(steps: [s], sessions: [past], results: results)
        #expect(insights.map(\.exerciseId) == ["bench_press"])
        #expect(insights.map(\.exerciseName) == ["ベンチプレス"])
        #expect(SessionHistoryPresentation.groupedResults(results: results, steps: [s]).map(\.title) == ["ベンチプレス"])
        // A legacy record whose step is gone stays visible, as before.
        let orphan = SessionHistoryPresentation.groupedResults(results: results, steps: [])
        #expect(orphan.map(\.title) == [SessionHistoryPresentation.orphanedTitle])
        #expect(orphan.map(\.isOrphaned) == [true])
    }

    @Test
    func aSnapshotNamesAnOrphanedRecord() {
        let s = step("bench_press", title: "ベンチプレス")
        let results = sets(session(daysAgo: 2), s, id: "bench_press", title: "ベンチプレス")
        let groups = SessionHistoryPresentation.groupedResults(results: results, steps: [])
        #expect(groups.map(\.title) == ["ベンチプレス"])
        #expect(groups.map(\.isOrphaned) == [true])
    }

    // MARK: Legacy vs snapshot ranking

    @Test
    func aNewerSnapshotOutranksAnOlderLegacyRecord() {
        let s = step("bench_press", title: "ベンチプレス")
        let old = session(daysAgo: 7), new = session(daysAgo: 1)
        let results = sets(old, s, id: nil, title: nil, reps: 8) + sets(new, s, id: "bench_press", title: "ベンチプレス", reps: 10)
        #expect(latest("bench_press", steps: [s], sessions: [old, new], results: results)?.setReps == [10, 10, 10])
    }

    @Test
    func aNewerSnapshotOfAnotherExerciseLeavesTheLegacyRecord() {
        // Legacy bench (step was bench then), later run as chest press; the
        // step is bench again now, so the legacy record reads as bench.
        let s = step("bench_press", title: "ベンチプレス")
        let old = session(daysAgo: 7), new = session(daysAgo: 1)
        let results = sets(old, s, id: nil, title: nil, reps: 8) + sets(new, s, id: "machine_chest_press", title: "チェストプレス", reps: 12)
        #expect(latest("bench_press", steps: [s], sessions: [old, new], results: results)?.setReps == [8, 8, 8])
        #expect(latest("machine_chest_press", steps: [s], sessions: [old, new], results: results)?.setReps == [12, 12, 12])
    }

    @Test
    func aNewerTitleOnlySnapshotIsNotGuessedAsTheLiveExercise() {
        let s = step("bench_press", title: "ベンチプレス")
        let old = session(daysAgo: 7), new = session(daysAgo: 1)
        let results = sets(old, s, id: "bench_press", title: "ベンチプレス", reps: 8) + sets(new, s, id: nil, title: "ダンベルプレス", reps: 12)
        #expect(latest("bench_press", steps: [s], sessions: [old, new], results: results)?.setReps == [8, 8, 8])
        let insights = WorkoutProgressQuery.exerciseInsights(steps: [s], sessions: [old, new], results: results)
        #expect(insights.map(\.exerciseId) == ["bench_press"])
        #expect(insights.first?.latestReps == [8, 8, 8])
    }

    // MARK: Inconsistent snapshots

    @Test
    func anInconsistentRecordIsNeverCountedForEitherExercise() {
        let s = step("bench_press", title: "ベンチプレス")
        let past = session(daysAgo: 2)
        let results = [
            StepResult(sessionId: past.id, stepId: s.id, setIndex: 0, done: true, actualReps: 10, weightKg: 60,
                       exerciseIdAtExecution: "bench_press", exerciseTitleAtExecution: "ベンチプレス"),
            StepResult(sessionId: past.id, stepId: s.id, setIndex: 1, done: true, actualReps: 10, weightKg: 60,
                       exerciseIdAtExecution: "machine_chest_press", exerciseTitleAtExecution: "チェストプレス"),
        ]
        #expect(latest("bench_press", steps: [s], sessions: [past], results: results) == nil)
        #expect(latest("machine_chest_press", steps: [s], sessions: [past], results: results) == nil)
        #expect(WorkoutProgressQuery.exerciseInsights(steps: [s], sessions: [past], results: results).isEmpty)
        // History still shows the sets, but never under the step's current
        // title — the step may be another exercise by now.
        let groups = SessionHistoryPresentation.groupedResults(results: results, steps: [s])
        #expect(groups.map(\.title) == [SessionHistoryPresentation.unidentifiableTitle])
        #expect(groups.first?.results.count == 2)
    }

    @Test
    func aSkippedSetWithAnotherSnapshotMakesTheRecordInconsistent() {
        let s = step("bench_press", title: "ベンチプレス")
        let past = session(daysAgo: 2)
        let results = sets(past, s, count: 2, id: "bench_press", title: "ベンチプレス")
            + [StepResult(sessionId: past.id, stepId: s.id, setIndex: 2, done: false,
                          exerciseIdAtExecution: "machine_chest_press", exerciseTitleAtExecution: "チェストプレス")]
        #expect(latest("bench_press", steps: [s], sessions: [past], results: results) == nil)
    }

    // MARK: Duplicated steps / scope

    @Test
    func duplicatedStepsStaySeparateRecords() {
        let first = step("bench_press", title: "ベンチプレス", order: 0)
        let second = step("bench_press", title: "ベンチプレス", order: 1)
        let past = session(daysAgo: 2)
        let results = sets(past, first, count: 3, id: "bench_press", title: "ベンチプレス", reps: 10)
            + sets(past, second, count: 2, id: "bench_press", title: "ベンチプレス", reps: 6)
        let perf = PreviousPerformanceQuery.latest(exerciseId: "bench_press", excludingSessionId: nil, expectedSets: 2,
                                                   currentStepOrder: 1, steps: [first, second], sessions: [past], results: results)
        #expect(perf?.setReps == [6, 6])
        let groups = SessionHistoryPresentation.groupedResults(results: results, steps: [first, second])
        #expect(groups.map(\.results.count) == [3, 2])
    }

    @Test
    func resultsOfSessionsOutsideTheScopeAreNeverMatched() {
        // The caller passes only in-scope sessions; a snapshot never widens it.
        let s = step("bench_press", title: "ベンチプレス")
        let mine = session(daysAgo: 5), other = session(daysAgo: 1)
        let results = sets(mine, s, id: "bench_press", title: "ベンチプレス", reps: 8)
            + sets(other, s, id: "bench_press", title: "ベンチプレス", reps: 12)
        #expect(latest("bench_press", steps: [s], sessions: [mine], results: results)?.setReps == [8, 8, 8])
        #expect(WorkoutProgressQuery.exerciseInsights(steps: [s], sessions: [mine], results: results).first?.latestReps == [8, 8, 8])
    }

    @Test
    func progressNamesAnExerciseAsMostRecentlyPerformed() {
        let a = step("bench_press", title: "ベンチ（旧名）")
        let old = session(daysAgo: 7), new = session(daysAgo: 1)
        let results = sets(old, a, id: "bench_press", title: "ベンチ（旧名）") + sets(new, a, id: "bench_press", title: "ベンチプレス")
        a.title = "全く別の名前"
        #expect(WorkoutProgressQuery.exerciseInsights(steps: [a], sessions: [old, new], results: results).map(\.exerciseName) == ["ベンチプレス"])
    }
}

// MARK: - Reps in reserve (RIR PR-C)

@MainActor
struct PreviousPerformanceRIRTests {
    private func step(_ exerciseId: String) -> Step {
        Step(routineId: UUID(), order: 0, title: "x", sets: 3, repsTarget: 10, restSeconds: 60, exerciseId: exerciseId)
    }

    private func session(daysAgo: Int) -> Session {
        Session(routineId: UUID(), dayDate: .now, startedAt: Date().addingTimeInterval(TimeInterval(-daysAgo * 86_400)), status: .completed)
    }

    private func result(_ session: Session, _ step: Step, set: Int, reps: Int? = 10, weight: Double? = 80,
                        seconds: Int? = nil, rir: Int?) -> StepResult {
        StepResult(sessionId: session.id, stepId: step.id, setIndex: set, done: true, actualReps: reps, weightKg: weight,
                   exerciseIdAtExecution: step.exerciseId, actualDurationSeconds: seconds, repsInReserve: rir)
    }

    private func latest(_ step: Step, _ sessions: [Session], _ results: [StepResult]) -> PreviousPerformance? {
        PreviousPerformanceQuery.latest(exerciseId: step.exerciseId ?? "", excludingSessionId: nil, expectedSets: 3,
                                        steps: [step], sessions: sessions, results: results)
    }

    @Test func anRIRTheAppCannotRecordReadsAsNoneNotClamped() throws {
        // A synced record keeps what the server sent (#256); 5 is not "4+".
        let bench = step("bench_press"), last = session(daysAgo: 2)
        let previous = try #require(latest(bench, [last], [
            result(last, bench, set: 0, rir: 5), result(last, bench, set: 1, rir: -1), result(last, bench, set: 2, rir: 2),
        ]))
        #expect(previous.sets.map(\.repsInReserve) == [nil, nil, 2])
        #expect(ProgressionPresentation.previousRIRText(previous) == "RIR – / – / 2")
    }

    @Test func eachSetCarriesItsOwnRIR() throws {
        let bench = step("bench_press"), last = session(daysAgo: 2)
        let previous = try #require(latest(bench, [last], [
            result(last, bench, set: 0, rir: 2), result(last, bench, set: 1, rir: 4), result(last, bench, set: 2, rir: nil),
        ]))
        #expect(previous.sets.map(\.repsInReserve) == [2, 4, nil])
        #expect(ProgressionPresentation.previousText(previous) == "80\u{00A0}kg × 10 / 10 / 10 回")   // unchanged
        #expect(ProgressionPresentation.previousRIRText(previous) == "RIR 2 / 4+ / –")
        #expect(ProgressionPresentation.previousRIRAccessibilityText(previous) == "RIR 2、4以上、未入力")
    }

    @Test func asingleSetReadsPlainly() throws {
        let bench = step("bench_press"), last = session(daysAgo: 2)
        let two = try #require(latest(bench, [last], [result(last, bench, set: 0, rir: 2)]))
        #expect(ProgressionPresentation.previousRIRText(two) == "RIR 2")
        let four = try #require(latest(bench, [last], [result(last, bench, set: 0, rir: 4)]))
        #expect(ProgressionPresentation.previousRIRText(four) == "RIR 4+")
        #expect(ProgressionPresentation.previousRIRAccessibilityText(four) == "RIR 4以上")
    }

    @Test func noRIRLeavesThePreviousLineAsBefore() throws {
        let bench = step("bench_press"), last = session(daysAgo: 2)
        let previous = try #require(latest(bench, [last], [result(last, bench, set: 0, rir: nil)]))
        #expect(ProgressionPresentation.previousRIRText(previous) == nil)
        #expect(ProgressionPresentation.previousRIRAccessibilityText(previous) == nil)
        #expect(ProgressionPresentation.previousText(previous) == "80\u{00A0}kg × 10 回")
    }

    @Test func anOlderSessionsRIRIsNeverBorrowed() throws {
        let bench = step("bench_press"), older = session(daysAgo: 9), newer = session(daysAgo: 2)
        let results = (0..<3).map { result(older, bench, set: $0, rir: 2) }
            + (0..<3).map { result(newer, bench, set: $0, weight: 82.5, rir: nil) }
        let previous = try #require(latest(bench, [older, newer], results))
        #expect(previous.uniformWeightKg == 82.5)                        // the newest record, as before
        #expect(previous.sets.allSatisfy { $0.repsInReserve == nil })
        #expect(ProgressionPresentation.previousRIRText(previous) == nil)
    }

    @Test func rirNeverChangesWhichRecordIsChosen() throws {
        let bench = step("bench_press"), older = session(daysAgo: 9), newer = session(daysAgo: 2)
        let results = (0..<3).map { result(older, bench, set: $0, rir: 2) }
            + (0..<3).map { result(newer, bench, set: $0, weight: 82.5, rir: $0 == 0 ? 1 : nil) }
        let withRIR = try #require(latest(bench, [older, newer], results))
        let withoutRIR = try #require(latest(bench, [older, newer], results.map {
            StepResult(sessionId: $0.sessionId, stepId: $0.stepId, setIndex: $0.setIndex, done: true, actualReps: $0.actualReps,
                       weightKg: $0.weightKg, exerciseIdAtExecution: $0.exerciseIdAtExecution)
        }))
        #expect(withRIR.date == withoutRIR.date && withRIR.setReps == withoutRIR.setReps && withRIR.setWeightsKg == withoutRIR.setWeightsKg)
        #expect(ProgressionPresentation.previousRIRText(withRIR) == "RIR 1 / – / –")
    }

    @Test func rirDoesNotChangeTheProgression() throws {
        let bench = step("bench_press"), last = session(daysAgo: 2)
        let sets = (0..<3).map { result(last, bench, set: $0, rir: 0) }
        let previous = try #require(latest(bench, [last], sets))
        let suggestion = ProgressionRule.suggest(previous: previous, baselineReps: 10, expectedSets: 3,
                                                 allowsRepProgression: true, allowsWeightProgression: true)
        #expect(suggestion?.kind == .increaseWeight && suggestion?.suggestedWeightKg == 82.5)
    }

    @Test func aReRecordedOrClearedSetShowsWhatIsStoredNow() throws {
        let bench = step("bench_press"), last = session(daysAgo: 2)
        let reRecorded = try #require(latest(bench, [last], [result(last, bench, set: 0, reps: 8, weight: 82.5, rir: 2)]))
        #expect(ProgressionPresentation.previousText(reRecorded) == "82.5\u{00A0}kg × 8 回")
        #expect(ProgressionPresentation.previousRIRText(reRecorded) == "RIR 2")
        let cleared = try #require(latest(bench, [last], [result(last, bench, set: 0, reps: 8, weight: 82.5, rir: nil)]))
        #expect(ProgressionPresentation.previousRIRText(cleared) == nil)
    }

    @Test func timedPreviousStaysDurationOnly() throws {
        let treadmill = step("treadmill_warmup"), last = session(daysAgo: 2)
        let results = [result(last, treadmill, set: 0, reps: nil, weight: nil, seconds: 600, rir: 2)]
        #expect(latest(treadmill, [last], results) == nil)               // no rep line, so no RIR line
        let timed = PreviousPerformanceQuery.lastTimedPerformance(exerciseId: "treadmill_warmup", excludingSessionId: nil,
                                                                 steps: [treadmill], sessions: [last], results: results)
        #expect(timed.map(ProgressionPresentation.previousText) == "10分")
    }

    @Test func bodyweightAndAssistedPreviousShowTheirRIR() throws {
        let pullUp = step("pull_up"), assisted = step("assisted_pull_up"), last = session(daysAgo: 2)
        let bodyweight = try #require(latest(pullUp, [last], [result(last, pullUp, set: 0, weight: nil, rir: 1)]))
        #expect(ProgressionPresentation.previousRIRText(bodyweight) == "RIR 1")
        let assist = try #require(latest(assisted, [last], [result(last, assisted, set: 0, weight: 20, rir: 3)]))
        #expect(ProgressionPresentation.previousRIRText(assist) == "RIR 3")
    }
}

// MARK: - Warm-up sets are not working performance (PR-B)

/// Warm-ups (`StepResult.setType == .warmup`) stay real sets — History and the
/// completion summary count them — but Previous, Progress and progression read
/// working sets only. Each case is also checked against what the same data
/// without warm-ups yields, so working-only history keeps its old result.
@MainActor
struct WarmupPerformanceTests {

    private let warm = WorkoutSetType.warmup.storedRawValue

    private func step(_ exerciseId: String? = "bench_press", order: Int = 0, sets: Int = 3) -> Step {
        Step(id: UUID(), routineId: UUID(), order: order, title: "x", sets: sets, repsTarget: 10, restSeconds: 60, exerciseId: exerciseId)
    }

    private func session(daysAgo: Int, status: SessionStatus = .completed, owner: UUID? = nil) -> Session {
        Session(id: UUID(), routineId: UUID(), dayDate: .now,
                startedAt: Date(timeIntervalSince1970: 1_000_000_000 - TimeInterval(daysAgo * 86_400)),
                status: status, ownerAccountID: owner)
    }

    private func r(
        _ s: Session, _ st: Step, _ set: Int, reps: Int?, kg: Double? = nil, done: Bool = true,
        type: String? = nil, planned: Int? = nil, rir: Int? = nil, seconds: Int? = nil
    ) -> StepResult {
        StepResult(sessionId: s.id, stepId: st.id, setIndex: set, done: done, actualReps: reps,
                   ownerAccountID: s.ownerAccountID, weightKg: kg, plannedSetsAtExecution: planned,
                   actualDurationSeconds: seconds, repsInReserve: rir, setTypeRaw: type)
    }

    private func previous(
        _ steps: [Step], _ sessions: [Session], _ results: [StepResult],
        expectedSets: Int = 3, exerciseId: String = "bench_press"
    ) -> PreviousPerformance? {
        PreviousPerformanceQuery.latest(exerciseId: exerciseId, excludingSessionId: nil, expectedSets: expectedSets,
                                        steps: steps, sessions: sessions, results: results)
    }

    private func suggest(_ p: PreviousPerformance?, expectedSets: Int = 3) -> ProgressionSuggestion? {
        ProgressionRule.suggest(previous: p, baselineReps: 10, expectedSets: expectedSets,
                                allowsRepProgression: true, allowsWeightProgression: true)
    }

    /// The same results with every warm-up removed.
    private func withoutWarmups(_ results: [StepResult]) -> [StepResult] {
        results.filter { $0.setType == .working }
    }

    // MARK: PreviousPerformance

    @Test func legacyNilAndExplicitWorkingAndUnknownRawReadTheSame() {
        let bench = step()
        let s = session(daysAgo: 1)
        for raw in [nil, "working", "drop_set_from_the_future"] as [String?] {
            let results = (0..<3).map { r(s, bench, $0, reps: 10, kg: 80, type: raw, planned: 3) }
            let p = previous([bench], [s], results)
            #expect(p?.setReps == [10, 10, 10])
            #expect(p?.plannedSetCount == 3)
            #expect(suggest(p)?.kind == .increaseWeight)
            #expect(suggest(p)?.suggestedWeightKg == 82.5)
        }
        // Reading never rewrites the stored raw value.
        let unknown = r(s, bench, 0, reps: 10, type: "drop_set_from_the_future")
        _ = previous([bench], [s], [unknown])
        #expect(unknown.setTypeRaw == "drop_set_from_the_future")
    }

    @Test func aMixedSessionShowsOnlyItsWorkingSetsInOrder() {
        let bench = step()
        let s = session(daysAgo: 1)
        let results = [
            r(s, bench, 0, reps: 15, kg: 20, type: warm, planned: 4),
            r(s, bench, 1, reps: 10, kg: 40, type: warm, planned: 4),
            r(s, bench, 2, reps: 10, kg: 80, planned: 4),
            r(s, bench, 3, reps: 8, kg: 80, planned: 4),
        ]
        let p = previous([bench], [s], results, expectedSets: 2)
        #expect(p?.setReps == [10, 8])
        #expect(p?.setWeightsKg == [80, 80])
        #expect(p?.uniformWeightKg == 80)
        #expect(p?.plannedSetCount == 2)
        #expect(p.map(ProgressionPresentation.previousText) == "80\u{00A0}kg × 10 / 8 回")
    }

    @Test func aWarmupOnlyLatestSessionDoesNotHideTheWorkingOne() {
        let bench = step()
        let a = session(daysAgo: 1), b = session(daysAgo: 3), c = session(daysAgo: 5)
        let results = [
            r(a, bench, 0, reps: 10, kg: 40, type: warm, planned: 1),
            r(b, bench, 0, reps: 10, kg: 80, planned: 1, rir: 2),
            r(c, bench, 0, reps: 10, kg: 77.5, planned: 1),
        ]
        let p = previous([bench], [a, b, c], results, expectedSets: 1)
        #expect(p?.date == b.startedAt)
        #expect(p?.setWeightsKg == [80])
        #expect(p?.sets.first?.repsInReserve == 2)
    }

    @Test func allWarmupHistoryHasNoWorkingPrevious() {
        let bench = step(), other = step("squat")
        let s = session(daysAgo: 1)
        let results = [
            r(s, bench, 0, reps: 10, kg: 40, type: warm, planned: 2),
            r(s, bench, 1, reps: 10, kg: 60, type: warm, planned: 2),
            r(s, other, 0, reps: 10, kg: 100, planned: 1),
        ]
        let p = previous([bench, other], [s], results)
        #expect(p == nil)
        #expect(suggest(p) == nil)
    }

    /// Unchanged rule: a record with no done working set is not "last time".
    /// It was already so for a skip-only working record; a done warm-up next
    /// to the skips does not make it one.
    @Test func aSkippedOnlyWorkingSessionIsNotLastTimeJustAsBefore() {
        let bench = step()
        let a = session(daysAgo: 1), b = session(daysAgo: 3)
        let older = [r(b, bench, 0, reps: 10, kg: 80, planned: 1)]
        let withWarmup = [
            r(a, bench, 0, reps: 10, kg: 40, type: warm, planned: 2),
            r(a, bench, 1, reps: nil, done: false, planned: 2),
        ] + older
        let skipOnly = [r(a, bench, 0, reps: nil, done: false, planned: 1)] + older
        #expect(previous([bench], [a, b], withWarmup, expectedSets: 1)?.date == b.startedAt)
        #expect(previous([bench], [a, b], skipOnly, expectedSets: 1)?.date == b.startedAt)
    }

    @Test func completedAndAbandonedCountInProgressDoesNot() {
        let bench = step()
        let live = session(daysAgo: 0, status: .inProgress)
        let abandoned = session(daysAgo: 2, status: .abandoned)
        let completed = session(daysAgo: 4)
        let results = [
            r(live, bench, 0, reps: 12, kg: 90, planned: 1),
            r(abandoned, bench, 0, reps: 15, kg: 20, type: warm, planned: 2),
            r(abandoned, bench, 1, reps: 9, kg: 85, planned: 2),
            r(completed, bench, 0, reps: 10, kg: 80, planned: 1),
        ]
        let p = previous([bench], [live, abandoned, completed], results, expectedSets: 1)
        #expect(p?.date == abandoned.startedAt)
        #expect(p?.setWeightsKg == [85])
        #expect(p?.plannedSetCount == 1)
    }

    @Test func aWarmupOnlyDuplicateStepDoesNotTakeTheRecord() {
        let a = step(order: 0), b = step(order: 1), c = step(order: 2)
        let s = session(daysAgo: 1)
        let results = [
            r(s, a, 0, reps: 15, kg: 40, type: warm, planned: 1),
            r(s, b, 0, reps: 10, kg: 80, planned: 1),
            r(s, c, 0, reps: 8, kg: 80, planned: 1),
        ]
        let p = previous([a, b, c], [s], results, expectedSets: 1)
        #expect(p?.setReps == [10]) // step B, one record — never B and C merged
        // Working-only duplicates keep the old pick (lowest order).
        let p2 = previous([a, b, c], [s], withoutWarmups(results) + [r(s, a, 0, reps: 12, kg: 70, planned: 1)], expectedSets: 1)
        #expect(p2?.setReps == [12])
    }

    @Test func rirStaysAlignedWithItsOwnSet() {
        let bench = step()
        let s = session(daysAgo: 1), older = session(daysAgo: 3)
        let results = [
            r(s, bench, 0, reps: 15, kg: 20, type: warm, planned: 4, rir: 4),
            r(s, bench, 1, reps: 10, kg: 80, planned: 4, rir: 2),
            r(s, bench, 2, reps: 10, kg: 80, planned: 4),
            r(s, bench, 3, reps: 9, kg: 80, planned: 4, rir: 1),
            r(older, bench, 0, reps: 10, kg: 80, planned: 3, rir: 3),
        ]
        let p = previous([bench], [s, older], results)
        #expect(p?.sets.map(\.repsInReserve) == [2, nil, 1])
        #expect(p.flatMap(ProgressionPresentation.previousRIRText) == "RIR 2 / – / 1")
    }

    @Test func ownerScopeStillDecidesWhoseHistoryIsRead() {
        let accountA = UUID(), accountB = UUID()
        let bench = step()
        let a = session(daysAgo: 3, owner: accountA)
        let b = session(daysAgo: 1, owner: accountB)
        let g = session(daysAgo: 2)
        let results = [
            r(a, bench, 0, reps: 10, kg: 80, planned: 1),
            r(b, bench, 0, reps: 10, kg: 100, planned: 1),
            r(g, bench, 0, reps: 10, kg: 60, planned: 2),
            r(g, bench, 1, reps: 10, kg: 30, type: warm, planned: 2),
        ]
        func scoped(_ scope: WorkoutDataScope) -> PreviousPerformance? {
            previous([bench], scope.visible([a, b, g]), scope.visible(results), expectedSets: 1)
        }
        #expect(scoped(.account(accountA))?.setWeightsKg == [80])
        #expect(scoped(.account(accountB))?.setWeightsKg == [100])
        #expect(scoped(.guest)?.setWeightsKg == [60])
        #expect(scoped(.undetermined) == nil)
    }

    // MARK: Progress (reps)

    private func insights(_ steps: [Step], _ sessions: [Session], _ results: [StepResult]) -> [ExerciseProgressInsight] {
        WorkoutProgressQuery.exerciseInsights(steps: steps, sessions: sessions, results: results)
    }

    @Test func progressSumsWorkingRepsOnly() {
        let bench = step()
        let a = session(daysAgo: 1), b = session(daysAgo: 3)
        let results = [
            r(a, bench, 0, reps: 15, kg: 20, type: warm),
            r(a, bench, 1, reps: 10, kg: 80),
            r(a, bench, 2, reps: 8, kg: 80),
            r(b, bench, 0, reps: 10, kg: 80),
            r(b, bench, 1, reps: 10, kg: 80),
        ]
        let insight = insights([bench], [a, b], results).first
        #expect(insight?.latestReps == [10, 8])
        #expect(insight?.latestReps.reduce(0, +) == 18)
        #expect(insight?.previousReps == [10, 10])
        #expect(insight?.previousReps?.reduce(0, +) == 20)
        #expect(insight?.personalBestReps == 10) // not the warm-up's 15
    }

    @Test func aWarmupOnlyLatestSessionIsNotLatestInProgress() {
        let bench = step()
        let a = session(daysAgo: 1), b = session(daysAgo: 3), c = session(daysAgo: 5)
        let results = [
            r(a, bench, 0, reps: 20, kg: 20, type: warm),
            r(b, bench, 0, reps: 10, kg: 80),
            r(c, bench, 0, reps: 9, kg: 77.5),
        ]
        let insight = insights([bench], [a, b, c], results).first
        #expect(insight?.latestReps == [10])
        #expect(insight?.previousReps == [9])
        #expect(insight?.personalBestReps == 10)
        #expect(insight == insights([bench], [a, b, c], withoutWarmups(results)).first)
    }

    @Test func anAllWarmupExerciseHasNoProgress() {
        let bench = step()
        let s = session(daysAgo: 1)
        #expect(insights([bench], [s], [r(s, bench, 0, reps: 10, kg: 40, type: warm)]).isEmpty)
    }

    @Test func skippedSetsAndAbandonedSessionsStayOut() {
        let bench = step()
        let done = session(daysAgo: 3), abandoned = session(daysAgo: 1, status: .abandoned)
        let results = [
            r(done, bench, 0, reps: 10, kg: 80),
            r(done, bench, 1, reps: nil, done: false),
            r(done, bench, 2, reps: nil, done: false, type: warm),
            r(abandoned, bench, 0, reps: 12, kg: 80),
        ]
        let insight = insights([bench], [done, abandoned], results).first
        #expect(insight?.latestReps == [10])
        #expect(insight?.previousReps == nil)
    }

    @Test func duplicateStepsAddOnlyTheirWorkingSets() {
        let a = step(order: 0), b = step(order: 1)
        let s = session(daysAgo: 1)
        let results = [
            r(s, a, 0, reps: 15, kg: 40, type: warm),
            r(s, b, 0, reps: 10, kg: 80),
            r(s, b, 1, reps: 8, kg: 80),
        ]
        let insight = insights([a, b], [s], results).first
        #expect(insight?.latestReps == [10, 8])
        #expect(insight == insights([a, b], [s], withoutWarmups(results)).first)
    }

    @Test func bodyweightAndAssistedExcludeOnlyWarmups() {
        for id in ["pull_up_bar", "assisted_pull_up"] {
            let st = step(id)
            let s = session(daysAgo: 1)
            let results = [
                r(s, st, 0, reps: 12, kg: 20, type: warm),
                r(s, st, 1, reps: 8, kg: 20),
                r(s, st, 2, reps: 7, kg: 20),
            ]
            let insight = insights([st], [s], results).first
            #expect(insight?.latestReps == [8, 7])
            #expect(insight?.personalBestReps == 8)
            let p = previous([st], [s], results, exerciseId: id)
            #expect(p?.setReps == [8, 7])
            #expect(p?.setWeightsKg == [20, 20])
        }
    }

    @Test func timedProgressIsUntouchedEvenByAStrayWarmupRaw() {
        let tread = step("treadmill_warmup")
        let a = session(daysAgo: 1), b = session(daysAgo: 3)
        let a1 = r(a, tread, 0, reps: nil, seconds: 600)
        let a2 = r(a, tread, 1, reps: nil, seconds: 300)
        let b1 = r(b, tread, 0, reps: nil, seconds: 1_200)
        let legacy = r(b, tread, 1, reps: nil) // done, no duration (pre-V15)
        let clean = WorkoutProgressQuery.durationInsights(steps: [tread], sessions: [a, b], results: [a1, a2, b1, legacy])
        a2.setTypeRaw = warm // impossible through the writer; must not change time
        let stray = WorkoutProgressQuery.durationInsights(steps: [tread], sessions: [a, b], results: [a1, a2, b1, legacy])
        #expect(clean == stray)
        #expect(stray.first?.latestSeconds == 900)
        #expect(stray.first?.previousSeconds == 1_200)
        #expect(stray.first?.bestSeconds == 1_200)
        let last = PreviousPerformanceQuery.lastTimedPerformance(exerciseId: "treadmill_warmup", excludingSessionId: nil,
                                                                 steps: [tread], sessions: [a, b], results: [a1, a2, b1, legacy])
        #expect(last?.totalSeconds == 900)
    }

    @Test func progressOwnerScope() {
        let accountA = UUID(), accountB = UUID()
        let bench = step()
        let a = session(daysAgo: 2, owner: accountA), b = session(daysAgo: 1, owner: accountB)
        let results = [
            r(a, bench, 0, reps: 10, kg: 80), r(a, bench, 1, reps: 15, kg: 20, type: warm),
            r(b, bench, 0, reps: 6, kg: 100),
        ]
        let scope = WorkoutDataScope.account(accountA)
        let insight = insights([bench], scope.visible([a, b]), scope.visible(results)).first
        #expect(insight?.latestReps == [10])
        #expect(insight?.previousReps == nil)
    }

    @Test func aSetTypeChangeChangesTheInsightSignature() {
        let bench = step()
        let s = session(daysAgo: 1)
        let set = r(s, bench, 0, reps: 10, kg: 80)
        let before = WorkoutProgressQuery.insightSignature(steps: [bench], results: [set])
        set.setTypeRaw = warm
        #expect(WorkoutProgressQuery.insightSignature(steps: [bench], results: [set]) != before)
    }

    // MARK: Progression

    @Test func workingOnlyLegacyProgressionIsUnchanged() {
        let bench = step()
        let s = session(daysAgo: 1)
        let snapshot = (0..<3).map { r(s, bench, $0, reps: 10, kg: 80, planned: 3) }
        #expect(suggest(previous([bench], [s], snapshot))?.suggestedWeightKg == 82.5)
        let preV13 = (0..<3).map { r(s, bench, $0, reps: 10, kg: 80) }
        let legacy = suggest(previous([bench], [s], preV13))
        #expect(legacy?.kind == .increaseWeight)
        #expect(legacy?.previousSetCount == nil)
    }

    @Test func warmupLoadsDoNotBreakTheWorkingWeight() {
        let bench = step()
        let s = session(daysAgo: 1)
        let warmups = [(20.0, 15), (40, 10), (60, 5)].enumerated().map { i, w in
            r(s, bench, i, reps: w.1, kg: w.0, type: warm, planned: 6)
        }
        let working = (3..<6).map { r(s, bench, $0, reps: 10, kg: 80, planned: 6) }
        let p = previous([bench], [s], warmups + working)
        #expect(p?.uniformWeightKg == 80)
        let mixed = suggest(p)
        #expect(mixed?.kind == .increaseWeight)
        #expect(mixed?.suggestedWeightKg == 82.5)
        #expect(mixed?.previousSetCount == nil)
        // Same as recording those three working sets alone.
        let alone = (0..<3).map { r(s, bench, $0, reps: 10, kg: 80, planned: 3) }
        #expect(mixed == suggest(previous([bench], [s], alone)))
    }

    @Test func unequalWorkingWeightsStillNeverIncreaseLoad() {
        let bench = step()
        let s = session(daysAgo: 1)
        let results = [
            r(s, bench, 0, reps: 10, kg: 40, type: warm, planned: 3),
            r(s, bench, 1, reps: 10, kg: 80, planned: 3),
            r(s, bench, 2, reps: 10, kg: 82.5, planned: 3),
        ]
        let p = previous([bench], [s], results, expectedSets: 2)
        #expect(p?.uniformWeightKg == nil)
        let suggestion = suggest(p, expectedSets: 2)
        #expect(suggestion?.kind == .increaseReps)
        #expect(suggestion?.suggestedWeightKg == nil)
    }

    @Test func completedAndSkippedWarmupsLeaveTheWorkingPlan() {
        let bench = step()
        let s = session(daysAgo: 1)
        let working = (2..<5).map { r(s, bench, $0, reps: 10, kg: 80, planned: 5) }
        let twoDone = [r(s, bench, 0, reps: 15, kg: 20, type: warm, planned: 5),
                       r(s, bench, 1, reps: 10, kg: 40, type: warm, planned: 5)] + working
        let oneSkipped = [r(s, bench, 0, reps: 15, kg: 20, type: warm, planned: 5),
                          r(s, bench, 1, reps: nil, done: false, type: warm, planned: 5)] + working
        for results in [twoDone, oneSkipped] {
            let p = previous([bench], [s], results)
            #expect(p?.plannedSetCount == 3)
            #expect(p?.sets.count == 3)
            #expect(p?.isComplete(expectedSets: 3) == true)
            #expect(suggest(p)?.kind == .increaseWeight)
            #expect(suggest(p)?.suggestedWeightKg == 82.5)
        }
    }

    @Test func aSkippedWorkingSetIsStillAMiss() {
        let bench = step()
        let s = session(daysAgo: 1)
        let results = [
            r(s, bench, 0, reps: 15, kg: 40, type: warm, planned: 4),
            r(s, bench, 1, reps: 10, kg: 80, planned: 4),
            r(s, bench, 2, reps: 10, kg: 80, planned: 4),
            r(s, bench, 3, reps: nil, done: false, planned: 4),
        ]
        let p = previous([bench], [s], results)
        #expect(p?.plannedSetCount == 3)
        #expect(p?.sets.count == 2)
        let suggestion = suggest(p)
        #expect(suggestion?.kind == .holdWeight)
        #expect(suggestion?.suggestedWeightKg == 80)
    }

    @Test func unrecordedSetsAreNeverGuessedToBeWarmups() {
        let bench = step()
        let s = session(daysAgo: 1)
        let results = [
            r(s, bench, 0, reps: 15, kg: 40, type: warm, planned: 5),
            r(s, bench, 1, reps: 10, kg: 80, planned: 5),
            r(s, bench, 2, reps: 10, kg: 80, planned: 5),
        ] // sets 3 and 4 never recorded
        let p = previous([bench], [s], results)
        #expect(p?.plannedSetCount == 4)
        #expect(suggest(p)?.kind == .holdWeight)
        #expect(suggest(p, expectedSets: 2)?.kind == .holdWeight)
    }

    @Test func anAllWarmupRecordSuggestsNothing() {
        let bench = step()
        let s = session(daysAgo: 1)
        let results = (0..<3).map { r(s, bench, $0, reps: 10, kg: 60, type: warm, planned: 3) }
        #expect(suggest(previous([bench], [s], results)) == nil)
    }

    @Test func anAbandonedSessionKeepsItsMisses() {
        let bench = step()
        let s = session(daysAgo: 1, status: .abandoned)
        let results = [
            r(s, bench, 0, reps: 15, kg: 40, type: warm, planned: 4),
            r(s, bench, 1, reps: 10, kg: 80, planned: 4),
            r(s, bench, 2, reps: 10, kg: 80, planned: 4),
        ] // ended before the last working set
        let p = previous([bench], [s], results)
        #expect(p?.plannedSetCount == 3)
        #expect(suggest(p)?.kind == .holdWeight)
    }

    @Test func duplicateStepsNeverShareWarmupCounts() {
        let a = step(order: 0), b = step(order: 1)
        let s = session(daysAgo: 1)
        let results = [
            r(s, a, 0, reps: 15, kg: 40, type: warm, planned: 2),
            r(s, a, 1, reps: 10, kg: 60, type: warm, planned: 2),
        ] + (0..<3).map { r(s, b, $0, reps: 10, kg: 80, planned: 3) }
        let p = previous([a, b], [s], results)
        #expect(p?.plannedSetCount == 3) // B's own plan, A's warm-ups not subtracted
        #expect(suggest(p)?.suggestedWeightKg == 82.5)
    }

    @Test func unreliableSnapshotsNeverUnlockAnIncrease() {
        let bench = step()
        let s = session(daysAgo: 1)
        // Two snapshots in one record.
        let split = [
            r(s, bench, 0, reps: 15, kg: 40, type: warm, planned: 4),
            r(s, bench, 1, reps: 10, kg: 80, planned: 4),
            r(s, bench, 2, reps: 10, kg: 80, planned: 3),
            r(s, bench, 3, reps: 10, kg: 80, planned: 3),
        ]
        let p1 = previous([bench], [s], split)
        #expect(p1?.hasInconsistentPlannedSets == true)
        #expect(suggest(p1)?.kind == .holdWeight)
        // More warm-ups than the plan had rows.
        let overfull = [
            r(s, bench, 0, reps: 15, kg: 40, type: warm, planned: 2),
            r(s, bench, 1, reps: 10, kg: 60, type: warm, planned: 2),
            r(s, bench, 2, reps: 10, kg: 80, planned: 2),
        ]
        let p2 = previous([bench], [s], overfull, expectedSets: 1)
        #expect(p2?.hasInconsistentPlannedSets == true)
        #expect(suggest(p2, expectedSets: 1)?.kind == .holdWeight)
        // No snapshot: the legacy rule on the working count.
        let legacy = [r(s, bench, 0, reps: 15, kg: 40, type: warm)] + (1..<4).map { r(s, bench, $0, reps: 10, kg: 80) }
        let p3 = previous([bench], [s], legacy)
        #expect(p3?.plannedSetCount == nil)
        #expect(suggest(p3)?.suggestedWeightKg == 82.5)
        #expect(suggest(p3, expectedSets: 4)?.kind == .holdReps)
    }

    // MARK: Completion summary counts every done set

    private func summary(_ s: Session, _ steps: [Step], _ results: [StepResult]) -> WorkoutCompletionSummary {
        WorkoutCompletionSummary.make(sessionId: s.id, duration: 3_600, results: results, steps: steps, bodyWeightKg: 80)
    }

    @Test func theSummaryStillCountsWarmups() {
        let bench = step()
        let s = session(daysAgo: 0)
        let results = [(20.0, 15), (40, 10), (60, 5)].enumerated().map { i, w in
            r(s, bench, i, reps: w.1, kg: w.0, type: warm)
        } + (3..<6).map { r(s, bench, $0, reps: 10, kg: 80) } + [
            r(s, bench, 6, reps: nil, done: false, type: warm),
            r(s, bench, 7, reps: nil, done: false),
        ]
        let sum = summary(s, [bench], results)
        #expect(sum.completedExerciseCount == 1)
        #expect(sum.completedSetCount == 6)
        #expect(sum.totalReps == 60)
        #expect(sum.totalVolumeKg == 3_400)
        #expect(sum.duration == 3_600)
        #expect(sum.estimatedCalories == 294)
        // Identical to the same sets stored as working.
        for result in results { result.setTypeRaw = nil }
        #expect(summary(s, [bench], results) == sum)
    }

    @Test func theSummaryKeepsBodyweightAssistedAndTimedSemantics() {
        let pull = step("pull_up_bar", order: 0), assisted = step("assisted_pull_up", order: 1)
        let tread = step("treadmill_warmup", order: 2)
        let s = session(daysAgo: 0)
        let results = [
            r(s, pull, 0, reps: 8, kg: 10, type: warm), r(s, pull, 1, reps: 6, kg: 10),
            r(s, assisted, 0, reps: 10, kg: 30, type: warm), r(s, assisted, 1, reps: 8, kg: 30),
            r(s, tread, 0, reps: nil, seconds: 600),
        ]
        let sum = summary(s, [pull, assisted, tread], results)
        #expect(sum.completedExerciseCount == 3)
        #expect(sum.completedSetCount == 5)
        #expect(sum.totalReps == 32)
        #expect(sum.totalVolumeKg == 140) // added load only; assistance is not volume
        for result in results { result.setTypeRaw = nil; result.repsInReserve = 2 }
        #expect(summary(s, [pull, assisted, tread], results) == sum)
    }
}
