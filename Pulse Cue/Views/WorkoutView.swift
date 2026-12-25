//
//  WorkoutView.swift
//  Pulse Cue
//
//  The routine library, as a section that can sit inside a larger screen.
//
//  It used to be the whole Training tab: opening トレーニング opened
//  「ルーティンを選択」. That answers a real question, just not the one people
//  arrive with — whether they are training today. `TrainingView` now owns the
//  tab and shows this beneath today's action.
//
//  Nothing about the routines themselves changed: same cards, same search,
//  same start / edit / duplicate / delete, same pin ordering.
//
//  The section is handed its routines rather than querying for them. Training
//  needs the same rows to answer whether there is anything to start, and two
//  `@Query`s over one entity is two answers waiting to differ — the whole
//  point of `RoutineLibrary` being a single rule. Steps stay here: nothing
//  above this section reads them.
//

import SwiftUI
import SwiftData

/// The standalone routine screen, kept for the visual QA harness.
///
/// Owns the query the embedded case gets from `TrainingView`. Same descriptor,
/// deliberately: the library is the same library wherever it is shown.
struct WorkoutView: View {
    @Query(sort: [SortDescriptor(\Routine.updatedAt, order: .reverse)])
    private var routines: [Routine]

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [AppTheme.deepSpace.opacity(0.95), AppTheme.screenBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            ScrollView {
                RoutineLibrarySection(routines: routines)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 96)
            }
        }
        .navigationTitle("ルーティンを選択")
        .navigationBarTitleDisplayMode(.inline)
        .pulsePreferredColorScheme()
    }
}

struct RoutineLibrarySection: View {
    /// Every routine, newest first — the owner's query, passed in. Unfiltered
    /// on purpose: `savedRoutines` applies `RoutineLibrary.startable`, and a
    /// caller that pre-filtered would be deciding that rule for itself.
    let routines: [Routine]

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject var runnerViewModel: RunnerViewModel

    @Query private var allSteps: [Step]

    @State private var searchText = ""
    @State private var editorRoutine: Routine?
    @State private var routinePendingStartAfterEditorDismissal: Routine?
    @State private var routinePendingDeletion: Routine?
    @State private var orderStore = RoutineOrderStore()
    @State private var restStore = RoutineRestPreferenceStore()

