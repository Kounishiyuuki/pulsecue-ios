import SwiftData
import SwiftUI

/// History-detail presentation derived from persisted `StepResult` records.
///
/// `StepResult` is the historical source of truth: a completed workout's
/// results are preserved even after its original `Step`/`Routine` is deleted
/// (deletion does not cascade to `StepResult`). Current `Step`s only *enrich*
/// the display with the exercise title when still resolvable — they are never
/// required for a result to remain visible.
enum SessionHistoryPresentation {
    /// One exercise's worth of performed sets. `isOrphaned` is true when the
    /// originating `Step` no longer exists, so no truthful title is available.
    struct ExerciseResultGroup: Identifiable {
        let id: UUID            // the historical stepId
        let title: String
        let isOrphaned: Bool
        let results: [StepResult]
    }

    /// Fallback heading when the original `Step` was deleted. No exercise name
    /// is persisted on `StepResult`, so we never guess one.
    static let orphanedTitle = "削除された種目"
    /// Shown when a record's snapshots disagree: the exercise performed is
    /// unknowable, and the live step may be a different exercise since.
    static let unidentifiableTitle = "種目を特定できません"

    /// Right-hand text of a set row: "60 kg × 10 回" when a weight was
    /// recorded, otherwise exactly the pre-weight text ("10 回" / "記録なし").
    static func setValueText(_ result: StepResult) -> String {
        if isTimedPerformance(result) {
            return result.actualDurationSeconds.map(SetDuration.text) ?? ProgressionPresentation.performedText
        }
        let reps = result.actualReps.map { "\($0) 回" }
        guard let weight = result.weightKg else { return reps ?? "記録なし" }
        return reps.map { "\(SetWeight.display(weight)) × \($0)" } ?? SetWeight.display(weight)
    }

    /// "RIR 2" / "RIR 4+" beside a done rep-counted set that recorded one;
    /// `nil` otherwise (unrecorded, skipped, timed, or out of range), so the
    /// row reads as before.
    static func setRIRText(_ result: StepResult) -> String? {
        rirValue(result).map(RepsInReserve.displayText)
    }

    private static func rirValue(_ result: StepResult) -> Int? {
        // A synced record is restored as sent (#256), so a value this app
        // could not have recorded reads as none — never clamped to "4+".
        guard result.done, !isTimedPerformance(result), let value = result.repsInReserve,
              RepsInReserve.isValid(value) else { return nil }
        return value
    }

    /// A done set of a timed movement: shown with its duration, or — recorded
    /// without one — as done, never as the rep count an older record may
    /// still carry.
    static func isTimedPerformance(_ result: StepResult) -> Bool {
        result.done && !WorkoutSetSemantics.countsReps(exerciseId: result.exerciseIdAtExecution)
    }

    /// VoiceOver label of a set row. Without a weight it reads exactly as
    /// before ("セット 1、完了、10回").
    static func setAccessibilityLabel(_ result: StepResult, label: SetTypeNumbering.Label? = nil) -> String {
        var parts = [(label ?? .working(result.setIndex + 1)).spokenText, result.done ? "完了" : "未完了"]
        if isTimedPerformance(result) {
            if let seconds = result.actualDurationSeconds { parts.append(SetDuration.text(seconds)) }
            return parts.joined(separator: "、")
        }
        if let weight = result.weightKg { parts.append("\(SetWeight.number(weight))キログラム") }
        parts.append(result.actualReps.map { "\($0)回" } ?? "回数記録なし")
        if let value = rirValue(result) { parts.append(RepsInReserve.spokenText(value)) }
        return parts.joined(separator: "、")
    }

    /// Each result's row label within its group (one record): "W" for a
    /// warm-up, otherwise its number among the working sets
    /// (`SetTypeNumbering`). A timed record has no kinds. Groups without a
    /// warm-up read "セット N" from `setIndex`, exactly as before.
    static func setLabels(_ group: ExerciseResultGroup) -> [UUID: SetTypeNumbering.Label] {
        // A stray kind on a timed set never renumbers it. A drop with a stored
        // parent is named after that set wherever it is stored.
        SetTypeNumbering.labels(forResults: group.results) { result in
            WorkoutSetSemantics.countsReps(exerciseId: result.exerciseIdAtExecution) ? result.setType : .working
        }
    }

