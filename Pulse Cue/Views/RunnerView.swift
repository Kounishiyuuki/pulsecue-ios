//
//  RunnerView.swift
//  Pulse Cue
//
//  Created by Codex.
//
//  Focused dark Runner. The active value is always the visual anchor:
//  current reps with ±1 controls during exercise, and remaining rest time
//  with ±15-second controls during rest. Existing navigation, form guide,
//  next-step information, Complete/Skip/Back actions, and session lifecycle
//  stay in place around that phase-specific focus card.
//

import SwiftUI
import UIKit

struct RunnerView: View {
    @EnvironmentObject var runnerViewModel: RunnerViewModel
    @EnvironmentObject var settings: SettingsStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ScaledMetric(relativeTo: .largeTitle) private var repNumberSize: CGFloat = 96
    @ScaledMetric(relativeTo: .largeTitle) private var restDialSize: CGFloat = 132

    /// Hides the Runner while the workout keeps running (the session bar
    /// brings it back). Nil where there is nothing to return to.
    var onMinimize: (() -> Void)? = nil

    @State private var showRoutinePicker = false
    @State private var routinePendingStartAfterPickerDismissal: Routine?
    @State private var showEndAlert = false
    /// Set when a workout that ran past the threshold is being ended early.
    @State private var endTimePolicy: WorkoutEndTimePolicy?
    @State private var showWeightEntry = false
    @State private var weightEntryText = ""
    /// The set the plate calculator sheet was opened for; nil = closed.
    @State private var plateTarget: RunnerViewModel.PlateWeightTarget?
    /// Non-nil while the Form Guide sheet is shown for the current step.
    /// Resolved ONLY from the persisted `Step.exerciseId` (never from title
    /// or equipment). Presenting it is observational — no workout state,
    /// timer, set/rep progress, or StepResult is changed.
    @State private var guideExerciseId: ExerciseID?
    /// Non-nil while the exercise-replacement sheet is presented.
    @State private var replacementTarget: RunnerReplacementTarget?

