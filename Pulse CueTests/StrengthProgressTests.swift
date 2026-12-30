//
//  StrengthProgressTests.swift
//  Pulse CueTests
//
//  Strength history per exercise (heaviest set, estimated 1RM, volume, best
//  reps), personal-record detection and weekly volume.
//

import Foundation
import Testing
import SwiftData
@testable import Pulse_Cue

@MainActor
struct StrengthProgressTests {

    private var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.firstWeekday = 2; return c }
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 12))! } // Wed

    private func session(daysAgo: Int, status: SessionStatus = .completed) -> Session {
        let startedAt = now.addingTimeInterval(TimeInterval(-daysAgo * 86_400))
        return Session(routineId: UUID(), dayDate: calendar.startOfDay(for: startedAt),
                       startedAt: startedAt, status: status, totalSeconds: 1800)
    }

    private func step(_ exerciseId: String?, title: String = "種目") -> Step {
        Step(routineId: UUID(), order: 0, title: title, sets: 3, repsTarget: 10, restSeconds: 60, exerciseId: exerciseId)
    }

    private func set(_ session: Session, _ step: Step, _ index: Int, kg: Double?, reps: Int?,
                     done: Bool = true, type: WorkoutSetType = .working) -> StepResult {
        StepResult(sessionId: session.id, stepId: step.id, setIndex: index, done: done, actualReps: reps,
                   weightKg: kg, setTypeRaw: type.storedRawValue)
    }

    // MARK: - Estimated 1RM

    @Test
    func epleyEstimateAndItsLimits() {
        #expect(OneRepMax.estimate(weightKg: 100, reps: 1) == 100)
        #expect(OneRepMax.estimate(weightKg: 100, reps: 10) == 133.3)
        #expect(OneRepMax.estimate(weightKg: 60, reps: 12) == 84)
        #expect(OneRepMax.estimate(weightKg: 60, reps: 13) == nil)
        #expect(OneRepMax.estimate(weightKg: 0, reps: 5) == nil)
        #expect(OneRepMax.estimate(weightKg: 60, reps: 0) == nil)
    }

    // MARK: - Aggregation rules

    @Test
    func workingSetsDecideStrengthAndEveryDoneSetCountsTowardVolume() {
        let s = session(daysAgo: 0)
        let bench = step("bench_press", title: "ベンチプレス")
        let results = [
            set(s, bench, 0, kg: 40, reps: 10, type: .warmup),   // volume only
            set(s, bench, 1, kg: 80, reps: 5),
            set(s, bench, 2, kg: 75, reps: 8),
            set(s, bench, 3, kg: 60, reps: 10, type: .drop),     // volume only
            set(s, bench, 4, kg: 100, reps: 3, done: false),     // skipped: nothing
        ]
        let history = try! #require(StrengthProgressQuery.histories(steps: [bench], sessions: [s], results: results).first)
        let point = try! #require(history.latest)
        #expect(history.evaluation == .load)
        #expect(point.topWeightKg == 80)
        #expect(point.topWeightReps == 5)
        #expect(point.estimatedOneRepMaxKg == 95) // 75 × (1 + 8/30) = 95 beats 80 × (1 + 5/30) = 93.3
        #expect(point.bestReps == 8)
        let expectedVolume: Double = 400 + 400 + 600 + 600 // 40×10 + 80×5 + 75×8 + 60×10
        #expect(point.volumeKg == expectedVolume)
        #expect(point.workingSetCount == 2)
        // The same volume the Completion screen shows for this workout.
        let summary = WorkoutCompletionSummary.make(sessionId: s.id, duration: 1800, results: results, steps: [bench])
        #expect(point.volumeKg == summary.totalVolumeKg)
    }

    @Test
    func bodyweightAndAssistedExercisesAreJudgedByReps() {
        let s = session(daysAgo: 0)
        let pullUp = step("pull_up", title: "プルアップ")
        let assisted = step("assisted_pull_up", title: "アシストプルアップ")
        let results = [
            set(s, pullUp, 0, kg: 10, reps: 8),
            set(s, assisted, 0, kg: 30, reps: 10),
        ]
        let histories = StrengthProgressQuery.histories(steps: [pullUp, assisted], sessions: [s], results: results)
        let pull = try! #require(histories.first { $0.exerciseId == "pull_up" })
        let assist = try! #require(histories.first { $0.exerciseId == "assisted_pull_up" })
        #expect(pull.evaluation == .bodyweight)
        #expect(pull.latest?.topWeightKg == nil)
        #expect(pull.latest?.estimatedOneRepMaxKg == nil)
        #expect(pull.latest?.bestReps == 8)
        #expect(pull.latest?.volumeKg == 80) // added weight still counts, as on Completion
        #expect(pull.metrics == [.bestReps, .volume])
        #expect(assist.evaluation == .assisted)
        #expect(assist.latest?.volumeKg == 0)
        #expect(assist.primaryMetric == .bestReps)
        #expect(assist.metrics == [.bestReps])
    }

    @Test
    func timedIncompleteAndUnidentifiedRecordsAreLeftOut() {
        let done = session(daysAgo: 0)
        let abandoned = session(daysAgo: 1, status: .abandoned)
        let treadmill = step("treadmill_warmup")
        let custom = step(nil, title: "自作マシン")
        let press = step("machine_chest_press")
        let results = [
            set(done, treadmill, 0, kg: nil, reps: 10),
            set(done, custom, 0, kg: 50, reps: 10),
            set(abandoned, press, 0, kg: 50, reps: 10),
        ]
        #expect(StrengthProgressQuery.histories(steps: [treadmill, custom, press], sessions: [done, abandoned], results: results).isEmpty)
    }

    @Test
    func twoStepsOfOneExerciseInOneWorkoutAreOneWorkout() {
        let s = session(daysAgo: 0)
        let first = step("leg_press"), second = step("leg_press")
        let results = [set(s, first, 0, kg: 100, reps: 10), set(s, second, 0, kg: 120, reps: 6)]
        let history = try! #require(StrengthProgressQuery.histories(steps: [first, second], sessions: [s], results: results).first)
        #expect(history.points.count == 1)
        #expect(history.latest?.topWeightKg == 120)
        #expect(history.latest?.volumeKg == 1720)
    }

    @Test
    func recordsWithoutWeightStillShowReps() {
        let s = session(daysAgo: 0)
        let press = step("machine_chest_press")
        let history = try! #require(StrengthProgressQuery.histories(steps: [press], sessions: [s], results: [set(s, press, 0, kg: nil, reps: 12)]).first)
        #expect(history.latest?.topWeightKg == nil)
        #expect(history.latest?.bestReps == 12)
        #expect(history.primaryMetric == .bestReps)
    }

    @Test
    func historiesAreOrderedByLastTrainingAndNamedByTheLatestTitle() {
        let old = session(daysAgo: 10), recent = session(daysAgo: 1)
        let squatOld = step("barbell_back_squat", title: "スクワット")
        let squatNew = step("barbell_back_squat", title: "バーベルスクワット")
        let curl = step("barbell_curl", title: "カール")
        let results = [
            set(old, squatOld, 0, kg: 100, reps: 5),
            set(old, curl, 0, kg: 30, reps: 10),
            set(recent, squatNew, 0, kg: 105, reps: 5),
        ]
        let histories = StrengthProgressQuery.histories(steps: [squatOld, squatNew, curl], sessions: [old, recent], results: results)
        #expect(histories.map(\.exerciseId) == ["barbell_back_squat", "barbell_curl"])
        #expect(histories.first?.exerciseName == "バーベルスクワット")
        #expect(histories.first?.points.map(\.topWeightKg) == [100, 105])
    }

    // MARK: - Personal records

    @Test
    func aRecordNeedsAnEarlierWorkoutToBeat() {
        let first = session(daysAgo: 14), second = session(daysAgo: 7), third = session(daysAgo: 0)
        let bench = step("bench_press", title: "ベンチプレス")
        let results = [
            set(first, bench, 0, kg: 80, reps: 5),
            set(second, bench, 0, kg: 80, reps: 5),   // equal: not a record
            set(third, bench, 0, kg: 82.5, reps: 5),  // heavier: record
        ]
        let histories = StrengthProgressQuery.histories(steps: [bench], sessions: [first, second, third], results: results)
        #expect(StrengthProgressQuery.records(in: first.id, histories: histories).isEmpty)
        #expect(StrengthProgressQuery.records(in: second.id, histories: histories).isEmpty)
        let records = StrengthProgressQuery.records(in: third.id, histories: histories)
        #expect(records.map(\.metric) == [.estimatedOneRepMax, .topWeight, .volume])
        let top = try! #require(records.first { $0.metric == .topWeight })
        #expect(top.value == 82.5)
        #expect(top.previousBest == 80)
        #expect(top.reps == 5)
    }

    @Test
    func moreRepsIsNotARecordOnceTheExerciseCarriesWeight() {
        let heavy = session(daysAgo: 7), light = session(daysAgo: 0)
        let bench = step("bench_press")
        let results = [set(heavy, bench, 0, kg: 80, reps: 5), set(light, bench, 0, kg: 40, reps: 12)]
        let histories = StrengthProgressQuery.histories(steps: [bench], sessions: [heavy, light], results: results)
        #expect(!StrengthProgressQuery.records(in: light.id, histories: histories).contains { $0.metric == .bestReps })

        // Without any weight, reps are all there is to beat.
        let a = session(daysAgo: 7), b = session(daysAgo: 0)
        let press = step("machine_chest_press")
        let weightless = StrengthProgressQuery.histories(steps: [press], sessions: [a, b],
                                                         results: [set(a, press, 0, kg: nil, reps: 9), set(b, press, 0, kg: nil, reps: 10)])
        #expect(StrengthProgressQuery.records(in: b.id, histories: weightless).map(\.metric) == [.bestReps])
    }

    @Test
    func recentRecordsCoverTheLastThirtyDaysNewestFirst() {
        let old = session(daysAgo: 60), mid = session(daysAgo: 20), recent = session(daysAgo: 2)
        let row = step("barbell_row", title: "ローイング")
        let results = [
            set(old, row, 0, kg: 50, reps: 8),
            set(mid, row, 0, kg: 55, reps: 8),
            set(recent, row, 0, kg: 60, reps: 8),
        ]
        let histories = StrengthProgressQuery.histories(steps: [row], sessions: [old, mid, recent], results: results)
        let records = StrengthProgressQuery.recentRecords(histories: histories, days: 30, now: now, calendar: calendar)
        #expect(Set(records.map(\.sessionId)) == [mid.id, recent.id])
        #expect(records.first?.sessionId == recent.id)
    }

    @Test
    func trendComparesTheLastTwoWorkoutsThatHaveTheMetric() {
        let a = session(daysAgo: 3), b = session(daysAgo: 2), c = session(daysAgo: 1)
        let press = step("machine_shoulder_press")
        let results = [
            set(a, press, 0, kg: 40, reps: 10),
            set(b, press, 0, kg: nil, reps: 12),      // no weight: skipped for load metrics
            set(c, press, 0, kg: 37.5, reps: 10),
        ]
        let history = try! #require(StrengthProgressQuery.histories(steps: [press], sessions: [a, b, c], results: results).first)
        #expect(history.trend(.topWeight) == .down)
        #expect(history.trend(.bestReps) == .down)
        #expect(history.best(.bestReps)?.sessionId == b.id)
    }

    // MARK: - Weekly volume

    @Test
    func weeklyVolumeMatchesCompletionAndIncludesEmptyWeeks() {
        let thisWeek = session(daysAgo: 0), lastWeek = session(daysAgo: 7), longAgo = session(daysAgo: 70)
        let abandoned = session(daysAgo: 1, status: .abandoned)
        let press = step("leg_press")
        let results = [
            set(thisWeek, press, 0, kg: 100, reps: 10),
            set(thisWeek, press, 1, kg: 50, reps: 10, type: .warmup),
            set(lastWeek, press, 0, kg: 90, reps: 10),
            set(longAgo, press, 0, kg: 80, reps: 10),
            set(abandoned, press, 0, kg: 200, reps: 10),
        ]
        let weeks = WeeklyVolumeQuery.weeks(steps: [press], sessions: [thisWeek, lastWeek, longAgo, abandoned],
                                            results: results, weeks: 8, now: now, calendar: calendar)
        #expect(weeks.count == 8)
        #expect(weeks.last?.volumeKg == 1500)
        #expect(weeks.last?.workoutCount == 1)
        #expect(weeks[6].volumeKg == 900)
        #expect(weeks.prefix(6).allSatisfy { $0.volumeKg == 0 && $0.workoutCount == 0 })
        #expect(weeks.last?.weekStart == calendar.dateInterval(of: .weekOfYear, for: now)?.start)
    }

    // MARK: - Refresh signature

    @Test
    func editingOnlyAWeightChangesTheInsightSignature() {
        let s = session(daysAgo: 0)
        let press = step("leg_press")
        let result = set(s, press, 0, kg: 100, reps: 10)
        let before = WorkoutProgressQuery.insightSignature(steps: [press], results: [result])
        result.weightKg = 105
        #expect(WorkoutProgressQuery.insightSignature(steps: [press], results: [result]) != before)
    }
}