    /// Groups every persisted `StepResult` by its historical `stepId`.
    /// Resolvable steps come first in `Step.order`; orphaned groups follow in
    /// deterministic persisted-data order. Nothing is ever dropped.
    static func groupedResults(results: [StepResult], steps: [Step]) -> [ExerciseResultGroup] {
        guard !results.isEmpty else { return [] }

        var order: [UUID] = []
        var seen = Set<UUID>()
        // Resolvable steps first, honouring Step.order and using the persisted
        // Step UUID only as a deterministic tie-break for duplicate order values.
        let orderedSteps = steps.sorted {
            if $0.order != $1.order { return $0.order < $1.order }
            return $0.id.uuidString < $1.id.uuidString
        }
        for step in orderedSteps where results.contains(where: { $0.stepId == step.id }) {
            if seen.insert(step.id).inserted { order.append(step.id) }
        }
        // Orphans have no remaining Step.order. Sort by their lowest persisted
        // setIndex, then historical stepId, so database fetch order cannot
        // affect presentation and no invented metadata is implied.
        let orphanedStepIDs = Set(results.map(\.stepId))
            .subtracting(seen)
            .sorted { lhs, rhs in
                let lhsSet = results.lazy.filter { $0.stepId == lhs }.map(\.setIndex).min() ?? 0
                let rhsSet = results.lazy.filter { $0.stepId == rhs }.map(\.setIndex).min() ?? 0
                if lhsSet != rhsSet { return lhsSet < rhsSet }
                return lhs.uuidString < rhs.uuidString
            }
        for stepId in orphanedStepIDs {
            if seen.insert(stepId).inserted { order.append(stepId) }
        }

        return order.map { stepId in
            // `setIndex` order, with each drop under the set it belongs to.
            let groupResults = DropParentLink.displayOrder(results.filter { $0.stepId == stepId })
            let step = steps.first(where: { $0.id == stepId })
            // The exercise as performed (V14 snapshot), not the step's current
            // title — a step replaced since must not rename this session. The
            // live title is only the legacy fallback; inconsistent snapshots
            // never borrow it, since the step may now be another exercise.
            let identity = HistoricalExerciseIdentity.resolve(results: groupResults, step: step)
            let title: String
            switch identity.source {
            case .inconsistent: title = unidentifiableTitle
            case .snapshot, .legacyFallback: title = identity.title ?? step?.title ?? orphanedTitle
            }
            return ExerciseResultGroup(id: stepId, title: title, isOrphaned: step == nil, results: groupResults)
        }
    }
}

// MARK: - Supersets (#295)

extension SessionHistoryPresentation {
    /// An exercise's superset as it was performed: read only from its
    /// records' `supersetGroupIdAtExecution` / `supersetPositionAtExecution`,
    /// never from the routine as it is now. No round: Free Workout rows added
    /// or removed during the workout leave no exact round in V19.
    struct SupersetTag: Equatable {
        let groupId: UUID
        let letter: String
        /// A1 / A2 …; nil when the records do not give one exercise one place.
        let number: Int?
        let isFirst: Bool
        let isLast: Bool

        var badge: String { number.map { "\(letter)\($0)" } ?? letter }
    }

