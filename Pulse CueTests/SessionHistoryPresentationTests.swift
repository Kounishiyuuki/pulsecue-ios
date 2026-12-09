//
//  SessionHistoryPresentationTests.swift
//  Pulse CueTests
//
//  Regression coverage for the History Detail data source. `StepResult` is the
//  historical source of truth: results must stay visible after their Step or
//  Routine is deleted (deletion does not cascade to StepResult). Steps only
//  enrich the title when still resolvable.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

@MainActor
struct SessionHistoryPresentationTests {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        return ModelContext(container)
    }

    private func fetchResults(_ context: ModelContext, sessionId: UUID) throws -> [StepResult] {
        try context.fetch(FetchDescriptor<StepResult>(
            predicate: #Predicate { $0.sessionId == sessionId },
            sortBy: [SortDescriptor(\.setIndex, order: .forward)]
        ))
    }

    private func fetchSteps(_ context: ModelContext, routineId: UUID) throws -> [Step] {
        try context.fetch(FetchDescriptor<Step>(
            predicate: #Predicate { $0.routineId == routineId },
            sortBy: [SortDescriptor(\.order, order: .forward)]
        ))
    }

    // MARK: - Pure derivation

    @Test func emptyResultsProduceNoGroups() {
        #expect(SessionHistoryPresentation.groupedResults(results: [], steps: []).isEmpty)
    }

    @Test func resolvableStepEnrichesTitle() {
        let step = Step(routineId: UUID(), order: 0, title: "ベンチプレス", sets: 2, repsTarget: 10, restSeconds: 60)
        let r0 = StepResult(sessionId: UUID(), stepId: step.id, setIndex: 0, done: true, actualReps: 10)
        let r1 = StepResult(sessionId: UUID(), stepId: step.id, setIndex: 1, done: true, actualReps: 8)
        let groups = SessionHistoryPresentation.groupedResults(results: [r0, r1], steps: [step])
        #expect(groups.count == 1)
        #expect(groups[0].title == "ベンチプレス")
        #expect(groups[0].isOrphaned == false)
        #expect(groups[0].results.map(\.setIndex) == [0, 1])
        #expect(groups[0].results.map(\.actualReps) == [10, 8])
    }

    @Test func orphanedStepStaysVisibleWithFallbackTitle() {
        // No Step provided → result is orphaned but must NOT be dropped.
        let stepId = UUID()
        let r0 = StepResult(sessionId: UUID(), stepId: stepId, setIndex: 0, done: true, actualReps: 12)
        let groups = SessionHistoryPresentation.groupedResults(results: [r0], steps: [])
        #expect(groups.count == 1)
        #expect(groups[0].isOrphaned)
        #expect(groups[0].title == SessionHistoryPresentation.orphanedTitle)
        #expect(groups[0].results.first?.actualReps == 12)
        #expect(groups[0].results.first?.done == true)
    }

    @Test func mixedResolvedAndOrphanedBothVisibleResolvedFirst() {
        let live = Step(routineId: UUID(), order: 0, title: "スクワット", sets: 1, repsTarget: 5, restSeconds: 90)
        let liveResult = StepResult(sessionId: UUID(), stepId: live.id, setIndex: 0, done: true, actualReps: 5)
        let orphanResult = StepResult(sessionId: UUID(), stepId: UUID(), setIndex: 0, done: false, actualReps: nil)
        let groups = SessionHistoryPresentation.groupedResults(results: [liveResult, orphanResult], steps: [live])
        #expect(groups.count == 2)
        // Resolvable step first, orphaned after.
        #expect(groups[0].title == "スクワット")
        #expect(groups[0].isOrphaned == false)
        #expect(groups[1].isOrphaned)
        #expect(groups[1].title == SessionHistoryPresentation.orphanedTitle)
    }

    @Test func orphanOrderingIsDeterministicAcrossFetchOrdersAndSetIndexTies() {
        let sessionId = UUID()
        let earlierStepId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let laterStepId = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let earlierResultId = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
        let laterResultId = UUID(uuidString: "00000000-0000-0000-0000-000000000012")!
        let later = StepResult(
            id: laterResultId, sessionId: sessionId, stepId: laterStepId,
            setIndex: 0, done: true, actualReps: 8
        )
        let earlier = StepResult(
            id: earlierResultId, sessionId: sessionId, stepId: earlierStepId,
            setIndex: 0, done: true, actualReps: 10
        )

        let forward = SessionHistoryPresentation.groupedResults(
            results: [later, earlier], steps: []
        )
        let reversed = SessionHistoryPresentation.groupedResults(
            results: [earlier, later], steps: []
        )

        #expect(forward.map(\.id) == [earlierStepId, laterStepId])
        #expect(reversed.map(\.id) == [earlierStepId, laterStepId])
        #expect(forward.flatMap(\.results).map(\.actualReps) == [10, 8])
        #expect(reversed.flatMap(\.results).map(\.actualReps) == [10, 8])
    }

    // MARK: - Real deletion semantics (integration)

    @Test func stepDeletionKeepsHistoricalResultVisible() throws {
        let context = try makeContext()
        let routine = Routine(name: "Push")
        context.insert(routine)
        let step = Step(routineId: routine.id, order: 0, title: "チェストプレス", sets: 2, repsTarget: 10, restSeconds: 60)
        context.insert(step)
        let session = Session(routineId: routine.id, dayDate: Date(), status: .completed)
        context.insert(session)
        context.insert(StepResult(sessionId: session.id, stepId: step.id, setIndex: 0, done: true, actualReps: 10))
        context.insert(StepResult(sessionId: session.id, stepId: step.id, setIndex: 1, done: true, actualReps: 9))
        try context.save()

        // Before deletion: resolvable.
        var groups = SessionHistoryPresentation.groupedResults(
            results: try fetchResults(context, sessionId: session.id),
            steps: try fetchSteps(context, routineId: routine.id)
        )
        #expect(groups.count == 1)
        #expect(groups[0].title == "チェストプレス")

        // Delete the Step using the supported deletion (RoutineEditor semantics).
        context.delete(step)
        try context.save()

        // After deletion: StepResult persists and stays visible (orphaned).
        let remainingResults = try fetchResults(context, sessionId: session.id)
        #expect(remainingResults.count == 2)
        groups = SessionHistoryPresentation.groupedResults(
            results: remainingResults,
            steps: try fetchSteps(context, routineId: routine.id)
        )
        #expect(groups.count == 1)
        #expect(groups[0].isOrphaned)
        #expect(groups[0].results.map(\.actualReps) == [10, 9])
    }

    @Test func routineDeletionKeepsHistoricalResultVisible() throws {
        let context = try makeContext()
        let routine = Routine(name: "Legs")
        context.insert(routine)
        let step = Step(routineId: routine.id, order: 0, title: "レッグプレス", sets: 1, repsTarget: 8, restSeconds: 60)
        context.insert(step)
        let session = Session(routineId: routine.id, dayDate: Date(), status: .completed)
        context.insert(session)
        context.insert(StepResult(sessionId: session.id, stepId: step.id, setIndex: 0, done: true, actualReps: 8))
        try context.save()

        // Delete routine + its steps (WorkoutView.deleteRoutine semantics).
        context.delete(step)
        context.delete(routine)
        try context.save()

        let remainingResults = try fetchResults(context, sessionId: session.id)
        #expect(remainingResults.count == 1)
        let steps = try fetchSteps(context, routineId: routine.id)
        #expect(steps.isEmpty)
        let groups = SessionHistoryPresentation.groupedResults(results: remainingResults, steps: steps)
        #expect(groups.count == 1)
        #expect(groups[0].isOrphaned)
        #expect(groups[0].results.first?.actualReps == 8)
        #expect(groups[0].results.first?.done == true)
    }
}

