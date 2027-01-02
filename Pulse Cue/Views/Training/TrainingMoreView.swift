//
//  TrainingMoreView.swift
//  Pulse Cue
//
//  その他の機能 — the occasional training destinations, on a screen of their
//  own.
//
//  They used to be listed at the bottom of the Training root, below the
//  routine library. That reads fine with two routines and badly with twenty:
//  the library is unbounded, so the distance to My Gym or the machine
//  catalogue grew with the user's own history. Someone who used the app more
//  had a harder time reaching them, which is the wrong way round.
//
//  The rows themselves are unchanged — `TrainingMoreSection` still owns them,
//  and `TrainingSurface.moreDestinations` still decides which exist. Only
//  where they are shown moved.
//

import SwiftData
import SwiftUI

struct TrainingMoreView: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [AppTheme.deepSpace.opacity(0.95), AppTheme.screenBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            ScrollView {
                TrainingMoreSection()
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
            }
        }
        .navigationTitle("その他の機能")
        .navigationBarTitleDisplayMode(.large)
        .pulsePreferredColorScheme()
    }
}

// MARK: - Free Workout
//
// Kept in this file only because a new file would need a project.pbxproj
// change; these belong in their own FreeWorkout*.swift files.

extension View {
    /// Presents the free workout's screen for `launcher`. Attach it to the
    /// screen's root, outside any ScrollView: a cover hosted by a view inside
    /// a scroll view (as `FreeWorkoutEntryCard` is) remounts its content when
    /// a sheet is presented over it, which tears that sheet down at once —
    /// the plate calculator and the Form Guide never stayed up.
    func freeWorkoutScreen(_ launcher: FreeWorkoutLauncher) -> some View {
        modifier(FreeWorkoutScreenPresenter(launcher: launcher))
    }
}

private struct FreeWorkoutScreenPresenter: ViewModifier {
    @ObservedObject var launcher: FreeWorkoutLauncher

    func body(content: Content) -> some View {
        content.fullScreenCover(item: $launcher.presented) { model in
            FreeWorkoutView(model: model, onClose: { launcher.workoutScreenClosed(model) })
        }
    }
}

/// Start a Free Workout, or resume / discard one already in progress. Shown
/// on Home and Training; all state lives in `FreeWorkoutLauncher`, owned by
/// the screen so Home's rest pill opens the workout through this same card.
/// The workout's screen itself is presented by `.freeWorkoutScreen(_:)` on
/// the hosting screen's root.
struct FreeWorkoutEntryCard: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var dataScope: WorkoutDataScopeResolver
    @ObservedObject var launcher: FreeWorkoutLauncher
    /// False where another control offers the start (Home's start tiles).
    var showsStartButton = true
    @State private var pendingDiscard: FreeWorkoutRecovery.Candidate?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if launcher.candidates.isEmpty {
                if showsStartButton {
                    startButton
                } else {
                    // Keeps the card in the tree: it configures the launcher.
                    Color.clear.frame(height: 0).accessibilityHidden(true)
                }
            } else {
                ForEach(launcher.candidates) { candidate in
                    activeCard(candidate)
                }
            }
        }
        .onAppear { launcher.configure(context: modelContext, scope: dataScope.scope, authority: dataScope.authority) }
        .onChange(of: dataScope.scope) { _, scope in launcher.configure(context: modelContext, scope: scope, authority: dataScope.authority) }
        .confirmationDialog(
            "このフリーワークアウトを破棄しますか？",
            isPresented: Binding(get: { pendingDiscard != nil }, set: { if !$0 { pendingDiscard = nil } }),
            titleVisibility: .visible,
            presenting: pendingDiscard
        ) { candidate in
            Button("破棄", role: .destructive) { launcher.discard(candidate) }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("記録したセットも含め、このトレーニングは保存されません。")
        }
        .alert(
            noticeTitle,
            isPresented: Binding(get: { launcher.notice != nil }, set: { if !$0 { launcher.notice = nil } })
        ) {
            Button("OK", role: .cancel) {}
        }
    }

    private var noticeTitle: String {
        switch launcher.notice {
        case .scopeUndetermined: return "アカウントを確認中のため、まだ開始できません"
        case .nothingSaved: return "記録されたセットがないため保存されませんでした"
        case .routineWorkoutRunning: return "ルーティンのワークアウトが進行中です。終了してから開始してください"
        case nil: return ""
        }
    }

    private var startButton: some View {
        Button {
            launcher.start()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "square.and.pencil")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("フリーワークアウトを開始")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("ルーティンなしで、その場で種目とセットを記録")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(launcher.isBusy)
        .pulseGlass(level: .subtle, padding: 16)
        .accessibilityElement(children: .combine)
    }

    private func activeCard(_ candidate: FreeWorkoutRecovery.Candidate) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("進行中のフリーワークアウト")
                .font(.headline)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text("\(startedText(candidate.startedAt))開始・\(DateUtils.formatDuration(seconds: Int(context.date.timeIntervalSince(candidate.startedAt))))経過")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Text("\(candidate.stepCount)種目・\(candidate.loggedResultCount)セット記録済み")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if !candidate.isResumable {
                Text("この記録は再開できません")
                    .font(.caption)
                    .foregroundStyle(AppTheme.warning)
            }
            HStack(spacing: 12) {
                Button {
                    launcher.resume(candidate)
                } label: {
                    Text("再開").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accentFilled)
                .disabled(!candidate.isResumable || launcher.isBusy)

                Button(role: .destructive) {
                    pendingDiscard = candidate
                } label: {
                    Text("破棄").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(launcher.isBusy)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pulseGlass(level: .subtle, padding: 16)
    }

    private func startedText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "H:mm" : "M/d H:mm"
        return formatter.string(from: date)
    }
}