/// A routine step added from the picker stores `Exercise.id.rawValue`, the
/// same value the free workout stores. These pin that the two then count as
/// one exercise, and that the stored id still reaches the form guide.
struct RoutinePickedExerciseIdentityTests {
    private let now = Date(timeIntervalSince1970: 1_798_000_000)

    private func picked(_ id: String, title: String, routineId: UUID = UUID()) -> Step {
        let exercise = ExerciseLibrary.exercise(for: ExerciseID(rawValue: id))!
        // What `RoutineEditorView` and `WorkoutStarter.addExercise` both pass.
        return Step(routineId: routineId, order: 0, title: title, sets: 3, repsTarget: 8,
                    restSeconds: 90, exerciseId: exercise.id.rawValue)
    }

    private func done(_ step: Step, daysAgo: Double, kg: Double) -> (Session, [StepResult]) {
        let s = Session(routineId: step.routineId, dayDate: now, startedAt: now.addingTimeInterval(-daysAgo * 86_400), status: .completed)
        let r = (0..<3).map {
            StepResult(sessionId: s.id, stepId: step.id, setIndex: $0, done: true, actualReps: 8, weightKg: kg,
                       plannedSetsAtExecution: 3, exerciseIdAtExecution: step.exerciseId, exerciseTitleAtExecution: step.title)
        }
        return (s, r)
    }