// MARK: - Per-set weight

struct SessionHistoryWeightTextTests {
    private func result(reps: Int?, weight: Double?, done: Bool = true, set: Int = 0) -> StepResult {
        StepResult(sessionId: UUID(), stepId: UUID(), setIndex: set, done: done, actualReps: reps, weightKg: weight)
    }

    @Test func weightAndRepsReadTogether() {
        #expect(SessionHistoryPresentation.setValueText(result(reps: 10, weight: 60)) == "60 kg × 10 回")
        #expect(SessionHistoryPresentation.setValueText(result(reps: 9, weight: 62.5)) == "62.5 kg × 9 回")
        #expect(SessionHistoryPresentation.setValueText(result(reps: 10, weight: 0)) == "0 kg × 10 回")
    }

    @Test func noWeightKeepsThePreviousText() {
        #expect(SessionHistoryPresentation.setValueText(result(reps: 10, weight: nil)) == "10 回")
        #expect(SessionHistoryPresentation.setValueText(result(reps: nil, weight: nil, done: false)) == "記録なし")
    }

    @Test func accessibilityLabels() {
        #expect(SessionHistoryPresentation.setAccessibilityLabel(result(reps: 10, weight: 60)) == "セット 1、完了、60キログラム、10回")
        #expect(SessionHistoryPresentation.setAccessibilityLabel(result(reps: 10, weight: nil)) == "セット 1、完了、10回")
        #expect(SessionHistoryPresentation.setAccessibilityLabel(result(reps: nil, weight: nil, done: false, set: 2)) == "セット 3、未完了、回数記録なし")
    }