    var body: some View {
        LazyVStack(spacing: 14) {
            searchBar
            routineContent
            // Hidden while the library is empty: the empty-state card above
            // already offers creation, and showing the same action twice in
            // one section — the second time as a filled control — is what put
            // three create buttons on an empty Training root.
            if !savedRoutines.isEmpty {
                HStack {
                    Spacer()
                    createButton
                }
                .padding(.top, 4)
            }
        }
        .sheet(item: $editorRoutine, onDismiss: startPendingRoutine) { routine in
            NavigationStack {
                RoutineEditorView(routine: routine, onStart: requestStartFromEditor)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("閉じる") { editorRoutine = nil }
                        }
                    }
            }
        }
        .alert(
            "ルーティンを削除しますか？",
            isPresented: Binding(
                get: { routinePendingDeletion != nil },
                set: { if !$0 { routinePendingDeletion = nil } }
            ),
            presenting: routinePendingDeletion
        ) { routine in
            Button("削除", role: .destructive) { deleteRoutine(routine) }
            Button("キャンセル", role: .cancel) {}
        } message: { routine in
            Text("「\(routine.name)」と種目内容を削除します。この操作は取り消せません。")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("ルーティン名・種目名で検索", text: $searchText)
                .submitLabel(.search)
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("検索をクリア")
            }
        }
        .padding(.leading, 14)
        .frame(minHeight: 50)
        .background(PulseGlassPlate(level: .functional, cornerRadius: 18))
    }

    @ViewBuilder
    private var routineContent: some View {
        switch RoutineLibraryPlaceholder.shown(
            hasSavedRoutines: !savedRoutines.isEmpty,
            hasVisibleRoutines: !filteredRoutines.isEmpty
        ) {
        case .noRoutines:
            stateCard(
                icon: "figure.strengthtraining.traditional",
                title: "最初のルーティンを作成",
                message: "種目、セット、回数、休憩をまとめて、すぐ始められる準備をしましょう。",
                actionTitle: "ルーティンを作成",
                prominence: RoutineLibraryPlaceholder.noRoutines.actionProminence,
                action: createRoutine
            )

        case .noSearchMatches:
            stateCard(
                icon: "magnifyingglass",
                title: "一致するルーティンがありません",
                message: "検索語を変えるか、検索をクリアしてください。",
                actionTitle: "検索をクリア",
                prominence: RoutineLibraryPlaceholder.noSearchMatches.actionProminence,
                action: { searchText = "" }
            )

        case nil:
            if !pinnedRoutines.isEmpty {
                sectionHeader("ピン留め", icon: "pin.fill", count: pinnedRoutines.count)
                ForEach(pinnedRoutines) { routine in routineCard(routine) }
            }
            if !regularRoutines.isEmpty {
                sectionHeader(pinnedRoutines.isEmpty ? "ルーティン" : "その他", icon: "list.bullet.rectangle", count: regularRoutines.count)
                ForEach(regularRoutines) { routine in routineCard(routine) }
            }
        }
    }

    private func sectionHeader(_ title: String, icon: String, count: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).foregroundStyle(AppTheme.accent).accessibilityHidden(true)
            Text(title).font(.headline.weight(.bold))
            Spacer()
            Text("\(count)件").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }

    private func routineCard(_ routine: Routine) -> some View {
        let steps = stepsByRoutine[routine.id] ?? []
        return VStack(alignment: .leading, spacing: 14) {
            NavigationLink {
                RoutineEditorView(routine: routine, onStart: startRoutine)
            } label: {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(routine.name)
                                .font(.title3.weight(.bold))
                                .multilineTextAlignment(.leading)
                            Text("内容を確認・編集")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                        Spacer(minLength: 8)
                        if routine.isPinned {
                            Image(systemName: "pin.fill")
                                .foregroundStyle(AppTheme.accent)
                                .frame(width: 30, height: 30)
                        }
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.tertiary)
                            .frame(width: 24, height: 30)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { cardMetadata(routine: routine, steps: steps) }
                        VStack(alignment: .leading, spacing: 8) { cardMetadata(routine: routine, steps: steps) }
                    }
                    tagRow(for: steps)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider().overlay(AppTheme.overlay(0.08))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { cardActions(routine, hasSteps: !steps.isEmpty) }
                VStack(spacing: 10) { cardActions(routine, hasSteps: !steps.isEmpty) }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(AppTheme.surfaceCard.opacity(0.96))
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(routine.isPinned ? AppTheme.accent.opacity(0.28) : AppTheme.overlay(0.06), lineWidth: 1)
                }
        )
    }

    @ViewBuilder
    private func cardMetadata(routine: Routine, steps: [Step]) -> some View {
        metadata(icon: "dumbbell.fill", text: "\(steps.count)種目")
        metadata(icon: "clock.fill", text: estimatedDuration(steps))
        metadata(icon: "arrow.triangle.2.circlepath", text: "更新 \(DateUtils.formatDate(routine.updatedAt))")
    }

    @ViewBuilder
    private func cardActions(_ routine: Routine, hasSteps: Bool) -> some View {
        Button { startRoutine(routine) } label: {
            Label("このまま開始", systemImage: "play.fill")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(RoundedRectangle(cornerRadius: 14).fill(AppTheme.accentFilled.opacity(hasSteps ? 1 : 0.35)))
        }
        .buttonStyle(.plain)
        .disabled(!hasSteps)

        Menu {
            Button { editorRoutine = routine } label: { Label("編集", systemImage: "pencil") }
            Button { duplicateRoutine(routine) } label: { Label("複製", systemImage: "doc.on.doc") }
            Button { togglePinned(routine) } label: {
                Label(routine.isPinned ? "ピン留めを解除" : "ピン留め", systemImage: routine.isPinned ? "pin.slash" : "pin")
            }
            Button { moveRoutine(routine, direction: -1) } label: {
                Label("上へ移動", systemImage: "arrow.up")
            }
            .disabled(!canMove(routine, direction: -1))
            Button { moveRoutine(routine, direction: 1) } label: {
                Label("下へ移動", systemImage: "arrow.down")
            }
            .disabled(!canMove(routine, direction: 1))
            Divider()
            Button(role: .destructive) { routinePendingDeletion = routine } label: { Label("削除", systemImage: "trash") }
        } label: {
            Label("その他", systemImage: "ellipsis")
                .font(.subheadline.weight(.semibold))
                .frame(minWidth: 92, minHeight: 46)
                .background(RoundedRectangle(cornerRadius: 14).fill(AppTheme.overlay(0.07)))
        }
        .buttonStyle(.plain)
    }

    private func metadata(icon: String, text: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    @ViewBuilder
    private func tagRow(for steps: [Step]) -> some View {
        let tags = bodyPartTags(for: steps)
        if !tags.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    ForEach(tags, id: \.self) { tag in tagChip(tag) }
                }
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(tags, id: \.self) { tag in tagChip(tag) }
                }
            }
        }
    }

    private func tagChip(_ tag: String) -> some View {
        Text(tag)
            .font(.caption2.weight(.bold))
            .foregroundStyle(AppTheme.accent)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(AppTheme.accent.opacity(0.11)))
    }

    /// - Parameter prominence: how loud the action may be. Decided by
    ///   `RoutineLibraryPlaceholder`, not here: this draws a card and has no
    ///   way of knowing what else is on the screen around it.
    @ViewBuilder
    private func stateCard(
        icon: String,
        title: String,
        message: String,
        actionTitle: String,
        prominence: ActionProminence,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 34, weight: .semibold)).foregroundStyle(AppTheme.accent)
            Text(title).font(.headline.weight(.bold))
            Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)

            switch prominence {
            case .primary:
                Button(action: action) {
                    Text(actionTitle).font(.subheadline.weight(.bold)).frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accentFilled)

            case .secondary:
                Button(action: action) {
                    Text(actionTitle)
                        .font(.subheadline.weight(.bold))
                        // Quieter, not smaller: the full width keeps the
                        // target easy to hit even though the fill is gone.
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(AppTheme.accent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 20).fill(AppTheme.surfaceCard))
    }

    private var createButton: some View {
        Button(action: createRoutine) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    Image(systemName: "plus")
                        .frame(width: 54)
                } else {
                    Label("新規作成", systemImage: "plus")
                        .padding(.horizontal, 18)
                }
            }
            .font(.headline.weight(.bold))
            .foregroundStyle(.white)
            .frame(minHeight: 54)
            .background {
                ZStack {
                    PulseGlassPlate(level: .functional, focused: true, cornerRadius: 27)
                    Capsule().fill(AppTheme.accentFilled.opacity(0.82))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("新しいルーティンを作成")
    }

    // MARK: - Ordering
    //
    //  The contract, in the order it is applied:
    //
    //    1. `RoutineLibrary.startable` — only routines the user explicitly
    //       saved. Workout-generated routines (Quick Plan 「この内容で開始」)
    //       stay out of the list while remaining valid Runner / History
    //       targets.
    //    2. the search term, if any — a pure filter over what is already
    //       fetched, so typing never costs a query.
    //    3. pinned first, then the rest, each in `RoutineOrderStore` order,
    //       which falls back to the query's `updatedAt` descending.
    //
    //  Reordering deliberately steps outside that chain: `orderedGroup` works
    //  from `savedRoutines`, not `filteredRoutines`. Moving a routine while a
    //  search is active must reposition it among *all* its siblings — against
    //  the filtered list, "move down" would jump it past the rows the search
    //  is hiding, and the order would come out wrong once the search cleared.

    private var savedRoutines: [Routine] { RoutineLibrary.startable(from: routines) }

    private var filteredRoutines: [Routine] {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return savedRoutines }
        let steps = stepsByRoutine
        return savedRoutines.filter { RoutineLibrary.matches($0, steps: steps[$0.id] ?? [], query: searchText) }
    }
    private var pinnedRoutines: [Routine] { orderStore.ordered(routines: filteredRoutines.filter(\.isPinned), pinned: true) }
    private var regularRoutines: [Routine] { orderStore.ordered(routines: filteredRoutines.filter { !$0.isPinned }, pinned: false) }
    private var stepsByRoutine: [UUID: [Step]] { Dictionary(grouping: allSteps, by: \.routineId) }

    private func bodyPartTags(for steps: [Step]) -> [String] {
        var seen = Set<BodyPart>()
        var result: [String] = []
        for step in steps {
            guard let exercise = step.resolvedExercise else { continue }
            for part in exercise.bodyParts where seen.insert(part).inserted {
                result.append(part.displayName)
                if result.count == 3 { return result }
            }
        }
        return result
    }

    private func estimatedDuration(_ steps: [Step]) -> String {
        WorkoutDurationEstimator.approximateText(forSteps: steps)
    }

    private func startRoutine(_ routine: Routine) {
        // Shared with Quick Plan via `WorkoutStarter` so there is one start
        // path (same 3-layer rest handling, same Runner init).
        WorkoutStarter.start(
            routine: routine,
            steps: stepsByRoutine[routine.id] ?? [],
            modelContext: modelContext,
            restStore: restStore,
            appDefaultRestSeconds: settings.defaultRestSeconds,
            runner: runnerViewModel
        )
    }

    private func requestStartFromEditor(_ routine: Routine) {
        routinePendingStartAfterEditorDismissal = routine
        editorRoutine = nil
    }

    private func startPendingRoutine() {
        guard let routine = routinePendingStartAfterEditorDismissal else { return }
        routinePendingStartAfterEditorDismissal = nil
        startRoutine(routine)
    }

    private func createRoutine() {
        let routine = Routine(name: "新しいルーティン")
        modelContext.insert(routine)
        editorRoutine = routine
    }

    private func togglePinned(_ routine: Routine) {
        routine.isPinned.toggle()
        routine.updatedAt = Date()
        orderStore.setPinned(routine.id, pinned: routine.isPinned)
        try? modelContext.save()
    }

    private func duplicateRoutine(_ routine: Routine) {
        let sourceSteps = (stepsByRoutine[routine.id] ?? []).sorted(by: { $0.order < $1.order })
        prepareRestPreferences(for: routine, steps: sourceSteps)
        let copy = Routine(name: routine.name + "（コピー）", isPinned: routine.isPinned)
        modelContext.insert(copy)
        var mapping: [UUID: UUID] = [:]
        let newSteps = sourceSteps.map { $0.duplicated(routineId: copy.id, order: $0.order) }
        // The copy's supersets are its own: same grouping, new ids.
        SupersetEditing.remapGroups(newSteps)
        for (step, newStep) in zip(sourceSteps, newSteps) {
            mapping[step.id] = newStep.id
            modelContext.insert(newStep)
        }
        restStore.copyMetadata(from: routine.id, to: copy.id, stepIDMapping: mapping)
        orderStore.setPinned(copy.id, pinned: copy.isPinned)
        try? modelContext.save()
    }

    private func prepareRestPreferences(for routine: Routine, steps: [Step]) {
        restStore.prepareRoutine(
            routine.id,
            existingStepRests: steps.sorted { $0.order < $1.order }.map { (id: $0.id, seconds: $0.restSeconds) },
            appDefault: settings.defaultRestSeconds
        )
    }

    private func orderedGroup(for routine: Routine) -> [Routine] {
        orderStore.ordered(routines: savedRoutines.filter { $0.isPinned == routine.isPinned }, pinned: routine.isPinned)
    }

    private func canMove(_ routine: Routine, direction: Int) -> Bool {
        let group = orderedGroup(for: routine)
        guard let index = group.firstIndex(where: { $0.id == routine.id }) else { return false }
        return group.indices.contains(index + direction)
    }

    private func moveRoutine(_ routine: Routine, direction: Int) {
        let group = orderedGroup(for: routine)
        guard let index = group.firstIndex(where: { $0.id == routine.id }), canMove(routine, direction: direction) else { return }
        let destination = direction < 0 ? index - 1 : index + 2
        orderStore.move(routines: group, fromOffsets: IndexSet(integer: index), toOffset: destination, pinned: routine.isPinned)
    }

    private func deleteRoutine(_ routine: Routine) {
        let steps = stepsByRoutine[routine.id] ?? []
        restStore.removeMetadata(forRoutine: routine.id, stepIDs: steps.map(\.id))
        steps.forEach { modelContext.delete($0) }
        modelContext.delete(routine)
        routinePendingDeletion = nil
        try? modelContext.save()
    }
}