    /// The superset of each exercise group, by group id. An exercise whose
    /// records name more than one group, or one place in it, is shown
    /// without one: nothing is guessed. Groups keep their exercises' order;
    /// members are kept together where the first one is.
    static func supersets(_ groups: [ExerciseResultGroup]) -> (order: [ExerciseResultGroup], tags: [UUID: SupersetTag]) {
        var stamp: [UUID: (groupId: UUID, position: Int?)] = [:]
        for group in groups {
            let ids = Set(group.results.compactMap(\.supersetGroupIdAtExecution))
            guard ids.count == 1, let groupId = ids.first else { continue }
            let positions = Set(group.results.filter { $0.supersetGroupIdAtExecution == groupId }
                .map(\.supersetPositionAtExecution))
            let position = positions.count == 1 ? positions.first ?? nil : nil
            stamp[group.id] = (groupId, position.flatMap { $0 >= 0 ? $0 : nil })
        }
        // Members together, at the first member's place, in their recorded order.
        var order: [ExerciseResultGroup] = []
        var placed = Set<UUID>()
        for group in groups where !placed.contains(group.id) {
            guard let groupId = stamp[group.id]?.groupId else {
                order.append(group); placed.insert(group.id); continue
            }
            let members = groups.filter { stamp[$0.id]?.groupId == groupId }
            let sorted = members.enumerated().sorted { lhs, rhs in
                let l = stamp[lhs.element.id]?.position ?? Int.max, r = stamp[rhs.element.id]?.position ?? Int.max
                return l != r ? l < r : lhs.offset < rhs.offset
            }.map(\.element)
            order += sorted
            placed.formUnion(members.map(\.id))
        }
        var tags: [UUID: SupersetTag] = [:]
        var letters: [UUID: String] = [:]
        for group in order {
            guard let (groupId, position) = stamp[group.id].map({ ($0.groupId, $0.position) }) else { continue }
            if letters[groupId] == nil {
                letters[groupId] = letters.count < 26 ? String(UnicodeScalar(65 + letters.count)!) : "\(letters.count + 1)"
            }
            let members = order.filter { stamp[$0.id]?.groupId == groupId }
            let positions = members.compactMap { stamp[$0.id]?.position }
            // Two exercises in one place: neither number is true.
            let number = position.flatMap { p in positions.filter { $0 == p }.count == 1 ? p + 1 : nil }
            tags[group.id] = SupersetTag(groupId: groupId, letter: letters[groupId] ?? "", number: number,
                                         isFirst: members.first?.id == group.id, isLast: members.last?.id == group.id)
        }
        return (order, tags)
    }
}

