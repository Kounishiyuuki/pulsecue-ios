//
//  WorkoutCompletionView.swift
//  Pulse Cue
//
//  The screen a finished workout ends on. Its whole job is to say clearly
//  that the workout is over and show the numbers the user just earned,
//  so the Runner never collapses straight back onto the routine list with a
//  "このまま開始" button under the finger.
//
//  The session it describes was already finalized by
//  `RunnerViewModel.finishSession`, and the CTA only clears the transient
//  summary. The one write is optional: the Runner may pass the workout's
//  final set, whose RIR can still be set here (#258); Free Workout passes
//  none, so its screen is unchanged.
//

import SwiftUI
import SwiftData

struct WorkoutCompletionView: View {
    let summary: WorkoutCompletionSummary
    var finalSet: RunnerViewModel.LastCompletedSet? = nil
    /// Called with the row's own set, so an action always names the set it
    /// was shown for.
    var onFinalSetRIR: (Int?, RunnerViewModel.LastCompletedSet) -> Void = { _, _ in }
    let onDone: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                headline
                metrics
                CompletionRecordsSection(sessionId: summary.sessionId)
                if let finalSet { finalSetRow(finalSet) }
                // At accessibility sizes the metrics are taller than the
                // screen, so a floating CTA would sit on top of a half-cut
                // number. There it scrolls with the content instead.
                if dynamicTypeSize.isAccessibilitySize {
                    doneButton
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 40)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            if !dynamicTypeSize.isAccessibilitySize {
                doneButton
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
            }
        }
    }

    private var headline: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52, weight: .semibold))
                .foregroundStyle(AppTheme.accent)
                .accessibilityHidden(true)
            Text("ワークアウト完了")
                .font(.title.weight(.bold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var metrics: some View {
        VStack(spacing: 0) {
            metricRow(label: "実施時間", value: durationText)
            divider
            metricRow(label: "種目", value: "\(summary.completedExerciseCount)")
            divider
            metricRow(label: "セット", value: "\(summary.completedSetCount)")
            divider
            metricRow(label: "総レップ数", value: "\(summary.totalReps)", spokenValue: "\(summary.totalReps)回")
            divider
            metricRow(
                label: "総ボリューム",
                value: WorkoutCompletionSummary.volumeText(summary.totalVolumeKg),
                spokenValue: "\(SetWeight.number(summary.totalVolumeKg))キログラム"
            )
            if let kcal = summary.estimatedCalories {
                divider
                metricRow(
                    label: "推定消費カロリー",
                    value: WorkoutCalorieEstimator.text(kcal),
                    spokenValue: "\(kcal)キロカロリー",
                    hint: WorkoutCalorieEstimator.disclaimer
                )
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .fill(AppTheme.focusWell)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                .strokeBorder(AppTheme.separator.opacity(0.42), lineWidth: 1)
        )
    }

    /// "最後のセット" and its RIR chip, under the metrics: secondary to them,
    /// optional, and never in the way of 完了. The metrics never include RIR.
    @ViewBuilder
    private func finalSetRow(_ set: RunnerViewModel.LastCompletedSet) -> some View {
        let description = VStack(alignment: .leading, spacing: 2) {
            Text("最後のセット")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("\(set.title) · \(set.setText) · \(set.valueText)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    description
                    SetRIRPicker(value: set.repsInReserve, onChange: { onFinalSetRIR($0, set) })
                }
            } else {
                HStack(spacing: 12) {
                    description
                    Spacer(minLength: 8)
                    SetRIRPicker(value: set.repsInReserve, onChange: { onFinalSetRIR($0, set) })
                }
            }
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        // One element, like the Runner's row: the RIR values are its actions.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(set.repsInReserve == nil ? set.accessibilityLabel + "、" + SetRIRPicker.spokenText(nil) : set.accessibilityLabel)
        .accessibilityActions {
            ForEach(SetRIRPicker.options, id: \.self) { value in
                Button(SetRIRPicker.spokenText(value)) { onFinalSetRIR(value, set) }
            }
        }
        .accessibilityIdentifier("workout-completion-final-set")
    }

    private var divider: some View {
        Divider().overlay(AppTheme.overlay(0.08))
    }

    @ViewBuilder
    private func metricRow(label: String, value: String, spokenValue: String? = nil, hint: String? = nil) -> some View {
        let text = Text(label)
            .font(.subheadline)
            .foregroundStyle(.secondary)
        let number = Text(value)
            .font(.title3.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(AppTheme.accent)

        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    text
                    number
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 12) {
                    text
                    Spacer(minLength: 8)
                    number
                }
            }
        }
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label)、\(spokenValue ?? value)")
        .accessibilityHint(hint ?? "")
    }

    /// Whole minutes and seconds, matching the History row's duration format.
    private var durationText: String {
        DateUtils.formatDuration(seconds: Int(summary.duration.rounded()))
    }

    private var doneButton: some View {
        Button(action: onDone) {
            Text("完了")
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(AppTheme.accentFilled)
                )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workout-completion-done")
        .accessibilityLabel("ワークアウトの記録を閉じる")
    }
}