    @Test func weightFormattingAndParsing() {
        #expect(SetWeight.display(60) == "60 kg")
        #expect(SetWeight.display(62.5) == "62.5 kg")
        #expect(SetWeight.display(61.25) == "61.25 kg")
        #expect(SetWeight.parse("62,5") == 62.5)
        #expect(SetWeight.parse(" 60 ") == 60)
        #expect(SetWeight.parse("") == nil)
        #expect(SetWeight.parse("-5") == nil)
        #expect(SetWeight.parse("abc") == nil)
        #expect(SetWeight.validated(.nan) == nil)
        #expect(SetWeight.validated(.infinity) == nil)
        #expect(SetWeight.validated(60.000000001) == 60)
    }
}

/// History titles per `HistoricalExerciseIdentity` source: snapshot wins,
/// legacy may read the live step, inconsistent never does.
@MainActor
struct SessionHistoryIdentityTitleTests {

    private let sessionId = UUID()

    private func result(_ step: UUID, set: Int, id: String?, title: String?) -> StepResult {
        StepResult(sessionId: sessionId, stepId: step, setIndex: set, done: true, actualReps: 10,
                   exerciseIdAtExecution: id, exerciseTitleAtExecution: title)
    }

    @Test func inconsistentSnapshotNeverShowsTheCurrentStepTitle() {
        let step = Step(routineId: UUID(), order: 0, title: "チェストプレス", sets: 2, repsTarget: 10, restSeconds: 60, exerciseId: "machine_chest_press")
        let results = [
            result(step.id, set: 0, id: "bench_press", title: "ベンチプレス"),
            result(step.id, set: 1, id: nil, title: nil),
        ]
        let groups = SessionHistoryPresentation.groupedResults(results: results, steps: [step])
        #expect(groups.map(\.title) == [SessionHistoryPresentation.unidentifiableTitle])
        #expect(groups[0].title != step.title)
        #expect(groups[0].isOrphaned == false)
    }

    @Test func inconsistentSnapshotOnADeletedStepUsesTheUnknownTitle() {
        let stepId = UUID()
        let results = [
            result(stepId, set: 0, id: "bench_press", title: "ベンチプレス"),
            result(stepId, set: 1, id: "squat", title: "スクワット"),
        ]
        let groups = SessionHistoryPresentation.groupedResults(results: results, steps: [])
        #expect(groups.map(\.title) == [SessionHistoryPresentation.unidentifiableTitle])
        #expect(groups[0].isOrphaned)
    }