    @Test
    func routineAndFreeWorkoutSetsOfOneExerciseFormOneHistory() {
        let routineStep = picked("dumbbell_bench_press", title: "ダンベルプレス")
        let freeStep = picked("dumbbell_bench_press", title: "ダンベルプレス", routineId: UUID())
        let (a, ra) = done(routineStep, daysAgo: 7, kg: 20)
        let (b, rb) = done(freeStep, daysAgo: 2, kg: 22)

        let histories = StrengthProgressQuery.histories(steps: [routineStep, freeStep], sessions: [a, b], results: ra + rb)

        #expect(histories.count == 1)
        #expect(histories.first?.exerciseId == "dumbbell_bench_press")
        #expect(histories.first?.points.count == 2)
        let recent = PreviousPerformanceQuery.recentComplete(
            exerciseId: "dumbbell_bench_press", excludingSessionId: nil, expectedSets: 3, limit: 5,
            steps: [routineStep, freeStep], sessions: [a, b], results: ra + rb
        )
        #expect(recent.count == 2, "the weight suggestion's input must see both workouts")
    }

    @Test
    func aPickedExerciseIdSurvivesReopeningTheStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("picked.store")
        func open() throws -> ModelContainer {
            let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
            return try ModelContainer(for: schema, migrationPlan: PulseCueMigrationPlan.self,
                                      configurations: ModelConfiguration(schema: schema, url: url))
        }
        let step = picked("dumbbell_bench_press", title: "ダンベルプレス")
        do {
            let context = ModelContext(try open())
            context.insert(step)
            try context.save()
        }
        let reopened = try ModelContext(open()).fetch(FetchDescriptor<Step>())
        #expect(reopened.count == 1)
        #expect(reopened.first?.exerciseId == "dumbbell_bench_press")
        #expect(reopened.first?.resolvedExercise?.displayName == "ダンベルプレス")
    }

    @Test
    func aPickedExerciseWithAGuideOr3DStillOpensIt() {
        var checked = 0
        for exercise in ExerciseLibrary.all {
            let step = picked(exercise.id.rawValue, title: exercise.displayName)
            #expect(step.resolvedExercise?.id == exercise.id)
            if FormGuideLibrary.guide(for: exercise.id) != nil {
                #expect(step.hasResolvableGuide, "\(exercise.id.rawValue) lost its guide")
                checked += 1
            }
            if ExerciseMotionLibrary.hasProfile(for: exercise.id) {
                #expect(ExerciseMotionLibrary.hasProfile(for: step.typedExerciseId), "\(exercise.id.rawValue) lost its 3D")
                checked += 1
            }
        }
        #expect(checked > 0)
    }
}