/// The workout itself: every exercise and every set on one screen, edited
/// in any order — not the Runner's one-set-at-a-time flow.
struct FreeWorkoutView: View {
    @ObservedObject var model: FreeWorkoutViewModel
    let onClose: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase

    /// Accessibility sizes stack what sits side by side at normal sizes, the
    /// pattern `SessionDetailView` uses, so nothing is squeezed or shrunk.
    private var stacks: Bool { dynamicTypeSize.isAccessibilitySize }

    @State private var showPicker = false
    @State private var showFinish = false
    @State private var showUnsavedDuration = false
    /// Set when a workout that ran past the threshold is being finished.
    @State private var endTimePolicy: WorkoutEndTimePolicy?

    /// Finishes now, or first asks for the end time of a workout that has
    /// been running long enough to have been left open.
    private func finishOrConfirmEndTime() {
        if let policy = model.endTimePolicy() {
            endTimePolicy = policy
        } else {
            finish(endedAt: nil)
        }
    }

    private func finish(endedAt: Date?) {
        model.finish(endedAt: endedAt)
        if model.finishOutcome == .discarded { onClose() }
    }
    @State private var isReordering = false
    @State private var weightEntry: FreeWorkoutViewModel.RowRef?
    @State private var repsEntry: FreeWorkoutViewModel.RowRef?
    /// The open set the plate calculator sheet was opened for; nil = closed.
    @State private var plateEntry: (ref: FreeWorkoutViewModel.RowRef, title: String, kg: Double?)?
    /// A set whose removal also removes its drops, waiting for a yes.
    @State private var pendingRemoval: FreeWorkoutViewModel.RowRef?
    @State private var entryText = ""
    /// The exercise whose Form Guide sheet is open. Only view state: the
    /// workout, its sets and its rest timer are untouched by opening it.
    @State private var guideExerciseId: ExerciseID?