#Preview {
    ZStack {
        AppTheme.deepSpace.ignoresSafeArea()
        WorkoutCompletionView(
            summary: WorkoutCompletionSummary(
                sessionId: UUID(),
                duration: 1_845,
                completedExerciseCount: 3,
                completedSetCount: 8
            ),
            onDone: {}
        )
    }
    .pulsePreferredColorScheme()
    .environmentObject(WorkoutDataScopeResolver(fixed: .guest))
    .modelContainer(for: [Session.self, StepResult.self, Step.self], inMemory: true)
}

/// The personal records this workout set, if any. Reads History itself so
/// the Runner and Free Workout hand over nothing new; the finished session is
/// already saved when this appears. Computed once per session in a `.task` on
/// a `VStack`, which exists even when empty (a task on an empty `Group` may
/// never run), so later store changes such as a sync do not recompute all of
/// History while the screen is up.
private struct CompletionRecordsSection: View {
    let sessionId: UUID

    @EnvironmentObject private var dataScope: WorkoutDataScopeResolver
    @Query private var allSessions: [Session]
    @Query private var allStepResults: [StepResult]
    @Query private var allSteps: [Step]
    @State private var records: [PersonalRecord] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !records.isEmpty {
                Label("自己ベスト更新", systemImage: "trophy.fill")
                    .font(.headline)
                    .foregroundStyle(AppTheme.accent)
                    .accessibilityAddTraits(.isHeader)
                ForEach(records) { record in
                    PersonalRecordRow(record: record, showsDate: false)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: sessionId) {
            let histories = StrengthProgressQuery.histories(
                steps: allSteps,
                sessions: dataScope.scope.visible(allSessions),
                results: dataScope.scope.visible(allStepResults)
            )
            records = StrengthProgressQuery.records(in: sessionId, histories: histories)
        }
    }
}

// MARK: - End time of a workout left running

/// Asked before finishing a workout that has run for
/// `WorkoutEndTimePolicy.confirmationThreshold` or longer: end it at the last
/// recorded set (or another valid time), end it now, or go back. Nothing is
/// shortened unless the user picks an earlier time.
struct WorkoutEndTimeSheet: View {
    let policy: WorkoutEndTimePolicy
    /// False when the workout already ended (its last set is done): there
    /// is no finish to go back from, only its end time to settle.
    var allowsCancel = true
    /// The chosen end; nil means "now".
    let onFinish: (Date?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var picked: Date
    /// Without a recorded last set nothing is suggested: the time must be
    /// chosen before it can be used.
    @State private var hasPicked: Bool

    init(policy: WorkoutEndTimePolicy, allowsCancel: Bool = true, onFinish: @escaping (Date?) -> Void) {
        self.policy = policy
        self.allowsCancel = allowsCancel
        self.onFinish = onFinish
        _picked = State(initialValue: policy.suggestedEnd ?? policy.startedAt)
        _hasPicked = State(initialValue: policy.suggestedEnd != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("開始から\(duration(until: policy.now))たっています。終了し忘れていた場合は、実際に終えた時刻で記録できます。")
                    LabeledContent("開始", value: time(policy.startedAt))
                    if let last = policy.suggestedEnd {
                        LabeledContent("最後のセットの記録", value: time(last))
                    }
                }

                Section {
                    DatePicker(
                        "終了時刻",
                        selection: Binding(get: { picked }, set: { picked = $0; hasPicked = true }),
                        in: policy.earliestEnd...policy.now,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .accessibilityIdentifier("workoutEndTime.picker")
                    if !hasPicked {
                        Text("最後のセットの時刻が記録されていないため、終了時刻を選んでください。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if let end = policy.resolved(picked) {
                        LabeledContent("実施時間", value: duration(until: end))
                    }
                    Button("この時刻で終了") {
                        guard let end = policy.resolved(picked) else { return }
                        onFinish(end)
                        dismiss()
                    }
                    .disabled(!hasPicked || policy.resolved(picked) == nil)
                    .accessibilityIdentifier("workoutEndTime.finishAtPicked")
                } header: {
                    Text("終了時刻を修正")
                } footer: {
                    Text("開始より前、最後のセットより前、未来の時刻は選べません。")
                }

                Section {
                    Button("現在時刻で終了") {
                        onFinish(nil)
                        dismiss()
                    }
                    .accessibilityIdentifier("workoutEndTime.finishNow")
                } footer: {
                    Text("実施時間は\(duration(until: policy.now))になります。実際にこの時間トレーニングしていた場合はこちらを選んでください。")
                }
            }
            .navigationTitle("終了時刻の確認")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if allowsCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("キャンセル") { dismiss() }
                            .accessibilityIdentifier("workoutEndTime.cancel")
                    }
                }
            }
        }
        .interactiveDismissDisabled(!allowsCancel)
        .pulsePreferredColorScheme()
    }

    private func duration(until end: Date) -> String {
        DateUtils.formatDuration(seconds: Int(end.timeIntervalSince(policy.startedAt)))
    }

    private func time(_ date: Date) -> String {
        date.formatted(.dateTime.month().day().hour().minute())
    }
}