/// One completed workout, ordered as identity → exercises → performed sets.
struct SessionDetailView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.modelContext) private var modelContext

    @Bindable var session: Session
    @Query private var results: [StepResult]
    @Query private var steps: [Step]
    @Query private var routines: [Routine]

    init(session: Session) {
        self._session = Bindable(wrappedValue: session)
        let sessionId = session.id
        let routineId = session.routineId
        self._results = Query(
            filter: #Predicate<StepResult> { $0.sessionId == sessionId },
            sort: [SortDescriptor(\StepResult.setIndex, order: .forward)]
        )
        self._steps = Query(
            filter: #Predicate<Step> { $0.routineId == routineId },
            sort: [SortDescriptor(\Step.order, order: .forward)]
        )
    }

    var body: some View {
        ZStack {
            PulseAtmosphericBackground()
                .ignoresSafeArea()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    identity

                    if let summary {
                        summaryMetrics(summary)
                    }

                    if resultGroups.isEmpty {
                        emptyState
                    } else {
                        Text("実施した種目")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)

                        let layout = SessionHistoryPresentation.supersets(resultGroups)
                        VStack(spacing: 0) {
                            ForEach(layout.order) { group in
                                let tag = layout.tags[group.id]
                                exerciseGroup(group, superset: tag)
                                // One frame per superset: no line between its exercises.
                                if group.id != layout.order.last?.id, tag == nil || tag?.isLast == true {
                                    Divider()
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 36)
            }
        }
        .navigationTitle("トレーニング詳細")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(routineName)
                .font(.largeTitle.weight(.bold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text(formatDate(session.startedAt))
                .font(.subheadline)
                .foregroundStyle(.secondary)

            ViewThatFits {
                HStack(spacing: 20) {
                    summaryItem(statusText, label: "状態")
                    summaryItem(DateUtils.formatDuration(seconds: session.totalSeconds), label: "時間")
                }
                VStack(alignment: .leading, spacing: 12) {
                    summaryItem(statusText, label: "状態")
                    summaryItem(DateUtils.formatDuration(seconds: session.totalSeconds), label: "時間")
                }
            }
        }
        .pulseGlass(level: .subtle, padding: 20)
    }

    /// A finished workout's totals — the same calculation as the Completion
    /// screen. Not shown for a workout still in progress.
    private var summary: WorkoutCompletionSummary? {
        guard session.status == .completed, results.contains(where: \.done) else { return nil }
        return WorkoutCompletionSummary.make(
            sessionId: session.id,
            duration: TimeInterval(session.totalSeconds),
            results: results,
            steps: steps,
            bodyWeightKg: WorkoutCalorieEstimator.bodyWeightKg(for: session, modelContext: modelContext)
        )
    }

    private func summaryMetrics(_ summary: WorkoutCompletionSummary) -> some View {
        var items: [(label: String, value: String, spoken: String)] = [
            ("種目", "\(summary.completedExerciseCount)", "\(summary.completedExerciseCount)"),
            ("セット", "\(summary.completedSetCount)", "\(summary.completedSetCount)"),
            ("総レップ数", "\(summary.totalReps)", "\(summary.totalReps)回"),
            ("総ボリューム", WorkoutCompletionSummary.volumeText(summary.totalVolumeKg),
             "\(SetWeight.number(summary.totalVolumeKg))キログラム"),
        ]
        if let kcal = summary.estimatedCalories {
            items.append(("推定消費カロリー", WorkoutCalorieEstimator.text(kcal), "\(kcal)キロカロリー"))
        }
        let columns = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible(), alignment: .leading)]
            : [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            ForEach(items, id: \.label) { item in
                summaryItem(item.value, label: item.label)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(item.label)、\(item.spoken)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pulseGlass(level: .subtle, padding: 20)
    }

    private func summaryItem(_ value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline)
                .monospacedDigit()
        }
    }

    private func exerciseGroup(_ group: SessionHistoryPresentation.ExerciseResultGroup,
                               superset: SessionHistoryPresentation.SupersetTag? = nil) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let superset, superset.isFirst {
                Text("スーパーセット \(superset.letter)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .accessibilityAddTraits(.isHeader)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let superset {
                    // The same badge as the workout screens.
                    Text(superset.badge)
                        .font(.caption.weight(.heavy).monospacedDigit())
                        .foregroundStyle(AppTheme.onAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(AppTheme.accent))
                        .accessibilityLabel(superset.number.map { "スーパーセット \(superset.letter) の \($0) 番目" }
                            ?? "スーパーセット \(superset.letter)")
                }
                Text(group.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(group.isOrphaned ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(group.isOrphaned ? "\(group.title)（元の種目は削除されています）" : group.title)
            }

            VStack(alignment: .leading, spacing: 8) {
                let labels = SessionHistoryPresentation.setLabels(group)
                ForEach(group.results) { result in
                    let label = labels[result.id] ?? .working(result.setIndex + 1)
                    Group {
                        if dynamicTypeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 6) {
                                resultIdentity(result, label: label)
                                resultRepetitions(result)
                                    .padding(.leading, 34)
                            }
                        } else {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                resultIdentity(result, label: label)
                                Spacer()
                                resultRepetitions(result)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(SessionHistoryPresentation.setAccessibilityLabel(result, label: label))
                }
            }
        }
        .padding(.vertical, 18)
        .padding(.leading, superset == nil ? 0 : 14)
        .overlay(alignment: .leading) {
            if superset != nil {
                // The accent rail of the workout screens: the group's frame.
                Rectangle().fill(AppTheme.accent).frame(width: 4)
                    .padding(.top, superset?.isFirst == true ? 18 : 0)
                    .padding(.bottom, superset?.isLast == true ? 18 : 0)
                    .accessibilityHidden(true)
            }
        }
    }

    private func resultIdentity(_ result: StepResult, label: SetTypeNumbering.Label) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: result.done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(result.done ? AppTheme.accent : .secondary)
                .accessibilityHidden(true)
            Text(label.text)
                .font(.subheadline.weight(label == .warmup ? .semibold : .regular))
                .foregroundStyle(label == .warmup ? AppTheme.warning : .primary)
        }
    }

    private func resultRepetitions(_ result: StepResult) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(SessionHistoryPresentation.setValueText(result))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(result.actualReps == nil && result.weightKg == nil
                                 && !SessionHistoryPresentation.isTimedPerformance(result) ? .secondary : .primary)
            if let rir = SessionHistoryPresentation.setRIRText(result) {
                Text("· \(rir)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView(
            "セット結果がありません",
            systemImage: "list.bullet.clipboard",
            description: Text("このトレーニングには記録されたセット結果がありません。")
        )
    }

    /// History rows derived from persisted `StepResult` (source of truth),
    /// enriched with the current `Step` title when it still resolves.
    private var resultGroups: [SessionHistoryPresentation.ExerciseResultGroup] {
        SessionHistoryPresentation.groupedResults(results: results, steps: steps)
    }

    private var routineName: String {
        routines.first(where: { $0.id == session.routineId })?.name ?? "トレーニング"
    }

    private var statusText: String {
        switch session.status {
        case .completed: return "完了"
        case .abandoned: return "中断"
        case .inProgress: return "進行中"
        }
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "yyyy年M月d日（E） HH:mm"
        return formatter.string(from: date)
    }
}
