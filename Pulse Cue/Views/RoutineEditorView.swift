//
//  RoutineEditorView.swift
//  Pulse Cue
//
//  Start-ready routine detail and editor.
//

import SwiftUI
import SwiftData

struct RoutineEditorView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var settings: SettingsStore
    @Bindable var routine: Routine
    @Query private var steps: [Step]

    private let onStart: ((Routine) -> Void)?
    @State private var restStore = RoutineRestPreferenceStore()
    @State private var editMode: EditMode = .inactive
    @State private var showExercisePicker = false

    init(routine: Routine, onStart: ((Routine) -> Void)? = nil) {
        self._routine = Bindable(wrappedValue: routine)
        self.onStart = onStart
        let routineId = routine.id
        self._steps = Query(
            filter: #Predicate<Step> { $0.routineId == routineId },
            sort: [SortDescriptor(\Step.order, order: .forward)]
        )
    }

    var body: some View {
        ZStack {
            PulseAtmosphericBackground().ignoresSafeArea()
            List {
                overviewSection
                restSection
                exercisesSection
            }
            .environment(\.editMode, $editMode)
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("ルーティン詳細")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(editMode.isEditing ? "完了" : "並び替え") {
                    withAnimation {
                        editMode = editMode.isEditing ? .inactive : .active
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let onStart {
                startBar(onStart: onStart)
            }
        }
        // Same picker as the free workout, so a routine step carries the
        // catalogue's stable id and history, progress, PRs, weight
        // suggestions and the form guide all resolve to the same exercise.
        // A sheet with its own stack, not a push: this editor is itself pushed
        // by a view-based NavigationLink, and a nested navigationDestination
        // there never presented and left the app busy.
        .sheet(isPresented: $showExercisePicker) {
            NavigationStack {
                FreeWorkoutExercisePicker(
                    onSelectExercise: { addStep(title: $0.displayName, exerciseId: $0.id.rawValue) },
                    onSelectCustom: { addStep(title: $0) }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("閉じる") { showExercisePicker = false }
                    }
                }
            }
        }
        .onAppear(perform: materializeEffectiveRest)
        .onChange(of: settings.defaultRestSeconds) { _, _ in
            materializeEffectiveRest()
        }
        .onDisappear(perform: commitName)
    }

    private var overviewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("ルーティン名")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("ルーティン名を入力", text: $routine.name)
                    .font(.title3.weight(.bold))
                    .textInputAutocapitalization(.sentences)
                    .onChange(of: routine.name) { _, _ in markRoutineUpdated() }
            }
            .padding(.vertical, 6)
            .listRowBackground(rowBackground)
        } header: {
            PulseSectionHeader("基本情報", icon: "list.bullet.rectangle")
        } footer: {
            Text("カードから直接開始することも、この画面で内容を調整してから開始することもできます。")
        }
    }

    private var restSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("標準の休憩", systemImage: "timer")
                        .font(.headline)
                    Spacer()
                    Text(restText(routineDefaultRest))
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(AppTheme.accent)
                }
                Stepper(value: routineRestBinding, in: 0...600, step: 5) {
                    Text("ルーティン全体に適用")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("ルーティン標準休憩")
                .accessibilityValue(restText(routineDefaultRest))

                Button {
                    useAppDefaultRest()
                } label: {
                    Label("アプリ標準を使用（\(restText(settings.defaultRestSeconds))）", systemImage: "arrow.uturn.backward.circle")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(AppTheme.accent)
            }
            .padding(.vertical, 6)
            .listRowBackground(rowBackground)
        } header: {
            PulseSectionHeader("休憩設定", icon: "clock.arrow.circlepath")
        } footer: {
            Text("アプリ初期値は\(restText(settings.defaultRestSeconds))です。種目ごとに個別の休憩へ変更できます。")
        }
    }

    private var exercisesSection: some View {
        Section {
            if steps.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "dumbbell")
                        .font(.title2)
                        .foregroundStyle(AppTheme.accent)
                    Text("種目がまだありません")
                        .font(.headline)
                    Text("種目を追加して、セット・回数・休憩を設定してください。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .listRowBackground(rowBackground)
            }

            ForEach(steps, id: \.id) { step in
                let superset = supersetRoles[step.id]
                RoutineStepEditorCard(
                    step: step,
                    routineDefaultRest: routineDefaultRest,
                    overrideRest: restStore.stepOverride(for: step.id),
                    superset: superset,
                    onRestModeChanged: { override in
                        applyRestOverride(override, to: step)
                    },
                    onChanged: markRoutineUpdated,
                    onWarmupChanged: {
                        // A warm-up exercise leaves its superset.
                        SupersetEditing.normalize(steps)
                    }
                )
                .listRowBackground(
                    rowBackground.overlay(alignment: .leading) {
                        // One accent rail runs down every member: the group's frame.
                        if superset != nil {
                            Rectangle().fill(AppTheme.accent).frame(width: 4)
                        }
                    }
                )
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    if let groupId = step.supersetGroupId, superset != nil {
                        Button { ungroup(groupId) } label: {
                            Label("グループ解除", systemImage: "link.badge.plus")
                        }
                        .tint(.gray)
                    }
                    if SupersetEditing.canLinkWithNext(step, in: steps) {
                        Button { linkWithNext(step) } label: {
                            Label("次の種目とスーパーセット", systemImage: "link")
                        }
                        .tint(AppTheme.accentFilled)
                    }
                }
                .contextMenu {
                    if SupersetEditing.canLinkWithNext(step, in: steps) {
                        Button { linkWithNext(step) } label: {
                            Label("次の種目とスーパーセット", systemImage: "link")
                        }
                    }
                    if let groupId = step.supersetGroupId, superset != nil {
                        Button { ungroup(groupId) } label: {
                            Label("グループ解除", systemImage: "link.badge.plus")
                        }
                    }
                    Button { moveBlock(of: step, by: -1) } label: {
                        Label(superset != nil ? "グループを上へ" : "上へ移動", systemImage: "arrow.up")
                    }
                    Button { moveBlock(of: step, by: 1) } label: {
                        Label(superset != nil ? "グループを下へ" : "下へ移動", systemImage: "arrow.down")
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) { deleteStep(step) } label: {
                        Label("削除", systemImage: "trash")
                    }
                    Button { duplicateStep(step) } label: {
                        Label("複製", systemImage: "doc.on.doc")
                    }
                    .tint(.blue)
                }
            }
            .onMove(perform: moveSteps)
            .onDelete(perform: deleteSteps)

            Button {
                showExercisePicker = true
            } label: {
                Label("種目を追加", systemImage: "plus.circle.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .tint(AppTheme.accent)
            .listRowBackground(rowBackground)
            .accessibilityIdentifier("routineEditor.addExercise")

            Button {
                addStep(title: "新しい種目")
            } label: {
                Label("名前を入力して追加", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .tint(AppTheme.accent)
            .listRowBackground(rowBackground)
            .accessibilityIdentifier("routineEditor.addCustomExercise")
        } header: {
            PulseSectionHeader("種目と順番", icon: "dumbbell")
        } footer: {
            Text("右上の「並び替え」で順番を変更し、左スワイプで複製・削除できます。右スワイプで次の種目とスーパーセットにできます（長押しでグループごと移動）。ウォームアップ種目はスーパーセットにできません。")
        }
    }

    private func startBar(onStart: @escaping (Routine) -> Void) -> some View {
        Button {
            prepareRestPreferences()
            materializeEffectiveRest()
            commitName()
            try? modelContext.save()
            onStart(routine)
        } label: {
            Label("この内容で開始", systemImage: "play.fill")
                .font(.headline.weight(.bold))
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(.white)
                .background(
                    PulseGlassPlate(level: .functional, focused: true, cornerRadius: 18)
                        .overlay {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(AppTheme.accentFilled.opacity(steps.isEmpty ? 0.28 : 0.82))
                        }
                )
        }
        .buttonStyle(.plain)
        .disabled(steps.isEmpty)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var rowBackground: Color { AppTheme.surfaceCard }

    private var routineDefaultRest: Int {
        restStore.routineDefault(for: routine.id, appDefault: settings.defaultRestSeconds)
    }

    private var routineRestBinding: Binding<Int> {
        Binding(
            get: { routineDefaultRest },
            set: { newValue in
                let clamped = Step.clampRest(newValue)
                restStore.setRoutineDefault(clamped, for: routine.id)
                for step in steps where restStore.stepOverride(for: step.id) == nil {
                    step.restSeconds = clamped
                }
                markRoutineUpdated()
            }
        )
    }

    private func applyRestOverride(_ override: Int?, to step: Step) {
        if let override {
            let clamped = Step.clampRest(override)
            restStore.setStepOverride(clamped, for: step.id, routineID: routine.id)
            step.restSeconds = clamped
        } else {
            restStore.clearStepOverride(for: step.id)
            step.restSeconds = routineDefaultRest
        }
        markRoutineUpdated()
    }

    /// Each grouped step's letter and place, for valid (consecutive) groups.
    private var supersetRoles: [UUID: RoutineStepEditorCard.SupersetRole] {
        let letters = SupersetEditing.groupLetters(steps)
        var roles: [UUID: RoutineStepEditorCard.SupersetRole] = [:]
        for run in SupersetEditing.blocks(SupersetEditing.sorted(steps)) where run.count >= 2 {
            guard let groupId = run[0].supersetGroupId, let letter = letters[groupId] else { continue }
            for (index, member) in run.enumerated() {
                roles[member.id] = .init(letter: letter, number: index + 1, isFirst: index == 0, isLast: index == run.count - 1)
            }
        }
        return roles
    }

    private func linkWithNext(_ step: Step) {
        guard SupersetEditing.linkWithNext(step, in: steps) else { return }
        markRoutineUpdated()
    }

    private func ungroup(_ groupId: UUID) {
        SupersetEditing.ungroup(groupId, in: steps)
        markRoutineUpdated()
    }

    private func moveBlock(of step: Step, by offset: Int) {
        guard SupersetEditing.moveBlock(of: step, by: offset, in: steps) else { return }
        markRoutineUpdated()
    }

    private func addStep(title: String, exerciseId: String? = nil) {
        let newStep = Step(
            routineId: routine.id,
            order: steps.count,
            title: title,
            sets: 3,
            repsTarget: 10,
            restSeconds: routineDefaultRest,
            exerciseId: exerciseId
        )
        modelContext.insert(newStep)
        markRoutineUpdated()
    }

    private func deleteStep(_ step: Step) {
        restStore.removeMetadata(forSteps: [step.id])
        modelContext.delete(step)
        reindexSteps(excluding: [step.id])
        markRoutineUpdated()
    }

    private func deleteSteps(at offsets: IndexSet) {
        let removed = offsets.map { steps[$0] }
        restStore.removeMetadata(forSteps: removed.map(\.id))
        removed.forEach(modelContext.delete)
        reindexSteps(excluding: Set(removed.map(\.id)))
        markRoutineUpdated()
    }

    private func duplicateStep(_ step: Step) {
        for existing in steps where existing.order > step.order {
            existing.order += 1
        }
        let copy = step.duplicated(routineId: routine.id, order: step.order + 1)
        modelContext.insert(copy)
        if let override = restStore.stepOverride(for: step.id) {
            restStore.setStepOverride(override, for: copy.id, routineID: routine.id)
        }
        markRoutineUpdated()
    }

    private func moveSteps(from source: IndexSet, to destination: Int) {
        var updated = steps
        updated.move(fromOffsets: source, toOffset: destination)
        for (index, step) in updated.enumerated() { step.order = index }
        // A member dragged out of its group leaves it; never a split group.
        SupersetEditing.normalize(updated)
        markRoutineUpdated()
    }

    private func reindexSteps(excluding excludedIDs: Set<UUID> = []) {
        let sorted = steps.filter { !excludedIDs.contains($0.id) }.sorted { $0.order < $1.order }
        for (index, step) in sorted.enumerated() { step.order = index }
        // A group left with one member becomes a plain exercise.
        SupersetEditing.normalize(sorted)
    }

    private func commitName() {
        let trimmed = routine.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.isEmpty ? "無題" : trimmed
        guard routine.name != normalized else { return }
        routine.name = normalized
        markRoutineUpdated()
    }

    private func markRoutineUpdated() {
        routine.updatedAt = Date()
    }

    private func materializeEffectiveRest() {
        prepareRestPreferences()
        let routineRest = routineDefaultRest
        for step in steps {
            step.restSeconds = restStore.stepOverride(for: step.id) ?? routineRest
        }
    }

    private func prepareRestPreferences() {
        restStore.prepareRoutine(
            routine.id,
            existingStepRests: steps.sorted { $0.order < $1.order }.map { (id: $0.id, seconds: $0.restSeconds) },
            appDefault: settings.defaultRestSeconds
        )
    }

    private func useAppDefaultRest() {
        prepareRestPreferences()
        restStore.clearRoutineDefault(for: routine.id)
        for step in steps where restStore.stepOverride(for: step.id) == nil {
            step.restSeconds = settings.defaultRestSeconds
        }
        markRoutineUpdated()
    }

    private func restText(_ seconds: Int) -> String {
        seconds == 0 ? "なし" : "\(seconds)秒"
    }
}

private struct RoutineStepEditorCard: View {
    struct SupersetRole: Equatable {
        let letter: String
        let number: Int
        let isFirst: Bool
        let isLast: Bool
    }

    @Bindable var step: Step
    let routineDefaultRest: Int
    let overrideRest: Int?
    var superset: SupersetRole? = nil
    let onRestModeChanged: (Int?) -> Void
    let onChanged: () -> Void
    var onWarmupChanged: () -> Void = {}

    private var usesIndividualRest: Bool { overrideRest != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "line.3.horizontal")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                if let superset {
                    Text("\(superset.letter)\(superset.number)")
                        .font(.caption.weight(.heavy).monospacedDigit())
                        .foregroundStyle(AppTheme.onAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(AppTheme.accent))
                        .accessibilityLabel("スーパーセット \(superset.letter) の \(superset.number) 番目")
                }
                TextField("種目名", text: titleBinding)
                    .font(.headline.weight(.bold))
                if step.isWarmup {
                    Text("準備")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(AppTheme.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(AppTheme.accent.opacity(0.12)))
                }
            }

            if let superset, superset.isFirst {
                Label("スーパーセット \(superset.letter)", systemImage: "link")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(AppTheme.accent)
            }

            Toggle("ウォームアップ種目", isOn: warmupBinding)
                .font(.subheadline.weight(.semibold))
                .tint(AppTheme.accent)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { prescriptionControls }
                VStack(spacing: 10) { prescriptionControls }
            }

            if let superset, !superset.isLast {
                // Inside a round there is no rest: only the last member's rest counts.
                Label("休憩なしで次の種目へ（グループ休憩は最後の種目で設定）", systemImage: "arrow.down")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
            VStack(alignment: .leading, spacing: 10) {
                if superset != nil {
                    Text("グループ休憩（各ラウンドの後）")
                        .font(.subheadline.weight(.semibold))
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        restModeButton(title: "標準 \(restText(routineDefaultRest))", selected: !usesIndividualRest, useIndividual: false)
                        restModeButton(title: "個別に設定", selected: usesIndividualRest, useIndividual: true)
                    }
                    VStack(spacing: 8) {
                        restModeButton(title: "標準 \(restText(routineDefaultRest))", selected: !usesIndividualRest, useIndividual: false)
                        restModeButton(title: "個別に設定", selected: usesIndividualRest, useIndividual: true)
                    }
                }

                if usesIndividualRest {
                    Stepper(value: individualRestBinding, in: 0...600, step: 5) {
                        HStack {
                            Text("個別の休憩")
                            Spacer()
                            Text(restText(step.restSeconds))
                                .font(.body.monospacedDigit().weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                } else {
                    Label("ルーティン標準を使用", systemImage: "arrow.triangle.branch")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            }

            TextField("メモ（フォームや重量の目安など）", text: noteBinding, axis: .vertical)
                .font(.subheadline)
                .lineLimit(2...5)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var prescriptionControls: some View {
        compactStepper(title: "セット", value: setsBinding, range: 1...20)
        compactStepper(title: "回数", value: repsBinding, range: 1...50)
    }

    private func compactStepper(title: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        Stepper(value: value, in: range) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text("\(value.wrappedValue)").font(.headline.monospacedDigit())
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
    }

    private func restModeButton(title: String, selected: Bool, useIndividual: Bool) -> some View {
        Button {
            onRestModeChanged(useIndividual ? step.restSeconds : nil)
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(selected ? AppTheme.onAccent : Color.secondary)
                .background(
                    RoundedRectangle(cornerRadius: 11)
                        .fill(selected ? AppTheme.accent : Color.primary.opacity(0.06))
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var titleBinding: Binding<String> {
        Binding(get: { step.title }, set: { step.rename(to: $0); onChanged() })
    }
    private var setsBinding: Binding<Int> {
        Binding(get: { step.sets }, set: { step.sets = Step.clampSets($0); onChanged() })
    }
    private var repsBinding: Binding<Int> {
        Binding(get: { step.repsTarget }, set: { step.repsTarget = max(1, $0); onChanged() })
    }
    private var noteBinding: Binding<String> {
        Binding(get: { step.note }, set: { step.note = $0; onChanged() })
    }
    private var warmupBinding: Binding<Bool> {
        Binding(get: { step.isWarmup }, set: { step.isWarmup = $0; onWarmupChanged(); onChanged() })
    }
    private var individualRestBinding: Binding<Int> {
        Binding(
            get: { step.restSeconds },
            set: { onRestModeChanged(Step.clampRest($0)) }
        )
    }

    private func restText(_ seconds: Int) -> String {
        seconds == 0 ? "なし" : "\(seconds)秒"
    }
}