    @Test func legacyResultsFallBackToTheCurrentStepTitle() {
        let step = Step(routineId: UUID(), order: 0, title: "ベンチプレス", sets: 2, repsTarget: 10, restSeconds: 60, exerciseId: "bench_press")
        let results = [result(step.id, set: 0, id: nil, title: nil), result(step.id, set: 1, id: nil, title: nil)]
        let groups = SessionHistoryPresentation.groupedResults(results: results, steps: [step])
        #expect(groups.map(\.title) == ["ベンチプレス"])
    }

    @Test func snapshotTitleWinsOverTheCurrentStepTitle() {
        let step = Step(routineId: UUID(), order: 0, title: "チェストプレス", sets: 1, repsTarget: 10, restSeconds: 60, exerciseId: "machine_chest_press")
        let groups = SessionHistoryPresentation.groupedResults(
            results: [result(step.id, set: 0, id: "bench_press", title: "ベンチプレス")], steps: [step])
        #expect(groups.map(\.title) == ["ベンチプレス"])
    }

    @Test func snapshotTitleSurvivesStepDeletion() {
        let stepId = UUID()
        let groups = SessionHistoryPresentation.groupedResults(
            results: [result(stepId, set: 0, id: "bench_press", title: "ベンチプレス")], steps: [])
        #expect(groups.map(\.title) == ["ベンチプレス"])
        #expect(groups[0].isOrphaned)
    }
}

// MARK: - Reps in reserve (RIR PR-C)

struct SessionHistoryRIRTests {
    private func result(_ exerciseId: String? = "bench_press", reps: Int? = 10, weight: Double? = 80,
                        done: Bool = true, seconds: Int? = nil, rir: Int?) -> StepResult {
        StepResult(sessionId: UUID(), stepId: UUID(), setIndex: 0, done: done, actualReps: reps, weightKg: weight,
                   exerciseIdAtExecution: exerciseId, actualDurationSeconds: seconds, repsInReserve: rir)
    }

    @Test func aRecordedRIRReadsBesideTheSet() {
        let set = result(rir: 2)
        #expect(SessionHistoryPresentation.setValueText(set) == "80 kg × 10 回")   // the main text is untouched
        #expect(SessionHistoryPresentation.setRIRText(set) == "RIR 2")
        #expect(SessionHistoryPresentation.setAccessibilityLabel(set) == "セット 1、完了、80キログラム、10回、RIR 2")
        #expect(SessionHistoryPresentation.setRIRText(result(rir: 0)) == "RIR 0")
    }

    @Test func theTopValueReadsAsFourPlus() {
        let set = result(rir: 4)
        #expect(SessionHistoryPresentation.setRIRText(set) == "RIR 4+")
        #expect(SessionHistoryPresentation.setAccessibilityLabel(set) == "セット 1、完了、80キログラム、10回、RIR 4以上")
    }

    @Test func noRIRReadsExactlyAsBefore() {
        // Unrecorded, and every pre-V16 record (nil): no placeholder at all.
        let set = result(rir: nil)
        #expect(SessionHistoryPresentation.setRIRText(set) == nil)
        #expect(SessionHistoryPresentation.setValueText(set) == "80 kg × 10 回")
        #expect(SessionHistoryPresentation.setAccessibilityLabel(set) == "セット 1、完了、80キログラム、10回")
        let legacy = result(nil, weight: nil, rir: nil)
        #expect(SessionHistoryPresentation.setRIRText(legacy) == nil)
        #expect(SessionHistoryPresentation.setAccessibilityLabel(legacy) == "セット 1、完了、10回")
    }