    var body: some View {
        ZStack {
            backgroundLayer.ignoresSafeArea()

            if let summary = runnerViewModel.completion {
                // A finished workout owns the whole Runner until the user
                // acknowledges it, so the idle "ルーティンを開始" CTA can never
                // sit under the finger the moment a workout ends.
                WorkoutCompletionView(
                    summary: summary,
                    finalSet: runnerViewModel.completionFinalSet,
                    onFinalSetRIR: { runnerViewModel.recordCompletionRepsInReserve($0, for: $1) }
                ) {
                    runnerViewModel.dismissCompletion()
                }
            } else {
                workoutContent
            }
        }
        .navigationTitle(runnerViewModel.currentStep?.title ?? "ワークアウト")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            minimizeToolbarItem
            endToolbarItem
        }
        .pulsePreferredColorScheme()
        .safeAreaInset(edge: .bottom) {
            if runnerViewModel.isRunning {
                actionBar
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
        .sheet(isPresented: $showRoutinePicker, onDismiss: startPendingRoutine) {
            RoutinePickerSheet(onSelect: { routinePendingStartAfterPickerDismissal = $0 })
        }
        .sheet(item: $guideExerciseId) { id in
            ExerciseGuideView(exerciseId: id)
        }
        .sheet(item: $endTimePolicy) { policy in
            WorkoutEndTimeSheet(policy: policy) { end in runnerViewModel.endSessionEarly(endedAt: end) }
        }
        .sheet(item: Binding(get: { runnerViewModel.pendingFinish }, set: { _ in })) { policy in
            WorkoutEndTimeSheet(policy: policy, allowsCancel: false) { end in
                runnerViewModel.confirmPendingFinish(endedAt: end)
            }
        }
        .sheet(item: $replacementTarget) { target in
            ExerciseReplacementSheet(
                originalName: target.name,
                originalMachineId: target.machineId,
                candidates: target.candidates,
                onSelect: { candidate in
                    runnerViewModel.replaceExercise(target.step, with: candidate)
                }
            )
        }
        .alert("セッションを終了しますか？", isPresented: $showEndAlert) {
            Button("終了", role: .destructive) {
                if let policy = runnerViewModel.endTimePolicy() {
                    endTimePolicy = policy
                } else {
                    runnerViewModel.endSessionEarly()
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("このセッションは中断として保存されます。")
        }
        .alert("重量（kg）", isPresented: $showWeightEntry) {
            TextField("例: 60", text: $weightEntryText)
                .keyboardType(.decimalPad)
            Button("設定") {
                if let kg = SetWeight.parse(weightEntryText) {
                    runnerViewModel.setCurrentWeight(kg)
                }
            }
            if runnerViewModel.currentWeightKg != nil {
                Button("未入力に戻す", role: .destructive) {
                    runnerViewModel.setCurrentWeight(nil)
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("このセットで使う重量です。0〜\(SetWeight.number(SetWeight.maximumKg)) kg")
        }
        .alert("保存できませんでした", isPresented: Binding(
            get: { runnerViewModel.saveIssue != nil },
            set: { if !$0 { runnerViewModel.dismissSaveIssue() } }
        )) {
            Button("OK", role: .cancel) { runnerViewModel.dismissSaveIssue() }
        } message: {
            Text(runnerViewModel.saveIssue?.message ?? "")
        }
        .sheet(isPresented: Binding(get: { plateTarget != nil }, set: { if !$0 { plateTarget = nil } })) {
            if let target = plateTarget {
                PlateCalculatorSheet(
                    exerciseTitle: runnerViewModel.currentStep?.title,
                    initialKg: runnerViewModel.currentWeightKg
                ) { kg in
                    runnerViewModel.applyPlateWeight(kg, expecting: target)
                }
            }
        }
        .onChange(of: runnerViewModel.phase) { _, newPhase in
            UIAccessibility.post(
                notification: .announcement,
                argument: phaseAnnouncement(for: newPhase)
            )
        }
        // Recompute Previous Performance / suggestion only when the exercise
        // changes (new session, moving between steps) — never per rest tick.
        .task { runnerViewModel.refreshExerciseInsight() }
        .onChange(of: runnerViewModel.sessionId) { _, _ in runnerViewModel.refreshExerciseInsight() }
        .onChange(of: runnerViewModel.currentStepIndex) { _, _ in runnerViewModel.refreshExerciseInsight() }
    }

    private var restClockLeads: Bool {
        dynamicTypeSize.isAccessibilitySize && runnerViewModel.phase == .rest
    }

    private var workoutContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    Color.clear
                        .frame(height: 0)
                        .id("runner-top")
                    // At accessibility text sizes the three chips fill the
                    // first screen, which pushed the rest clock under the
                    // action bar; during a rest the clock comes first there.
                    if restClockLeads {
                        phaseSignature
                        statusChips
                    } else {
                        statusChips
                        phaseSignature
                    }
                    dropControls
                    lastCompletedSetRow
                    previousPerformanceCard
                    formGuideButton
                    replaceCurrentExerciseButton
                    nextUpCard
                    replaceNextExerciseButton
                    if !runnerViewModel.isRunning {
                        startRoutineButton
                    }
                    Color.clear.frame(height: 8)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
            }
            .onChange(of: runnerViewModel.phase) { _, _ in
                proxy.scrollTo("runner-top", anchor: .top)
            }
        }
    }

    // MARK: - Background

    private var backgroundLayer: some View {
        LinearGradient(
            colors: [AppTheme.deepSpace.opacity(0.82), AppTheme.screenBottom],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // MARK: - Status chips

    private var statusChips: some View {
        RunnerStatusChips(
            phase: runnerViewModel.phase,
            isRunning: runnerViewModel.isRunning,
            currentStep: runnerViewModel.currentStep,
            nextStep: runnerViewModel.nextStep,
            currentSetIndex: runnerViewModel.currentSetIndex,
            plannedSets: runnerViewModel.currentPlannedSets
        )
    }

    // MARK: - Phase signature

    @ViewBuilder
    private var phaseSignature: some View {
        if runnerViewModel.phase == .rest {
            restTimerCard
        } else {
            activeExerciseCard
        }
    }

    private var activeExerciseCard: some View {
        VStack(spacing: 18) {
            VStack(spacing: 5) {
                Text(runnerViewModel.isRunning ? (runnerViewModel.currentStepTracksReps ? "現在の回数" : "時間で行う種目") : "準備")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(runnerViewModel.currentStep?.title ?? "ルーティンを選択")
                    .font(.headline.weight(.semibold))
                    .multilineTextAlignment(.center)
            }

            if runnerViewModel.currentStepTracksReps {
                HStack(spacing: 12) {
                    adjustmentButton(
                        label: "1 回減らす",
                        systemImage: "minus",
                        disabled: !runnerViewModel.isRunning || runnerViewModel.currentReps == 0
                    ) {
                        runnerViewModel.adjustCurrentReps(by: -1)
                    }

                    VStack(spacing: 0) {
                        Text(runnerViewModel.isRunning ? "\(runnerViewModel.currentReps)" : "—")
                            .font(.system(size: repNumberSize, weight: .bold, design: .rounded))
                            .minimumScaleFactor(0.55)
                            .lineLimit(1)
                            .monospacedDigit()
                            .foregroundStyle(AppTheme.accent)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                        Text("回")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("現在 \(runnerViewModel.currentReps) 回")

                    adjustmentButton(
                        label: "1 回増やす",
                        systemImage: "plus",
                        disabled: !runnerViewModel.isRunning
                    ) {
                        runnerViewModel.adjustCurrentReps(by: 1)
                    }
                }
            }

            if let superset = runnerViewModel.supersetStatus {
                // Named by its letter and round, never "D1"-like, so it does
                // not read as a drop.
                Label("スーパーセット \(superset.letter) ・ ラウンド \(superset.round) / \(superset.rounds)",
                      systemImage: "link")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .monospacedDigit()
                    .accessibilityLabel("スーパーセット \(superset.letter)、ラウンド \(superset.round) / \(superset.rounds)、\(superset.memberCount) 種目中 \(superset.position + 1) 番目\(superset.restsAfter ? "、この後休憩" : "、休憩なしで次の種目へ")")
                    .accessibilityIdentifier("runner.supersetCaption")
            }

            if let drop = runnerViewModel.drop {
                // The planned set number stays; the drop is named after it.
                Text("セット \(drop.setNumber)のドロップ\(drop.number)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .accessibilityIdentifier("runner.dropCaption")
            } else if let step = runnerViewModel.currentStep {
                Text(runnerViewModel.currentStepTracksReps
                     ? "セット \(runnerViewModel.currentSetIndex + 1) / \(runnerViewModel.currentPlannedSets)   •   目標 \(step.repsTarget) 回"
                     : "セット \(runnerViewModel.currentSetIndex + 1) / \(runnerViewModel.currentPlannedSets)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            if runnerViewModel.isRunning, runnerViewModel.phase == .exercise, !runnerViewModel.currentStepTracksReps {
                SetDurationEditor(entry: runnerViewModel.currentDuration) {
                    runnerViewModel.setCurrentDuration($0)
                }
            }

            if runnerViewModel.isRunning, runnerViewModel.phase == .exercise, runnerViewModel.currentStepAcceptsWeight {
                weightRow
                if let target = runnerViewModel.plateWeightTarget {
                    // Small and secondary: most sets never need it.
                    Button {
                        plateTarget = target
                    } label: {
                        Label("プレート計算", systemImage: "circle.grid.2x1")
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("runner.plateCalculator")
                }
            }
        }
        .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 16 : 22)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
        .background(focusCardBackground)
        .overlay(focusCardStroke)
    }

    // MARK: - Drop sets

    /// Add / remove a drop of the current working set. Secondary to the set
    /// controls: plain capsules like the session button, no new card.
    @ViewBuilder
    private var dropControls: some View {
        if runnerViewModel.canAddDrop || runnerViewModel.canRemoveDrop {
            VStack(spacing: 8) {
                if runnerViewModel.queuedDropCount > 0 {
                    Text(runnerViewModel.drop == nil
                         ? "このセットの後にドロップ \(runnerViewModel.queuedDropCount) 件"
                         : "このあとドロップ \(runnerViewModel.queuedDropCount) 件")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("runner.queuedDrops")
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { addDropButton; removeDropButton }
                    VStack(spacing: 8) { addDropButton; removeDropButton }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var addDropButton: some View {
        if runnerViewModel.canAddDrop {
            dropButton(title: "ドロップを追加", systemImage: "arrow.down.right",
                       label: runnerViewModel.phase == .rest ? "ドロップを追加して休憩を終了" : "ドロップを追加",
                       identifier: "runner.addDrop") {
                runnerViewModel.addDrop()
            }
        }
    }

    @ViewBuilder
    private var removeDropButton: some View {
        if runnerViewModel.canRemoveDrop {
            dropButton(title: "ドロップを取り消す", systemImage: "xmark",
                       label: runnerViewModel.queuedDropCount > 0 ? "追加したドロップを1件取り消す" : "このドロップを取り消す",
                       identifier: "runner.removeDrop") {
                runnerViewModel.removeDrop()
            }
        }
    }

    private func dropButton(title: String, systemImage: String, label: String, identifier: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(
                    Capsule().fill(reduceTransparency ? AnyShapeStyle(AppTheme.surfaceCard) : AnyShapeStyle(.regularMaterial))
                )
                .overlay(Capsule().strokeBorder(AppTheme.separator, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    // MARK: - Last completed set

    /// The set completed last and its RIR chip, under the set controls in
    /// every phase (#258) — so a zero rest, a rest cut short or skipped still
    /// leaves it editable. Secondary: caption text, no card of its own.
    @ViewBuilder
    private var lastCompletedSetRow: some View {
        if runnerViewModel.isRunning, let last = runnerViewModel.lastCompletedSet {
            // Bound to the set shown, so a choice that lands after the Runner
            // moved on still goes to that set.
            let record: (Int?) -> Void = { [stepId = last.stepId, setIndex = last.setIndex] value in
                runnerViewModel.recordRepsInReserve(value, stepId: stepId, setIndex: setIndex)
            }
            let description = VStack(alignment: .leading, spacing: 2) {
                Text("直前のセット")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("\(last.title) · \(last.setText) · \(last.valueText)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        description
                        SetRIRPicker(value: last.repsInReserve, onChange: record)
                    }
                } else {
                    HStack(spacing: 12) {
                        description
                        Spacer(minLength: 8)
                        SetRIRPicker(value: last.repsInReserve, onChange: record)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            // One element, like a Free Workout row: the RIR values are its
            // actions, so VoiceOver can set them without finding the chip.
            .accessibilityElement(children: .combine)
            .accessibilityLabel(last.accessibilityLabel)
            .accessibilityActions {
                ForEach(SetRIRPicker.options, id: \.self) { value in
                    Button(SetRIRPicker.spokenText(value)) { record(value) }
                }
            }
            .accessibilityIdentifier("runner.lastCompletedSet")
        }
    }

    // MARK: - Weight

    /// One compact row under the rep counter: a single entry button while no
    /// load is set, then −2.5 / value / +2.5 with the value tappable for exact
    /// input. Reps stay the hero; weight is secondary.
    @ViewBuilder
    private var weightRow: some View {
        if let weight = runnerViewModel.currentWeightKg {
            VStack(spacing: 6) {
                Text("重量")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                HStack(spacing: 12) {
                    weightStepButton(title: "−2.5", label: "2.5キログラム減らす", disabled: weight <= 0) {
                        runnerViewModel.adjustCurrentWeight(by: -2.5)
                    }
                    Button {
                        beginWeightEntry()
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(SetWeight.number(weight))
                                .font(.title2.weight(.bold))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                            Text("kg")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("重量 \(SetWeight.number(weight))キログラム")
                    .accessibilityHint("タップして重量を入力")
                    weightStepButton(title: "+2.5", label: "2.5キログラム増やす", disabled: weight + 2.5 > SetWeight.maximumKg) {
                        runnerViewModel.adjustCurrentWeight(by: 2.5)
                    }
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(AppTheme.overlay(0.04)))
        } else {
            Button {
                beginWeightEntry()
            } label: {
                Label("重量を入力", systemImage: "scalemass")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppTheme.accent)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AppTheme.accentSoft))
        }
    }

    /// Text-labelled capsule so the weight steps never read as the round rep
    /// ± buttons above them.
    private func weightStepButton(title: String, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 12)
                .frame(minWidth: 64, minHeight: 44)
                .foregroundStyle(disabled ? Color.secondary.opacity(0.35) : AppTheme.accent)
                .background(Capsule().fill(AppTheme.overlay(0.055)))
                .overlay(Capsule().strokeBorder(AppTheme.separator.opacity(0.45), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
    }

    private func beginWeightEntry() {
        weightEntryText = runnerViewModel.currentWeightKg.map(SetWeight.number) ?? ""
        showWeightEntry = true
    }

    // MARK: - Rest timer card

    private var restTimerCard: some View {
        VStack(spacing: 18) {
            VStack(spacing: 5) {
                Text("残り休憩時間")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(runnerViewModel.currentStep?.title ?? "休憩")
                    .font(.headline.weight(.semibold))
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    shortenRestButton
                    restTimerDial
                    extendRestButton
                }

                VStack(spacing: 16) {
                    restTimerDial
                    HStack(spacing: 24) {
                        shortenRestButton
                        extendRestButton
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 24)
        .background(focusCardBackground)
        .overlay(focusCardStroke)
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(runnerViewModel.needsAttention ? Color.orange : Color.clear, lineWidth: 3)
        )
    }

    private var restTimerDial: some View {
        // The Runner's big clock. Its share is the time left over the rest as
        // it now stands (start to the current deadline), as on the Live
        // Activity. Display only: redrawn by the once-a-second
        // `remainingSeconds`; the rest state machine is unchanged.
        RestTimerDial(
            fraction: runnerViewModel.restFractionRemaining,
            timeText: timerText,
            // Capped smaller at accessibility sizes so the whole clock fits
            // above the action bar; the time inside scales with the dial.
            diameter: min(restDialSize * 1.8, dynamicTypeSize.isAccessibilitySize ? 220 : 280)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("残り \(runnerViewModel.remainingSeconds) 秒")
        .accessibilityIdentifier("runner.restDial")
    }

    private var shortenRestButton: some View {
        restAdjustmentButton(label: "休憩を15秒短縮", title: "−15秒") {
            runnerViewModel.shortenRest()
        }
    }

    private var extendRestButton: some View {
        restAdjustmentButton(label: "休憩を15秒延長", title: "+15秒") {
            runnerViewModel.handle(action: .extend)
        }
    }

    private func adjustmentButton(
        label: String,
        systemImage: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 52, height: 52)
                .foregroundStyle(disabled ? Color.secondary.opacity(0.35) : AppTheme.accent)
                .background(Circle().fill(AppTheme.overlay(0.055)))
                .overlay(Circle().strokeBorder(AppTheme.separator.opacity(0.45), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
    }

    /// ±15秒 for the rest, with the amount written on the button.
    private func restAdjustmentButton(label: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                // `.body` is 17 pt at the default size, so the standard look is
                // unchanged; it now grows with Dynamic Type (#318).
                .font(.system(.body, design: .rounded, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(minWidth: 64, minHeight: 52)
                .foregroundStyle(AppTheme.accent)
                .background(Capsule().fill(AppTheme.overlay(0.055)))
                .overlay(Capsule().strokeBorder(AppTheme.separator.opacity(0.45), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var timerText: String {
        DateUtils.formatDuration(seconds: runnerViewModel.remainingSeconds)
    }

    // MARK: - Form guide entry (observational)

    /// Shown only when the current step carries a persisted `exerciseId`
    /// that resolves to a bundled exercise WITH a Form Guide. Uses
    /// `Step.hasResolvableGuide` (persisted id → library), never title,
    /// equipment name, or custom-machine inference. Opening the guide does
    /// not touch the workout.
    @ViewBuilder
    private var formGuideButton: some View {
        if let step = runnerViewModel.currentStep,
           step.hasResolvableGuide,
           let id = step.typedExerciseId {
            Button {
                guideExerciseId = id
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "figure.strengthtraining.traditional")
                    Text("フォームを見る")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 18)
                .frame(minHeight: 48)
                .frame(maxWidth: .infinity)
                .background(glassBackground)
                .overlay(glassStroke)
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppTheme.accent)
            .accessibilityLabel("\(step.title) のフォームを見る")
        }
    }

    // MARK: - Previous performance / progression

    private static let previousDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "M月d日"
        return f
    }()

    /// Compact "前回 … / 今回の目安 …" card. Shown only while exercising (the
    /// rest timer owns the screen during rest) and only when history exists —
    /// it never competes with the current set controls.
    @ViewBuilder
    private var previousPerformanceCard: some View {
        if runnerViewModel.phase == .exercise, let previous = runnerViewModel.previousPerformance {
            VStack(alignment: .leading, spacing: 8) {
                if dynamicTypeSize.isAccessibilitySize {
                    // Mixed-load history can be long; stack it rather than
                    // squeezing one row.
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            previousCaption
                            Spacer(minLength: 8)
                            previousDate(previous)
                        }
                        previousValue(previous)
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        previousCaption
                        previousValue(previous)
                        Spacer(minLength: 8)
                        previousDate(previous)
                    }
                }
                if let suggestion = runnerViewModel.progression {
                    Divider().overlay(AppTheme.overlay(0.08))
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { suggestionLabel(suggestion); Spacer(minLength: 8); applySuggestionButton }
                        VStack(alignment: .leading, spacing: 8) { suggestionLabel(suggestion); applySuggestionButton }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(glassBackground)
            .overlay(glassStroke)
            .accessibilityElement(children: .combine)
        } else if runnerViewModel.phase == .exercise, let previous = runnerViewModel.previousTimedPerformance {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                previousCaption
                Text(ProgressionPresentation.previousText(previous))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Text(Self.previousDateFormatter.string(from: previous.date))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(glassBackground)
            .overlay(glassStroke)
            .accessibilityElement(children: .combine)
        }
    }

    private var previousCaption: some View {
        Text("前回")
            .font(.caption.weight(.bold))
            .foregroundStyle(AppTheme.accent)
    }

    private func previousValue(_ previous: PreviousPerformance) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(ProgressionPresentation.previousText(previous))
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            if let rir = ProgressionPresentation.previousRIRText(previous) {
                Text(rir)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(ProgressionPresentation.previousRIRAccessibilityText(previous) ?? rir)
            }
        }
    }

    private func previousDate(_ previous: PreviousPerformance) -> some View {
        Text(Self.previousDateFormatter.string(from: previous.date))
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    private func suggestionLabel(_ suggestion: ProgressionSuggestion) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("今回の目安")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(AppTheme.accent)
                Text(ProgressionPresentation.suggestionText(suggestion))
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = ProgressionPresentation.reasonText(suggestion) {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var applySuggestionButton: some View {
        Button {
            runnerViewModel.applyProgressionSuggestion()
        } label: {
            Text("目安を適用")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .foregroundStyle(AppTheme.accent)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(AppTheme.accentSoft)
        )
        .accessibilityLabel(runnerViewModel.progression.map(ProgressionPresentation.applyAccessibilityLabel) ?? "目安のレップ数を適用")
    }

    // MARK: - Exercise replacement entries

    /// "種目を変更" for the current exercise — only while it is still unstarted
    /// (no set completed). A completed / in-progress exercise cannot be swapped.
    @ViewBuilder
    private var replaceCurrentExerciseButton: some View {
        if runnerViewModel.canReplaceCurrentExercise, let step = runnerViewModel.currentStep {
            replaceButton(for: step, label: "種目を変更")
        }
    }

    /// "次の種目を変更" for the upcoming (always unstarted) exercise.
    @ViewBuilder
    private var replaceNextExerciseButton: some View {
        if runnerViewModel.canReplaceNextExercise, let step = runnerViewModel.nextStep {
            replaceButton(for: step, label: "次の種目を変更")
        }
    }

    private func replaceButton(for step: Step, label: String) -> some View {
        Button {
            replacementTarget = RunnerReplacementTarget(
                step: step,
                name: step.title,
                machineId: runnerViewModel.exerciseMachineId(for: step),
                candidates: runnerViewModel.replacementCandidates(for: step)
            )
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath")
                Text(label)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 48)
            .frame(maxWidth: .infinity)
            .background(glassBackground)
            .overlay(glassStroke)
        }
        .buttonStyle(.plain)
        .foregroundStyle(AppTheme.accent)
        .accessibilityLabel("\(step.title) を別の種目に変更")
    }

    // MARK: - Next up card

    @ViewBuilder
    private var nextUpCard: some View {
        if dynamicTypeSize.isAccessibilitySize {
            HStack(alignment: .center, spacing: 12) {
                nextUpIdentity
                Spacer(minLength: 8)
                if let step = runnerViewModel.nextStep {
                    Text("\(runnerViewModel.plannedSets(for: step)) セット × \(step.repsTarget) 回")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(glassBackground)
            .overlay(glassStroke)
        } else {
            HStack(spacing: 12) {
                nextUpIdentity
                Spacer()
                if let step = runnerViewModel.nextStep {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(runnerViewModel.plannedSets(for: step)) セット")
                            .font(.subheadline.weight(.semibold))
                        Text("× \(step.repsTarget) 回")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(16)
            .background(glassBackground)
            .overlay(glassStroke)
        }
    }

    private var nextUpIdentity: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(AppTheme.accent.opacity(0.18))
                    .frame(width: 44, height: 44)
                Image(systemName: "figure.strengthtraining.traditional")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(AppTheme.accent)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("次の種目")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(AppTheme.accent)
                Text(nextStepTitle)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var nextStepTitle: String {
        if let step = runnerViewModel.nextStep { return step.title }
        if runnerViewModel.isRunning { return "最後の種目です" }
        return "—"
    }

    // MARK: - Idle CTA / End button

    private var startRoutineButton: some View {
        Button {
            showRoutinePicker = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "play.fill")
                    .font(.system(size: 16, weight: .bold))
                Text("ルーティンを開始")
                    .font(.headline)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .opacity(0.85)
            }
            .foregroundStyle(.white)
            .padding(.vertical, 16)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(AppTheme.accentFilled)
                    .shadow(
                        color: AppTheme.deepGlass.opacity(0.38),
                        radius: 12, x: 0, y: 7
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("ルーティンを開始")
    }

    private func startPendingRoutine() {
        guard let routine = routinePendingStartAfterPickerDismissal else { return }
        routinePendingStartAfterPickerDismissal = nil
        runnerViewModel.start(routine: routine)
    }

    /// 終了 sits where Free Workout's does, in the navigation bar, so it can
    /// be reached at any scroll position. It only asks; the alert decides.
    @ToolbarContentBuilder
    private var minimizeToolbarItem: some ToolbarContent {
        if let onMinimize, runnerViewModel.isRunning && runnerViewModel.completion == nil {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: onMinimize) {
                    Image(systemName: "chevron.down")
                        .fontWeight(.semibold)
                }
                .accessibilityLabel("ワークアウトを最小化")
                .accessibilityHint("記録と休憩タイマーはそのまま続きます")
            }
        }
    }

    @ToolbarContentBuilder
    private var endToolbarItem: some ToolbarContent {
        if runnerViewModel.isRunning && runnerViewModel.completion == nil {
            ToolbarItem(placement: .topBarTrailing) {
                Button("終了") { showEndAlert = true }
                    .fontWeight(.semibold)
                    .accessibilityLabel("セッションを中断して終了")
            }
        }
    }

    // MARK: - Action bar

    private var actionBar: some View {
        RunnerActionBar(
            phase: runnerViewModel.phase,
            completeContext: runnerViewModel.completeContext,
            onBack: { runnerViewModel.handle(action: .back) },
            onSkip: { runnerViewModel.handle(action: .skip) },
            onComplete: { runnerViewModel.handle(action: .complete, context: $0) }
        )
    }

    // MARK: - Glass surfaces

    private var glassBackground: some View {
        PulseGlassPlate(level: .functional, focused: true, cornerRadius: 22)
    }

    private var focusCardBackground: some View {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(AppTheme.focusWell)
    }

    private var focusCardStroke: some View {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
            .strokeBorder(AppTheme.separator.opacity(0.42), lineWidth: 1)
    }

    private var glassStroke: some View {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
            .strokeBorder(Color.clear, lineWidth: 0)
    }

    private func phaseAnnouncement(for phase: RunnerPhase) -> String {
        switch phase {
        case .exercise:
            return "エクササイズ。現在 \(runnerViewModel.currentReps) 回"
        case .rest:
            return "休憩。残り \(runnerViewModel.remainingSeconds) 秒"
        case .done:
            return "ワークアウト完了"
        }
    }
}

/// Identifies which live step the replacement sheet is acting on, carrying the
/// candidates ranked when the sheet was opened. A stable per-presentation id
/// keeps the sheet identity independent of the underlying `Step`.
private struct RunnerReplacementTarget: Identifiable {
    let id = UUID()
    let step: Step
    let name: String
    let machineId: String
    let candidates: [GeneratedExercise]
}