    var body: some View {
        NavigationStack {
            Group {
                if let summary = model.completion {
                    WorkoutCompletionView(summary: summary, onDone: onClose)
                } else {
                    workoutList
                }
            }
            .toolbar { toolbar }
            .navigationBarTitleDisplayMode(.inline)
        }
        .pulsePreferredColorScheme()
        .confirmationDialog("保存されていない時間の変更があります", isPresented: $showUnsavedDuration, titleVisibility: .visible) {
            Button("編集に戻る") {
                if let key = model.unsavedDurationEdits.first, model.selected != key { model.select(key) }
            }
            // Finishes as 「終了して保存」 does; only the unsaved edits are dropped.
            Button("変更を破棄して終了", role: .destructive) { finishOrConfirmEndTime() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("記録済みのセットの時間が正しく入力されていません。終了すると、変更は破棄され元の時間が残ります。記録していないセットは保存されません。")
        }
        .confirmationDialog(
            "ドロップも削除されます",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { ref in
            Button("セットとドロップ\(model.dropCount(after: ref))件を削除", role: .destructive) { model.removeSet(ref) }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("このセットに続くドロップも、記録済みのものを含めて削除します。")
        }
        .confirmationDialog("トレーニングを終了しますか？", isPresented: $showFinish, titleVisibility: .visible) {
            Button("終了して保存") { finishOrConfirmEndTime() }
            Button("記録せずに破棄", role: .destructive) {
                model.discard()
                onClose()
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("記録していないセットは保存されません。")
        }
        .alert("重量（kg）", isPresented: entryBinding($weightEntry)) {
            TextField("例: 60", text: $entryText).keyboardType(.decimalPad)
            Button("設定") {
                if let key = weightEntry, let kg = SetWeight.parse(entryText) { model.setWeight(kg, for: key) }
            }
            Button("未入力に戻す", role: .destructive) {
                if let key = weightEntry { model.setWeight(nil, for: key) }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("0〜\(SetWeight.number(SetWeight.maximumKg)) kg")
        }
        .sheet(item: $guideExerciseId) { id in
            ExerciseGuideView(exerciseId: id)
        }
        .sheet(item: $endTimePolicy) { policy in
            WorkoutEndTimeSheet(policy: policy) { end in finish(endedAt: end) }
        }
        .sheet(isPresented: Binding(get: { plateEntry != nil }, set: { if !$0 { plateEntry = nil } })) {
            if let entry = plateEntry {
                PlateCalculatorSheet(exerciseTitle: entry.title, initialKg: entry.kg) { kg in
                    model.applyPlateWeight(kg, for: entry.ref)
                }
            }
        }
        .alert("回数", isPresented: entryBinding($repsEntry)) {
            TextField("例: 10", text: $entryText).keyboardType(.numberPad)
            Button("設定") {
                if let key = repsEntry, let reps = Int(entryText.trimmingCharacters(in: .whitespaces)), reps >= 0 {
                    model.setReps(reps, for: key)
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if model.completion == nil {
            ToolbarItem(placement: .topBarLeading) {
                Button("閉じる") { onClose() }
                    .accessibilityHint("記録は進行中のまま残ります")
            }
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text("フリーワークアウト").font(.headline)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(model.elapsedText(now: context.date))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("経過時間 \(model.elapsedText(now: context.date))")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("終了") {
                    if model.unsavedDurationEdits.isEmpty { showFinish = true } else { showUnsavedDuration = true }
                }
                    .fontWeight(.semibold)
            }
        }
    }

    private var workoutList: some View {
        List {
            if model.cards.isEmpty {
                // Not ContentUnavailableView: in a list row it truncated its
                // title at accessibility sizes.
                VStack(spacing: 10) {
                    Image(systemName: "dumbbell")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("種目を追加して始めましょう")
                        .font(.title3.weight(.bold))
                    Text("「種目を追加」から、今日やる種目を選べます。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            ForEach(model.cards) { card in
                if isReordering {
                    Text(card.title)
                        .font(.body.weight(.semibold))
                        .frame(minHeight: 44)
                } else {
                    exerciseCard(card)
                        .listRowSeparator(.hidden)
                }
            }
            .onMove(perform: isReordering ? { model.moveExercises(fromOffsets: $0, toOffset: $1) } : nil)
            .listRowBackground(Color.clear)

            if model.cards.count > 1 {
                Button(isReordering ? "並び替えを完了" : "種目を並び替え") { isReordering.toggle() }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(PulseAtmosphericBackground().ignoresSafeArea())
        .environment(\.editMode, .constant(isReordering ? .active : .inactive))
        // Pushed rather than a sheet: a sheet nested in this full-screen
        // cover was observed to build its content and never appear.
        .navigationDestination(isPresented: $showPicker) {
            FreeWorkoutExercisePicker(
                onSelectExercise: { model.addExercise($0) },
                onSelectCustom: { model.addExercise(exerciseId: nil, title: $0) }
            )
        }
        // Pinned to the bottom, within thumb reach however long the list is.
        .safeAreaInset(edge: .bottom) {
            if !isReordering {
                VStack(spacing: 8) {
                FreeWorkoutRestBar(
                    store: model.restTimers,
                    sessionId: model.id,
                    stacks: stacks,
                    onAdjust: { model.adjustRest(by: $0, token: $1) },
                    onFinish: { model.finishRest(token: $0) }
                )
                .padding(.horizontal, 16)
                Button {
                    showPicker = true
                } label: {
                    Label("種目を追加", systemImage: "plus")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 52)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accentFilled)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.appDidBecomeActive() }
        }
    }

    // MARK: Exercise card

    private func exerciseCard(_ card: FreeWorkoutViewModel.ExerciseCard) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let superset = card.superset, superset.isFirst {
                supersetHeader(superset)
            }
            HStack {
                if let superset = card.superset {
                    // Same badge as the routine editor; never "D1"-like.
                    Text("\(superset.letter)\(superset.number)")
                        .font(.caption.weight(.heavy).monospacedDigit())
                        .foregroundStyle(AppTheme.onAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(AppTheme.accent))
                        .accessibilityLabel("スーパーセット \(superset.letter) の \(superset.number) 番目")
                }
                Text(card.title)
                    .font(.title3.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Menu {
                    if model.canLinkWithNext(card.id) {
                        Button { model.linkWithNext(card.id) } label: {
                            Label("次の種目とスーパーセット", systemImage: "link")
                        }
                    }
                    if card.superset != nil {
                        Button { model.ungroup(card.id) } label: {
                            Label("グループ解除", systemImage: "link.badge.plus")
                        }
                    }
                    if model.cards.count > 1 {
                        Button { model.moveBlock(of: card.id, by: -1) } label: {
                            Label(card.superset != nil ? "グループを上へ" : "上へ移動", systemImage: "arrow.up")
                        }
                        Button { model.moveBlock(of: card.id, by: 1) } label: {
                            Label(card.superset != nil ? "グループを下へ" : "下へ移動", systemImage: "arrow.down")
                        }
                    }
                    Button(role: .destructive) {
                        model.removeExercise(card.id)
                    } label: {
                        Label(card.canRemove ? "種目を削除" : "記録済みの種目は削除できません", systemImage: "trash")
                    }
                    .disabled(!card.canRemove)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("\(card.title)のメニュー")
            }
            if let superset = card.superset, !superset.isLast {
                // Inside a round there is no rest: only the last member's rest counts.
                Label("休憩なしで次の種目へ（グループ休憩は最後の種目で設定）", systemImage: "arrow.down")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                restMenu(card)
            }
            if let guideId = card.guideExerciseId {
                Button {
                    guideExerciseId = guideId
                } label: {
                    Label("フォームを見る", systemImage: "figure.strengthtraining.traditional")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.accent)
                .accessibilityLabel("\(card.title) のフォームを見る")
                .accessibilityIdentifier("freeWorkout.formGuide.\(guideId.rawValue)")
            }
            if let previous = card.previousText {
                Text("前回: \(previous)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !stacks {
            HStack {
                Text("セット").frame(width: 44, alignment: .leading)
                if card.acceptsWeight { Text("kg").frame(maxWidth: .infinity) }
                if card.tracksReps { Text("回").frame(maxWidth: .infinity) } else { Text("時間").frame(maxWidth: .infinity) }
                if card.tracksReps { Text("RIR").frame(width: SetRIRPicker.width) }
                Color.clear.frame(width: 44)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
            }

            ForEach(card.rows) { row in
                setRow(row, card: card)
                if model.selected == row.key {
                    editor(row, card: card)
                }
            }

            Button {
                model.addSet(to: card.id)
            } label: {
                Label("セットを追加", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppTheme.accent)
            .disabled(!card.canAddSet)

            // Only right after a working set or its drops: a drop always
            // drops from the working set above it.
            if model.canAddDrop(to: card.id) {
                Button {
                    model.addDrop(to: card.id)
                } label: {
                    Label("ドロップを追加", systemImage: "arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.accent)
                .accessibilityHint("直前のセットに続けて、重量を下げたセットを追加")
            }
        }
        .pulseGlass(level: .subtle, padding: 16)
        .overlay(alignment: .leading) {
            // The accent rail of the routine editor: the group's frame.
            if card.superset != nil {
                Rectangle().fill(AppTheme.accent).frame(width: 4).padding(.vertical, 6)
            }
        }
        .buttonStyle(.plain)
    }

    private func supersetHeader(_ superset: FreeWorkoutViewModel.SupersetBadge) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("スーパーセット \(superset.letter)", systemImage: "link")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(AppTheme.accent)
            Text(supersetProgressText(superset))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("freeWorkout.supersetHeader")
    }

    private func supersetProgressText(_ superset: FreeWorkoutViewModel.SupersetBadge) -> String {
        var parts: [String] = []
        if let round = superset.currentRound {
            parts.append("ラウンド \(round) / \(superset.rounds)")
        } else {
            parts.append("全 \(superset.rounds) ラウンド完了")
        }
        if let next = superset.nextText { parts.append("次: \(next)") }
        parts.append("ラウンド後の休憩 \(superset.restSeconds == 0 ? "なし" : "\(superset.restSeconds)秒")")
        return parts.joined(separator: " ・ ")
    }

    /// The exercise's rest for its next sets. Not the running rest: that one
    /// is changed only by ±15 on the timer.
    private func restMenu(_ card: FreeWorkoutViewModel.ExerciseCard) -> some View {
        let presets = FreeWorkoutSession.restPresets
        // A step from before the presets keeps its value, shown as chosen.
        let options = presets.contains(card.restSeconds) ? presets : (presets + [card.restSeconds]).sorted()
        return Menu {
            Picker("休憩時間", selection: Binding(
                get: { card.restSeconds },
                set: { model.setRestSeconds($0, for: card.id) }
            )) {
                ForEach(options, id: \.self) { seconds in
                    Text(Self.restName(seconds)).tag(seconds)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "timer")
                    .accessibilityHidden(true)
                Text("休憩 \(Self.restName(card.restSeconds))")
                    .monospacedDigit()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AppTheme.restAccent)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(Capsule().fill(AppTheme.restAccent.opacity(0.1)))
            .contentShape(Capsule())
        }
        .accessibilityLabel("\(card.title)の休憩時間")
        .accessibilityValue(Self.restName(card.restSeconds))
        .accessibilityHint("次のセットから使う休憩時間を変更")
        .accessibilityIdentifier("freeWorkout.restMenu")
    }

    static func restName(_ seconds: Int) -> String {
        seconds <= 0 ? "なし" : DateUtils.formatDuration(seconds: seconds)
    }

    /// Removes the row at once, or asks first when its drops would go too.
    private func requestRemoval(_ row: FreeWorkoutViewModel.SetRow) {
        if model.dropCount(after: row.ref) > 0 { pendingRemoval = row.ref } else { model.removeSet(row.ref) }
    }

    private func setRow(_ row: FreeWorkoutViewModel.SetRow, card: FreeWorkoutViewModel.ExerciseCard) -> some View {
        Group {
            if stacks {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        setNumber(row, card: card, text: row.label.text)
                        if let values = compactValues(row, card: card) {
                            Text(values)
                                .font(.body.monospacedDigit())
                        }
                        if model.acceptsRepsInReserve(row.key) {
                            SetRIRPicker(value: row.repsInReserve) { model.setRepsInReserve($0, for: row.ref) }
                        }
                    }
                    Spacer(minLength: 4)
                    completionButton(row, card: card)
                }
            } else {
                wideSetRow(row, card: card)
            }
        }
        .padding(.horizontal, 6)
        // A drop sits inside its set's group: a thin ice line, indented.
        .padding(.leading, row.setType == .drop ? 12 : 0)
        .overlay(alignment: .leading) {
            if row.setType == .drop {
                Capsule().fill(AppTheme.restAccent.opacity(0.7)).frame(width: 3).padding(.vertical, 4).padding(.leading, 4)
                    .accessibilityHidden(true)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(model.selected == row.key ? AppTheme.accentSoft : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture { model.select(row.key) }
        .contextMenu {
            Button("スキップ") { model.skip(row.ref) }
            Button("セットを削除", role: .destructive) { requestRemoval(row) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowLabel(row, card: card))
        .accessibilityAction(named: "編集") { model.select(row.key) }
        .accessibilityAction(named: "スキップ") { model.skip(row.ref) }
        .accessibilityAction(named: "セットを削除") { requestRemoval(row) }
        .accessibilityActions {
            // The row reads as one element, so the picker inside it is
            // reached through these actions instead.
            if model.acceptsRepsInReserve(row.key) {
                ForEach(SetRIRPicker.options, id: \.self) { value in
                    Button(SetRIRPicker.spokenText(value)) { model.setRepsInReserve(value, for: row.ref) }
                }
            }
            if model.acceptsSetType(row.key) {
                let other: WorkoutSetType = row.setType == .warmup ? .working : .warmup
                Button(other == .warmup ? "ウォームアップにする" : "通常セットにする") {
                    model.setSetType(other, for: row.identity, at: row.key)
                }
            }
        }
    }

    /// "セット3" / "ウォームアップセット", for button labels. Working-only rows
    /// read exactly as before.
    private func setName(_ row: FreeWorkoutViewModel.SetRow) -> String {
        switch row.label {
        case .warmup: return "ウォームアップセット"
        case let .working(number): return "セット\(number)"
        case let .drop(set, number): return set > 0 ? "セット\(set)のドロップ\(number)" : "ドロップ\(number)"
        }
    }

    /// The row's number: "W" for a warm-up (a word, not only a color), and a
    /// menu to change the kind where the row has one. The action is bound to
    /// the row as rendered — its identity and key — so a menu left open while
    /// rows move never changes another row.
    @ViewBuilder
    private func setNumber(_ row: FreeWorkoutViewModel.SetRow, card: FreeWorkoutViewModel.ExerciseCard, text: String) -> some View {
        let label = Text(text)
            .font(.body.weight(.semibold).monospacedDigit())
            .foregroundStyle(row.setType == .warmup ? AppTheme.warning : .primary)
        if model.acceptsSetType(row.key) {
            Menu {
                setTypePicker(row)
            } label: {
                label.frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
        } else {
            label
        }
    }

    private func setTypePicker(_ row: FreeWorkoutViewModel.SetRow) -> some View {
        Picker("セットの種類", selection: Binding(
            get: { row.setType },
            set: { model.setSetType($0, for: row.identity, at: row.key) }
        )) {
            Text(Self.setTypeName(.working)).tag(WorkoutSetType.working)
            Text(Self.setTypeName(.warmup)).tag(WorkoutSetType.warmup)
        }
    }

    static func setTypeName(_ setType: WorkoutSetType) -> String {
        switch setType {
        case .warmup: return "ウォームアップ"
        case .working: return "通常セット"
        case .drop: return "ドロップ"
        }
    }

    private func compactValues(_ row: FreeWorkoutViewModel.SetRow, card: FreeWorkoutViewModel.ExerciseCard) -> String? {
        let reps: String? = card.tracksReps ? "\(row.reps) 回" : row.duration.displayText
        guard card.acceptsWeight else { return reps }
        let weight = row.weightKg.map { "\(SetWeight.number($0)) kg" } ?? "– kg"
        return reps.map { "\(weight) × \($0)" } ?? weight
    }

    private func completionButton(_ row: FreeWorkoutViewModel.SetRow, card: FreeWorkoutViewModel.ExerciseCard) -> some View {
        Button {
            // A timed row without a valid duration opens its editor, where
            // the reason is shown, instead of doing nothing.
            if row.state == .done || row.durationIssue(tracksReps: card.tracksReps) != nil {
                if model.selected != row.key { model.select(row.key) }
            } else {
                model.complete(row.ref)
            }
        } label: {
            Image(systemName: icon(for: row.state))
                .font(.title2)
                .foregroundStyle(row.state == .done ? AppTheme.success : .secondary)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(row.state == .done ? "\(setName(row))は完了済み" : "\(setName(row))を完了")
    }

    private func wideSetRow(_ row: FreeWorkoutViewModel.SetRow, card: FreeWorkoutViewModel.ExerciseCard) -> some View {
        HStack {
            setNumber(row, card: card, text: row.label.shortText)
                .frame(width: 44, alignment: .leading)
            if card.acceptsWeight {
                Text(row.weightKg.map(SetWeight.number) ?? "–")
                    .font(.body.monospacedDigit())
                    .frame(maxWidth: .infinity)
            }
            if card.tracksReps {
                Text("\(row.reps)")
                    .font(.body.monospacedDigit())
                    .frame(maxWidth: .infinity)
            } else {
                Text(row.duration.issue == .empty ? "–" : row.duration.displayText)
                    .font(.body.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity)
            }
            if card.tracksReps {
                if model.acceptsRepsInReserve(row.key) {
                    SetRIRPicker(value: row.repsInReserve) { model.setRepsInReserve($0, for: row.ref) }
                        .frame(width: SetRIRPicker.width)
                } else {
                    Color.clear.frame(width: SetRIRPicker.width, height: 1)
                }
            }
            completionButton(row, card: card)
        }
        .frame(minHeight: 44)
    }

    private func editor(_ row: FreeWorkoutViewModel.SetRow, card: FreeWorkoutViewModel.ExerciseCard) -> some View {
        VStack(spacing: 10) {
            if model.acceptsSetType(row.key) {
                Menu {
                    setTypePicker(row)
                } label: {
                    HStack {
                        Text("セットの種類")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(Self.setTypeName(row.setType))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(row.setType == .warmup ? AppTheme.warning : AppTheme.accent)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("セットの種類")
                .accessibilityValue(Self.setTypeName(row.setType))
                .accessibilityIdentifier("freeWorkout.setTypeMenu")
            }
            if card.acceptsWeight {
                stepper(
                    value: row.weightKg.map { "\(SetWeight.number($0)) kg" } ?? "重量なし",
                    minus: ("−2.5", "2.5キログラム減らす", { model.adjustWeight(by: -2.5, for: row.ref) }),
                    plus: ("+2.5", "2.5キログラム増やす", { model.adjustWeight(by: 2.5, for: row.ref) }),
                    valueLabel: "重量 \(row.weightKg.map(SetWeight.number) ?? "未入力")キログラム",
                    onTapValue: {
                        entryText = row.weightKg.map(SetWeight.number) ?? ""
                        weightEntry = row.ref
                    }
                )
                if row.state == .draft {
                    // Small and secondary: most sets never need it.
                    Button {
                        plateEntry = (row.ref, card.title, row.weightKg)
                    } label: {
                        Label("プレート計算", systemImage: "circle.grid.2x1")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("freeWorkout.plateCalculator")
                }
            }
            if card.tracksReps {
                stepper(
                    value: "\(row.reps) 回",
                    minus: ("−1", "1回減らす", { model.adjustReps(by: -1, for: row.ref) }),
                    plus: ("+1", "1回増やす", { model.adjustReps(by: 1, for: row.ref) }),
                    valueLabel: "回数 \(row.reps)回",
                    onTapValue: {
                        entryText = "\(row.reps)"
                        repsEntry = row.ref
                    }
                )
            }
            if !card.tracksReps {
                SetDurationEditor(entry: row.duration) { model.setDuration($0, for: row.ref) }
            }
            let actions = stacks
                ? AnyLayout(VStackLayout(spacing: 8))
                : AnyLayout(HStackLayout(spacing: 10))
            actions {
                if row.state != .done {
                    Button {
                        model.complete(row.ref)
                    } label: {
                        Label("完了", systemImage: "checkmark")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accentFilled)
                    .disabled(row.durationIssue(tracksReps: card.tracksReps) != nil)
                    .accessibilityLabel("\(setName(row))を完了")
                }
                if row.state == .draft {
                    Button {
                        model.skip(row.ref)
                    } label: {
                        Text("スキップ").frame(maxWidth: stacks ? .infinity : nil, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
                Button(role: .destructive) {
                    requestRemoval(row)
                } label: {
                    Group {
                        if stacks { Label("セットを削除", systemImage: "trash") } else { Image(systemName: "trash") }
                    }
                    .frame(maxWidth: stacks ? .infinity : nil, minHeight: 44)
                    .frame(minWidth: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("\(setName(row))を削除")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AppTheme.overlay(0.04)))
    }

    private func stepper(
        value: String,
        minus: (String, String, () -> Void),
        plus: (String, String, () -> Void),
        valueLabel: String,
        onTapValue: @escaping () -> Void
    ) -> some View {
        let valueButton = Button(action: onTapValue) {
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .lineLimit(stacks ? nil : 1)
                .minimumScaleFactor(stacks ? 1 : 0.6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(valueLabel)
        .accessibilityHint("タップして入力")
        return Group {
            if stacks {
                VStack(spacing: 8) {
                    valueButton
                    HStack(spacing: 10) {
                        stepButton(minus.0, label: minus.1, action: minus.2)
                        stepButton(plus.0, label: plus.1, action: plus.2)
                    }
                }
            } else {
                HStack(spacing: 10) {
                    stepButton(minus.0, label: minus.1, action: minus.2)
                    valueButton
                    stepButton(plus.0, label: plus.1, action: plus.2)
                }
            }
        }
    }

    private func stepButton(_ title: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 12)
                .frame(maxWidth: stacks ? .infinity : nil, minHeight: 44)
                .frame(minWidth: 64)
                .foregroundStyle(AppTheme.accent)
                .background(Capsule().fill(AppTheme.overlay(0.055)))
                .overlay(Capsule().strokeBorder(AppTheme.separator.opacity(0.45), lineWidth: 1))
        }
        .accessibilityLabel(label)
    }

    private func icon(for state: FreeWorkoutViewModel.SetRow.State) -> String {
        switch state {
        case .done: return "checkmark.circle.fill"
        case .skipped: return "forward.circle"
        case .draft: return "circle"
        }
    }

    private func rowLabel(_ row: FreeWorkoutViewModel.SetRow, card: FreeWorkoutViewModel.ExerciseCard) -> String {
        var parts = [row.label.spokenText]
        if card.acceptsWeight { parts.append(row.weightKg.map { "\(SetWeight.number($0))キログラム" } ?? "重量未入力") }
        if card.tracksReps {
            parts.append("\(row.reps)回")
        } else {
            parts.append(row.duration.issue == .empty ? "時間未入力" : row.duration.displayText)
        }
        if model.acceptsRepsInReserve(row.key) { parts.append(SetRIRPicker.spokenText(row.repsInReserve)) }
        switch row.state {
        case .done: parts.append("完了")
        case .skipped: parts.append("スキップ")
        case .draft: parts.append("未記録")
        }
        return parts.joined(separator: "、")
    }

    private func entryBinding(_ key: Binding<FreeWorkoutViewModel.RowRef?>) -> Binding<Bool> {
        Binding(get: { key.wrappedValue != nil }, set: { if !$0 { key.wrappedValue = nil } })
    }
}

/// Reps-in-reserve chip for a done rep-counted set, shared by the Runner and
/// Free Workout: one tap opens the values, one more picks. Secondary to the
/// set's weight and reps, so it stays small and neutral. The values are the
/// domain's (`RepsInReserve.range`); nothing is validated here.
struct SetRIRPicker: View {
    let value: Int?
    let onChange: (Int?) -> Void

    static let width: CGFloat = 76
    /// 未入力, then 0...4.
    static let options: [Int?] = [nil] + RepsInReserve.range.map { Optional($0) }

    // A value outside the range (restored from sync as sent) is shown as
    // unset, never as a value the picker offers.
    static func text(_ value: Int?) -> String {
        guard let value, RepsInReserve.isValid(value) else { return "RIR –" }
        return value == RepsInReserve.range.upperBound ? "RIR \(value)+" : "RIR \(value)"
    }

    static func spokenText(_ value: Int?) -> String {
        guard let value, RepsInReserve.isValid(value) else { return "RIR 未入力" }
        return value == RepsInReserve.range.upperBound ? "RIR \(value)以上" : "RIR \(value)"
    }

    var body: some View {
        Menu {
            ForEach(Self.options, id: \.self) { option in
                Button {
                    if option != value { onChange(option) }
                } label: {
                    if option == value {
                        Label(Self.menuText(option), systemImage: "checkmark")
                    } else {
                        Text(Self.menuText(option))
                    }
                }
                .accessibilityLabel(Self.spokenText(option))
            }
        } label: {
            Text(Self.text(value))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(value == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .padding(.horizontal, 10)
                .frame(minWidth: 64, minHeight: 44)
                .background(Capsule().fill(AppTheme.overlay(0.055)))
                .overlay(Capsule().strokeBorder(AppTheme.separator.opacity(0.45), lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.spokenText(value))
        .accessibilityHint("タップしてあと何回できたか（RIR）を選択")
    }

    private static func menuText(_ value: Int?) -> String {
        guard let value else { return "未入力" }
        return value == RepsInReserve.range.upperBound ? "\(value)+（4回以上）" : "\(value)"
    }
}

/// Minutes-and-seconds editor for a timed set, shared by the Runner and Free
/// Workout: −1分 / value / +1分, the value tappable for exact entry. The
/// entry is passed back as typed; when it cannot be completed the reason is
/// shown under it, so a disabled Complete is never unexplained.
struct SetDurationEditor: View {
    let entry: DurationEntry
    let onChange: (DurationEntry) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isEntering = false
    @State private var minutesText = ""
    @State private var secondsText = ""

    var body: some View {
        let stacks = dynamicTypeSize.isAccessibilitySize
        VStack(spacing: 6) {
            if stacks {
                VStack(spacing: 8) {
                    valueButton(stacks: true)
                    HStack(spacing: 10) {
                        stepButton(-1, stacks: true)
                        stepButton(1, stacks: true)
                    }
                }
            } else {
                HStack(spacing: 10) {
                    stepButton(-1, stacks: false)
                    valueButton(stacks: false)
                    stepButton(1, stacks: false)
                }
            }
            if let issue = entry.issue {
                Text(issue.message)
                    .font(.caption)
                    .foregroundStyle(issue == .empty ? AnyShapeStyle(.secondary) : AnyShapeStyle(AppTheme.warning))
                    .multilineTextAlignment(.center)
            }
        }
        .alert("時間", isPresented: $isEntering) {
            TextField("分", text: $minutesText).keyboardType(.numberPad)
            TextField("秒（0〜59）", text: $secondsText).keyboardType(.numberPad)
            Button("設定") { onChange(DurationEntry(minutes: minutesText, seconds: secondsText)) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("このセットを行った時間です。秒は0〜59で入力します。")
        }
    }

    private func valueButton(stacks: Bool) -> some View {
        Button {
            minutesText = entry.minutes
            secondsText = entry.seconds
            isEntering = true
        } label: {
            Text(entry.displayText)
                .font(.title3.weight(.bold).monospacedDigit())
                .lineLimit(stacks ? nil : 1)
                .minimumScaleFactor(stacks ? 1 : 0.6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.issue == .empty ? "時間 未入力" : "時間 \(entry.displayText)")
        .accessibilityHint("タップして分と秒を入力")
    }

    private func stepButton(_ delta: Int, stacks: Bool) -> some View {
        Button {
            onChange(entry.adjustingMinutes(by: delta))
        } label: {
            Text(delta < 0 ? "−1分" : "+1分")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 12)
                .frame(maxWidth: stacks ? .infinity : nil, minHeight: 44)
                .frame(minWidth: 64)
                .foregroundStyle(AppTheme.accent)
                .background(Capsule().fill(AppTheme.overlay(0.055)))
                .overlay(Capsule().strokeBorder(AppTheme.separator.opacity(0.45), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(delta < 0 ? "1分減らす" : "1分増やす")
    }
}

/// "＋ 種目を追加": every catalogue exercise plus this user's custom
/// machines, searchable. `ExerciseLibraryView` is a read-only Form Guide
/// index (guided exercises only), so it is not reused as is; its search rule
/// is.
struct FreeWorkoutExercisePicker: View {
    let onSelectExercise: (Exercise) -> Void
    let onSelectCustom: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Query(sort: \CustomMachine.displayName) private var customMachines: [CustomMachine]
    @State private var searchText = ""

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var exercises: [Exercise] {
        guard !query.isEmpty else { return ExerciseLibrary.all }
        return ExerciseLibrary.all.filter { exercise in
            exercise.displayName.localizedCaseInsensitiveContains(query)
                || exercise.aliases.contains(where: { $0.localizedCaseInsensitiveContains(query) })
                || exercise.bodyParts.contains(where: { $0.displayName.localizedCaseInsensitiveContains(query) })
        }
    }

    private var customs: [CustomMachine] {
        customMachines.filter { $0.isAvailable && (query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
            List {
                // A plain field, not `.searchable`: in this pushed screen an
                // active search bar outlived the pop and hid the workout's
                // toolbar.
                TextField("種目名・部位で検索", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .accessibilityLabel("種目を検索")
                if !customs.isEmpty {
                    Section("カスタム") {
                        ForEach(customs) { machine in
                            row(machine.displayName, detail: "カスタム") {
                                onSelectCustom(machine.displayName)
                            }
                        }
                    }
                }
                Section("種目") {
                    ForEach(exercises) { exercise in
                        row(exercise.displayName, detail: exercise.bodyParts.map(\.displayName).joined(separator: "・")) {
                            onSelectExercise(exercise)
                        }
                    }
                }
            }
            .overlay {
                if exercises.isEmpty && customs.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("種目を追加")
            .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityHint("この種目を追加")
    }
}


/// The running rest, above 「種目を追加」: compact by default — a small ring,
/// the time left, −15 / +15 / 終了 — and, tapped, the full dial.
///
/// Not modal — the workout stays fully usable. It observes the rest timer on
/// its own and redraws only itself once a second, from the deadline; the
/// workout's rows are never rebuilt or refetched for it. Each button carries
/// the token of the rest it was drawn for.
struct FreeWorkoutRestBar: View {
    @ObservedObject var store: RestTimerStore
    let sessionId: UUID
    let stacks: Bool
    let onAdjust: (Int, UUID) -> Void
    let onFinish: (UUID) -> Void

    @State private var expanded = false
    /// How far the finger has pulled the bar; display only, never the rest.
    @State private var dragOffset: CGFloat = 0
    /// Set once a touch has moved far enough to be a drag. Every button here
    /// checks it, so a drag that began on one is never also a tap.
    @State private var isDragging = false
    @State private var lastDragEnd = Date.distantPast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let rest = store.activeRest(for: sessionId) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = rest.countdown.remainingSeconds(now: context.date)
                    if seconds > 0 {
                        let fraction = rest.countdown.fractionRemaining(now: context.date)
                        if expanded {
                            expandedContent(rest: rest, seconds: seconds, fraction: fraction)
                        } else {
                            content(rest: rest, seconds: seconds, fraction: fraction)
                        }
                    }
                }
                .offset(y: dragOffset)
                // Simultaneous, so the buttons keep their own taps and
                // accessibility; `tap(_:)` drops a tap that was really a drag.
                .simultaneousGesture(resizeDrag)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // A new rest opens compact again.
        .onChange(of: store.rest?.token) { _, _ in
            expanded = false
            dragOffset = 0
            isDragging = false
        }
    }

    /// A button's action, skipped when its touch turned into a drag: the
    /// drag's end and the button's release can arrive in either order.
    private func tap(_ action: @escaping () -> Void) -> () -> Void {
        {
            guard !isDragging, Date().timeIntervalSince(lastDragEnd) > 0.3 else { return }
            action()
        }
    }

    private func setExpanded(_ value: Bool) {
        withAnimation(reduceMotion ? nil : .snappy) {
            expanded = value
            dragOffset = 0
        }
    }

    /// Down collapses the dial, up expands the bar; only the size changes.
    /// Mostly-horizontal drags are ignored, and a short or slow one springs back.
    private var resizeDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                isDragging = true
                let t = value.translation
                guard !reduceMotion, abs(t.height) > abs(t.width) else {
                    dragOffset = 0
                    return
                }
                // Follow toward the allowed direction; resist the other way.
                dragOffset = expanded
                    ? (t.height > 0 ? t.height : t.height * 0.15)
                    : (t.height < 0 ? t.height * 0.35 : t.height * 0.15)
            }
            .onEnded { value in
                let t = value.translation
                let predicted = value.predictedEndTranslation.height
                isDragging = false
                lastDragEnd = Date()
                let vertical = abs(t.height) > abs(t.width)
                // A flick counts only once the finger has really moved.
                if vertical, expanded, t.height > 80 || (t.height > 24 && predicted > 180) {
                    setExpanded(false)
                } else if vertical, !expanded, t.height < -40 || (t.height < -24 && predicted < -120) {
                    setExpanded(true)
                } else {
                    setExpanded(expanded)
                }
            }
    }

    private func content(rest: RestTimerStore.Rest, seconds: Int, fraction: Double) -> some View {
        let layout = stacks ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Button(action: tap { setExpanded(true) }) {
                HStack(spacing: 10) {
                    RestTimerDial(fraction: fraction, timeText: "", diameter: 34, compact: true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("休憩中")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(DateUtils.formatDuration(seconds: seconds))
                            .font(.title3.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("残り休憩時間")
            .accessibilityValue(SetDuration.text(seconds))
            .accessibilityHint("タイマーを大きく表示")
            .accessibilityIdentifier("freeWorkout.restTime")
            if !stacks { Spacer(minLength: 4) }
            HStack(spacing: 8) {
                button("−15秒", label: "休憩を15秒短縮") { onAdjust(-15, rest.token) }
                button("+15秒", label: "休憩を15秒延長") { onAdjust(15, rest.token) }
                button("終了", label: "休憩を終了") { onFinish(rest.token) }
            }
        }
        // Full width when stacked too: without the row's Spacer the bar
        // would shrink to its content and squeeze the buttons.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(AppTheme.restInstrument))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(AppTheme.restIce.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("freeWorkout.restBar")
        // The bar is a dark instrument in both appearances: its secondary
        // text and ice controls must resolve against the dark palette.
        .environment(\.colorScheme, .dark)
    }

    /// The full dial, still above 「種目を追加」 and still not modal.
    private func expandedContent(rest: RestTimerStore.Rest, seconds: Int, fraction: Double) -> some View {
        VStack(spacing: 14) {
            // Shows the dial can be pulled down; the chevron stays for VoiceOver.
            Capsule()
                .fill(Color.white.opacity(0.3))
                .frame(width: 36, height: 5)
                .padding(.bottom, -8)
                .accessibilityHidden(true)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("休憩中")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if !rest.exerciseTitle.isEmpty {
                        Text(rest.exerciseTitle)
                            .font(.headline)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Button(action: tap { setExpanded(false) }) {
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("タイマーを小さく表示")
            }
            RestTimerDial(
                fraction: fraction,
                timeText: DateUtils.formatDuration(seconds: seconds),
                caption: "残り",
                diameter: stacks ? 200 : 230
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("残り休憩時間")
            .accessibilityValue(SetDuration.text(seconds))
            .accessibilityIdentifier("freeWorkout.restTime")
            Text(Self.restSummary(rest.countdown))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                button("−15秒", label: "休憩を15秒短縮") { onAdjust(-15, rest.token) }
                button("+15秒", label: "休憩を15秒延長") { onAdjust(15, rest.token) }
                button("終了", label: "休憩を終了") { onFinish(rest.token) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 16)
        // Opaque: the rows scrolled behind must not show through the dial.
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(AppTheme.restInstrument))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(AppTheme.restIce.opacity(0.3), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("freeWorkout.restBar")
        // The bar is a dark instrument in both appearances: its secondary
        // text and ice controls must resolve against the dark palette.
        .environment(\.colorScheme, .dark)
    }

    /// This rest's own time, kept apart from the exercise's setting: ±15
    /// changes only this rest, 「休憩」 on the exercise only the next ones.
    static func restSummary(_ countdown: RestCountdown) -> String {
        let total = Int(countdown.deadline.timeIntervalSince(countdown.startedAt).rounded())
        let start = Int(countdown.initialDuration)
        let base = "この休憩 \(DateUtils.formatDuration(seconds: start))"
        guard total != start else { return base }
        let delta = total - start
        return base + "（\(delta > 0 ? "+" : "−")\(SetDuration.text(abs(delta)))）"
    }

    private func button(_ title: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: tap(action)) {
            Text(title)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .frame(minWidth: 52, minHeight: 44)
                .foregroundStyle(AppTheme.iceLight)
                .background(Capsule().fill(AppTheme.overlay(0.06)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