    @Test func aTimedSetNeverShowsRIREvenIfOneWasStored() {
        let timed = result("treadmill_warmup", reps: nil, weight: nil, seconds: 750, rir: nil)
        #expect(SessionHistoryPresentation.setValueText(timed) == "12分30秒")
        #expect(SessionHistoryPresentation.setRIRText(timed) == nil)
        let corrupt = result("treadmill_warmup", reps: nil, weight: nil, seconds: 750, rir: 2)
        #expect(SessionHistoryPresentation.setRIRText(corrupt) == nil)
        #expect(SessionHistoryPresentation.setAccessibilityLabel(corrupt) == "セット 1、完了、12分30秒")
    }

    @Test func aSkippedSetShowsNoRIR() {
        let skipped = result(reps: nil, weight: nil, done: false, rir: 2)
        #expect(SessionHistoryPresentation.setRIRText(skipped) == nil)
        #expect(SessionHistoryPresentation.setAccessibilityLabel(skipped) == "セット 1、未完了、回数記録なし")
    }

    @Test func bodyweightAndAssistedSetsShowTheirRIR() {
        #expect(SessionHistoryPresentation.setRIRText(result("pull_up", weight: nil, rir: 1)) == "RIR 1")
        #expect(SessionHistoryPresentation.setRIRText(result("assisted_pull_up", weight: 20, rir: 3)) == "RIR 3")
    }
}

/// History shows each exercise's superset as recorded (#295): from the
/// records' `…AtExecution` fields only, never from the routine as it is now.
@MainActor
struct SupersetHistoryPresentationTests {
    private let session = UUID()

    private func result(_ step: UUID, _ index: Int, group: UUID? = nil, position: Int? = nil, done: Bool = true,
                        type: WorkoutSetType = .working, parent: UUID? = nil, reps: Int = 10, weight: Double = 50) -> StepResult {
        StepResult(sessionId: session, stepId: step, setIndex: index, done: done, actualReps: reps, weightKg: weight,
                   exerciseIdAtExecution: "bench_press", exerciseTitleAtExecution: "E",
                   setTypeRaw: type.storedRawValue, dropParentResultId: parent,
                   supersetGroupIdAtExecution: group, supersetPositionAtExecution: position)
    }

    private func steps(_ ids: [UUID]) -> [Step] {
        let routine = UUID()
        return ids.enumerated().map { Step(id: $0.element, routineId: routine, order: $0.offset, title: "E\($0.offset)", sets: 1,
                                           repsTarget: 10, restSeconds: 60, exerciseId: "bench_press") }
    }

    private func layout(_ results: [StepResult], _ steps: [Step]) -> (order: [UUID], tags: [UUID: SessionHistoryPresentation.SupersetTag]) {
        let laid = SessionHistoryPresentation.supersets(SessionHistoryPresentation.groupedResults(results: results, steps: steps))
        return (laid.order.map(\.id), laid.tags)
    }

    @Test func groupsTwoSupersetsAndPlainExercisesFromTheRecords() {
        let a = UUID(), b = UUID(), plain = UUID(), c = UUID(), d = UUID(), g1 = UUID(), g2 = UUID()
        let results = [
            result(a, 0, group: g1, position: 0), result(b, 0, group: g1, position: 1),
            result(plain, 0),
            result(c, 0, group: g2, position: 0), result(d, 0, group: g2, position: 1),
        ]
        let (order, tags) = layout(results, steps([a, b, plain, c, d]))
        #expect(order == [a, b, plain, c, d])
        #expect(tags[a]?.badge == "A1" && tags[a]?.isFirst == true && tags[b]?.badge == "A2" && tags[b]?.isLast == true)
        #expect(tags[plain] == nil)
        #expect(tags[c]?.badge == "B1" && tags[d]?.badge == "B2")
    }

    @Test func theRecordedGroupWinsOverTheRoutineAsItIsNow() {
        // Since the workout the routine ungrouped them and moved B first.
        let a = UUID(), b = UUID(), plain = UUID(), g = UUID()
        let results = [result(a, 0, group: g, position: 0), result(b, 0, group: g, position: 1), result(plain, 0)]
        let now = steps([b, plain, a])                                   // live order, no group ids
        let (order, tags) = layout(results, now)
        #expect(order == [a, b, plain], "together, at the first member's place, in recorded order")
        #expect(tags[a]?.badge == "A1" && tags[b]?.badge == "A2" && tags[plain] == nil)
    }

    @Test func dropsAndWarmupsStayWithTheirExerciseAndKeepTheirLabels() {
        let a = UUID(), b = UUID(), g = UUID()
        let warm = result(a, 0, type: .warmup)                           // not in a round: no stamp
        let working = result(a, 1, group: g, position: 0)
        let drop = result(a, 2, group: g, position: 0, type: .drop, parent: working.id)
        let skipped = result(b, 0, group: g, position: 1, done: false)
        let groups = SessionHistoryPresentation.groupedResults(results: [warm, working, drop, skipped], steps: steps([a, b]))
        let laid = SessionHistoryPresentation.supersets(groups)
        #expect(laid.tags[a]?.badge == "A1" && laid.tags[b]?.badge == "A2")
        let labels = SessionHistoryPresentation.setLabels(groups[0])
        #expect(labels[warm.id] == .warmup && labels[working.id] == .working(1))
        #expect(labels[drop.id]?.text.hasPrefix("ドロップ") == true, "a drop keeps its own label, never a superset badge")
    }

    @Test func inconsistentRecordsShowNoGuessedPlace() {
        let a = UUID(), b = UUID(), c = UUID(), g = UUID(), other = UUID()
        let results = [
            result(a, 0, group: g, position: 0), result(a, 1, group: other, position: 0),   // two groups
            result(b, 0, group: g, position: 1), result(c, 0, group: g, position: 1),       // one place twice
        ]
        let (_, tags) = layout(results, steps([a, b, c]))
        #expect(tags[a] == nil, "an exercise in two groups is shown without one")
        #expect(tags[b]?.number == nil && tags[c]?.number == nil && tags[b]?.badge == "A")
        let negative = [result(a, 0, group: g, position: -1)]
        #expect(layout(negative, steps([a])).tags[a]?.number == nil)
    }

    @Test func aWorkoutWithoutSupersetsIsUnchanged() {
        let a = UUID(), b = UUID()
        let results = [result(a, 0), result(b, 0)]
        let groups = SessionHistoryPresentation.groupedResults(results: results, steps: steps([a, b]))
        let laid = SessionHistoryPresentation.supersets(groups)
        #expect(laid.order.map(\.id) == groups.map(\.id) && laid.tags.isEmpty)
    }

    @Test func totalsCountEachSetOnce() {
        let a = UUID(), b = UUID(), g = UUID()
        let working = result(a, 0, group: g, position: 0, reps: 10, weight: 50)
        let results = [working, result(a, 1, group: g, position: 0, type: .drop, parent: working.id, reps: 5, weight: 30),
                       result(b, 0, group: g, position: 1, reps: 8, weight: 20), result(b, 1, group: g, position: 1, done: false)]
        let plain = results.map {
            StepResult(sessionId: session, stepId: $0.stepId, setIndex: $0.setIndex, done: $0.done, actualReps: $0.actualReps,
                       weightKg: $0.weightKg, exerciseIdAtExecution: "bench_press", setTypeRaw: $0.setTypeRaw)
        }
        let grouped = WorkoutCompletionSummary.make(sessionId: session, duration: 600, results: results, steps: steps([a, b]))
        let ungrouped = WorkoutCompletionSummary.make(sessionId: session, duration: 600, results: plain, steps: steps([a, b]))
        #expect(grouped == ungrouped)
        #expect(grouped.completedSetCount == ungrouped.completedSetCount && grouped.totalReps == 23)
    }
}
