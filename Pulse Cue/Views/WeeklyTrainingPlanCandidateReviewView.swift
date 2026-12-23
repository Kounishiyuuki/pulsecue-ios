//
//  WeeklyTrainingPlanCandidateReviewView.swift
//  Pulse Cue
//
//  Local UI for generating, reviewing, and (on explicit confirmation)
//  saving a rule-based weekly training plan candidate (see
//  `RuleBasedWeeklyPlanGenerator`, PR #69). Mirrors the machine-catalog
//  candidate flow's boundary:
//
//   - no networking, no AI, no external data,
//   - the generated plan stays INERT — nothing is persisted on open,
//     input change, generation, viewing, or back-out,
//   - only an explicit tap on「週次プランを保存」builds normal `Routine` /
//     `Step` records (one routine per session) via `RoutineFactory` and
//     inserts them into the SwiftData context. No schema change.
//
//  The generator and the factory are both pure; this view only holds the
//  request inputs and the generated candidate in `@State` and performs
//  the insert on confirmation.
//

import SwiftUI
import SwiftData

/// The complete set of inputs that can make a generated weekly candidate stale.
/// Watching this single value keeps production invalidation wiring exhaustive
/// without duplicating the same callback across five independent controls.
struct WeeklyPlanGenerationInputs: Equatable {
    let goal: TrainingGoal
    let experience: ExperienceLevel
    let split: TrainingSplit
    let daysPerWeek: Int
    let bodyParts: Set<BodyPart>
    var sessionTheme: SessionTheme = .balanced

    static func production(
        goal: TrainingGoal,
        experience: ExperienceLevel,
        split: TrainingSplit,
        daysPerWeek: Int,
        bodyParts: Set<BodyPart>,
        sessionTheme: SessionTheme = .balanced
    ) -> Self {
        Self(
            goal: goal,
            experience: experience,
            split: split,
            daysPerWeek: daysPerWeek,
            bodyParts: bodyParts,
            sessionTheme: sessionTheme
        )
    }
}

struct WeeklyTrainingPlanCandidateReviewView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    // Request inputs (mirror TrainingPlanGenerationRequest's main fields).
    @State private var goal: TrainingGoal = .consistency
    @State private var experience: ExperienceLevel = .beginner
    @State private var split: TrainingSplit = .fullBody
    @State private var daysPerWeek: Int = 3
    @State private var selectedBodyParts: Set<BodyPart> = []
    @State private var sessionTheme: SessionTheme = .balanced

    @State private var candidate: WeeklyTrainingPlanCandidate?
    /// Only "別のプランを見る" changes this; the generation inputs stay as-is.
    @State private var variationSeed: UInt64 = 0
    /// Candidate-only edit state, never persisted: locked `machineId`s per
    /// session index (machineId is unique within a day, so a lock cannot
    /// drift onto another exercise) and each day's partial-regeneration
    /// seed, kept apart from `variationSeed` so one day never moves others.
    @State private var lockedMachineIds: [Int: Set<String>] = [:]
    @State private var daySeeds: [Int: UInt64] = [:]
    /// Which body-part row of 週間バランス shows its per-day breakdown.
    /// Display-only; the numbers themselves are always derived from
    /// `candidate`.
    @State private var expandedBalancePart: BodyPart?
    /// Name for the saved plan; prefilled on generation, freely editable.
    @State private var planName = ""
    @State private var saveState: WeeklyPlanSaveState = .idle
    @State private var equipmentNotice: String?
    /// Set when the explicit save fails; the candidate stays unsaved.
    @State private var saveErrorMessage: String?
    /// Generation conditions are the primary purpose before a candidate
    /// exists (expanded); once a candidate is generated the review/save
    /// becomes primary, so the conditions collapse to a "生成条件" disclosure.
    @State private var conditionsExpanded = true
    /// Non-nil while the text Form Guide sheet is shown. Local UI state
    /// only — reading a guide persists nothing and does not touch the
    /// candidate or repository.
    @State private var guideExerciseId: ExerciseID?

    init() {}

#if DEBUG
    /// Seeds only local view state so screenshots can open the generated
    /// review directly without saving or mutating production preferences.
    /// `debugRequest` is the request that produced `debugCandidate`, so the
    /// visible input controls stay internally consistent with the shown
    /// candidate (goal / level / split / days / body parts all match), and the
    /// conditions start collapsed like a real post-generation state.
    init(
        debugCandidate: WeeklyTrainingPlanCandidate,
        debugRequest: TrainingPlanGenerationRequest
    ) {
        _candidate = State(initialValue: debugCandidate)
        _goal = State(initialValue: debugRequest.goal)
        _experience = State(initialValue: debugRequest.experienceLevel)
        _split = State(initialValue: debugRequest.preferredSplit)
        _daysPerWeek = State(initialValue: debugRequest.daysPerWeek)
        _selectedBodyParts = State(initialValue: Set(debugRequest.targetBodyParts))
        _sessionTheme = State(initialValue: debugRequest.sessionTheme)
        _conditionsExpanded = State(initialValue: false)
    }

    /// DEBUG-only: opens the review showing the real equipment-unavailable
    /// notice (no candidate, no generation, no persistence).
    init(debugEquipmentNotice notice: String) {
        _equipmentNotice = State(initialValue: notice)
    }
#endif

    // Body-part filter order matches the catalog screen (胸/背中/肩/腕/脚/体幹/有酸素).
    private let bodyPartChoices: [BodyPart] = [
        .chest, .back, .shoulders, .arms, .legs, .core, .fullBody
    ]

    private var request: TrainingPlanGenerationRequest {
        TrainingPlanGenerationRequest(
            goal: goal,
            daysPerWeek: daysPerWeek,
            targetBodyParts: bodyPartChoices.filter { selectedBodyParts.contains($0) },
            experienceLevel: experience,
            preferredSplit: split,
            sessionTheme: sessionTheme
        )
    }

    private var generationInputs: WeeklyPlanGenerationInputs {
        .production(
            goal: goal,
            experience: experience,
            split: split,
            daysPerWeek: daysPerWeek,
            bodyParts: selectedBodyParts,
            sessionTheme: sessionTheme
        )
    }

    /// Number of routines a save would create — one per non-empty session.
    /// Derived purely from the candidate; it does NOT build any
    /// `Routine`/`Step` before the user explicitly saves.
    private var savableSessionCount: Int {
        candidate?.savableSessionCount ?? 0
    }

    var body: some View {
        ZStack {
            PulseAtmosphericBackground().ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    headerBlock
                    conditionsSection
                    if candidate == nil {
                        generateButton
                    }
                    if let equipmentNotice {
                        equipmentNoticeCard(equipmentNotice)
                    }
                    if let candidate {
                        summaryCard(candidate)
                        if !candidate.warnings.isEmpty {
                            warningsCard(candidate.warnings)
                        }
                        weeklyBalanceCard(WeeklyTrainingVolumeAnalyzer.analyze(candidate))
                        ForEach(Array(candidate.sessions.enumerated()), id: \.offset) { index, session in
                            sessionCard(session, index: index, in: candidate)
                        }
                        saveSection(candidate)
                    }
                    footerNote
                    Color.clear.frame(height: 24)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
        }
        .navigationTitle("プラン候補")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $guideExerciseId) { id in
            ExerciseGuideView(exerciseId: id)
        }
        // Every generation-affecting input participates in this fingerprint.
        // Any change invalidates the old candidate; regeneration stays explicit.
        .onChange(of: generationInputs) { _, _ in invalidateStaleCandidate() }
        .alert("保存できませんでした", isPresented: Binding(
            get: { saveErrorMessage != nil },
            set: { if !$0 { saveErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveErrorMessage ?? "")
        }
    }

    /// Clears a stale candidate (and any save/equipment state) when the
    /// conditions change after generation. No-op when nothing is shown.
    private func invalidateStaleCandidate() {
        guard WeeklyPlanInputChange.invalidatesCandidate(
            hasCandidate: candidate != nil,
            saveState: saveState,
            hasEquipmentNotice: equipmentNotice != nil
        ) else { return }
        candidate = nil
        variationSeed = 0
        resetCandidateEdits()
        saveState = .idle
        equipmentNotice = nil
        conditionsExpanded = true
    }

    // MARK: - Conditions (state-dependent hierarchy)

    /// Before a candidate exists the conditions are the primary task and stay
    /// expanded. Once a candidate exists they collapse into a "生成条件"
    /// disclosure so the generated candidate becomes the dominant content;
    /// tapping it back open lets the user change conditions (which invalidates
    /// the stale candidate above).
    @ViewBuilder
    private var conditionsSection: some View {
        if candidate == nil {
            controlsFlow
        } else {
            DisclosureGroup(isExpanded: $conditionsExpanded) {
                controlsFlow
                    .padding(.top, 8)
            } label: {
                Label("生成条件", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
            }
            .tint(.primary)
        }
    }

    // MARK: - Header

    private var headerBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("週次プラン候補")
                .font(.title.weight(.bold))
                .fixedSize(horizontal: false, vertical: true)
            Text("条件を選び、使えるマシンに合わせた一週間を組み立てます。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Controls

    private var controlsFlow: some View {
        VStack(alignment: .leading, spacing: 28) {
            pickerRow(title: "目標", selection: $goal)
            pickerRow(title: "経験レベル", selection: $experience)
            pickerRow(title: "分割法", selection: $split)

            VStack(alignment: .leading, spacing: 10) {
                decisionLabel("週あたりの日数")
                Stepper(value: $daysPerWeek, in: 1...6) {
                    Text("週 \(daysPerWeek) 日")
                        .font(.headline)
                }
                .frame(minHeight: 44)
            }

            // Ten options: a menu rather than a segmented control, which
            // would not fit (and is unreadable at large Dynamic Type).
            VStack(alignment: .leading, spacing: 6) {
                decisionLabel("セッションの方向性")
                Picker("セッションの方向性", selection: $sessionTheme) {
                    ForEach(SessionTheme.allCases, id: \.self) { theme in
                        Text(theme.displayName).tag(theme)
                    }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
                Text("選んだ方向性に合う種目を優先します（他の種目も含まれます）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                decisionLabel("対象部位（任意）")
                bodyPartChips
                Text("未選択の場合は、バランス重視の全身プランになります。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 4)
    }

    private func pickerRow<T>(title: String, selection: Binding<T>) -> some View
    where T: CaseIterable & Hashable & RawRepresentable, T.AllCases: RandomAccessCollection {
        VStack(alignment: .leading, spacing: 6) {
            decisionLabel(title)
            if dynamicTypeSize.isAccessibilitySize {
                Picker(title, selection: selection) {
                    ForEach(Array(T.allCases), id: \.self) { option in
                        Text(displayName(of: option)).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
            } else {
                Picker(title, selection: selection) {
                    ForEach(Array(T.allCases), id: \.self) { option in
                        Text(displayName(of: option)).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .frame(minHeight: 44)
            }
        }
    }

    private func decisionLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.bold))
            .foregroundStyle(.primary)
    }

    /// Pulls the localized label off our request enums without forcing a
    /// shared protocol on them.
    private func displayName<T: Hashable>(of option: T) -> String {
        switch option {
        case let g as TrainingGoal: return g.displayName
        case let e as ExperienceLevel: return e.displayName
        case let s as TrainingSplit: return s.displayName
        default: return "\(option)"
        }
    }

    private var bodyPartChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(bodyPartChoices, id: \.self) { part in
                    chip(for: part)
                }
                if !selectedBodyParts.isEmpty {
                    Button {
                        selectedBodyParts.removeAll()
                    } label: {
                        Text("クリア")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func chip(for part: BodyPart) -> some View {
        let isOn = selectedBodyParts.contains(part)
        return Button {
            if isOn { selectedBodyParts.remove(part) } else { selectedBodyParts.insert(part) }
        } label: {
            Text(chipLabel(for: part))
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(
                    Capsule().fill(isOn ? AppTheme.accent.opacity(0.18) : Color.primary.opacity(0.06))
                )
                .foregroundStyle(isOn ? AppTheme.accent : .primary)
                .overlay(
                    Capsule().strokeBorder(
                        isOn ? AppTheme.accent.opacity(0.6) : Color.clear, lineWidth: 1
                    )
                )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func chipLabel(for part: BodyPart) -> String {
        part == .fullBody ? "有酸素" : part.displayName
    }

    // MARK: - Generate

    private var generateButton: some View {
        Button {
            generateCandidate()
        } label: {
            Label("候補を生成", systemImage: "wand.and.stars")
                .font(.subheadline.weight(.bold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(PulsePrimaryButtonStyle())
    }

    private func generateCandidate() {
        let repository = GymRepository(modelContext: modelContext)
        switch WeeklyPlanEquipmentProvider.resolve(repository: repository) {
        case .ready(let equipment):
            equipmentNotice = nil
            resetCandidateEdits()
            candidate = RuleBasedWeeklyPlanGenerator.generate(
                request: request,
                equipment: equipment,
                variationSeed: variationSeed
            )
            if let candidate {
                planName = SavedTrainingPlanStore.defaultName(for: candidate, split: split)
            }
            // Regenerating clears any prior save so the new candidate is
            // inert again until the user confirms.
            saveState = .idle
            // Candidate is now the primary content: collapse the conditions
            // so review/save dominates the screen.
            conditionsExpanded = false
        case .activeGymHasNoAvailableEquipment:
            candidate = nil
            saveState = .idle
            equipmentNotice = WeeklyPlanEquipmentProvider.noAvailableEquipmentMessage
        case .needsActiveGym:
            candidate = nil
            saveState = .idle
            equipmentNotice = WeeklyPlanEquipmentProvider.needsActiveGymMessage
        }
    }

    /// Adopts the next seed whose plan actually differs from `current`; if
    /// none exists within the bounded search, `current` stays on screen.
    private func showAlternativePlan(current: WeeklyTrainingPlanCandidate) {
        let repository = GymRepository(modelContext: modelContext)
        guard case .ready(let equipment) = WeeklyPlanEquipmentProvider.resolve(repository: repository) else {
            // The gym changed underneath us; reuse the normal path's notices.
            generateCandidate()
            return
        }
        guard let next = RuleBasedWeeklyPlanGenerator.nextDistinctVariation(
            request: request,
            equipment: equipment,
            current: current,
            currentSeed: variationSeed
        ) else { return }
        variationSeed = next.seed
        // A whole new plan: old locks would point at a different week.
        resetCandidateEdits()
        candidate = next.candidate
        saveState = .idle
    }

    private func resetCandidateEdits() {
        lockedMachineIds = [:]
        daySeeds = [:]
    }

    private func isLocked(_ machineId: String, session index: Int) -> Bool {
        lockedMachineIds[index]?.contains(machineId) == true
    }

    private func toggleLock(_ machineId: String, session index: Int) {
        var set = lockedMachineIds[index] ?? []
        if set.contains(machineId) { set.remove(machineId) } else { set.insert(machineId) }
        lockedMachineIds[index] = set
    }

    /// Re-picks the unlocked exercises of one day only. Like the other
    /// candidate actions it writes nothing; saving stays explicit.
    private func regenerateUnlocked(session index: Int, current: WeeklyTrainingPlanCandidate) {
        let repository = GymRepository(modelContext: modelContext)
        guard case .ready(let equipment) = WeeklyPlanEquipmentProvider.resolve(repository: repository) else {
            generateCandidate()
            return
        }
        guard let next = RuleBasedWeeklyPlanGenerator.nextDistinctSessionVariation(
            request: request,
            equipment: equipment,
            current: current,
            sessionIndex: index,
            lockedMachineIds: lockedMachineIds[index] ?? [],
            currentSeed: daySeeds[index] ?? 0
        ) else { return }
        daySeeds[index] = next.seed
        // Locks survive on this day: kept exercises keep their machineIds.
        candidate = next.candidate
        saveState = .idle
    }

    /// Regenerates with the same conditions and only a new seed. Like the
    /// first generation it writes nothing; saving stays explicit.
    private func alternativePlanButton(_ candidate: WeeklyTrainingPlanCandidate) -> some View {
        Button {
            showAlternativePlan(current: candidate)
        } label: {
            Label("別のプランを見る", systemImage: "arrow.triangle.2.circlepath")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
        }
        .buttonStyle(.bordered)
        .disabled(!candidate.hasAlternatives)
        .accessibilityHint(candidate.hasAlternatives ? "条件はそのままで別の候補を生成します" : "登録マシンが少ないため別の候補はありません")
    }

    // MARK: - Summary

    private func equipmentNoticeCard(_ message: String) -> some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "wrench.adjustable")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                NavigationLink {
                    MyGymHomeView()
                } label: {
                    Label("My Gymを開く", systemImage: "building.2.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func summaryCard(_ candidate: WeeklyTrainingPlanCandidate) -> some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                Text(candidate.title)
                    .font(.headline)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        metaPill(text: candidate.goal.displayName)
                        metaPill(text: candidate.sessionTheme.displayName)
                        metaPill(text: "週 \(candidate.daysPerWeek) 日")
                        metaPill(text: "\(candidate.sessions.count) セッション")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        metaPill(text: candidate.goal.displayName)
                        metaPill(text: candidate.sessionTheme.displayName)
                        metaPill(text: "週 \(candidate.daysPerWeek) 日")
                        metaPill(text: "\(candidate.sessions.count) セッション")
                    }
                }
                if !candidate.rationale.isEmpty {
                    Text(candidate.rationale)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func warningsCard(_ warnings: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(warnings, id: \.self) { warning in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(warning)
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.orange.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Weekly balance

    /// The six parts always shown (0 included) so weeks compare at a glance.
    private static let balanceParts: [BodyPart] = [.chest, .back, .shoulders, .arms, .legs, .core]

    private func weeklyBalanceCard(_ summary: WeeklyTrainingVolumeSummary) -> some View {
        card {
            VStack(alignment: .leading, spacing: 16) {
                Text("週間バランス")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                balanceOverview(summary)
                Divider()
                balanceBodyParts(summary)
                Divider()
                balanceDayStrip(summary)
            }
        }
        .accessibilityIdentifier("weeklyBalanceCard")
    }

    private func balanceOverview(_ summary: WeeklyTrainingVolumeSummary) -> some View {
        let items: [(String, Int, String)] = [
            ("合計セット", summary.totalSets, "セット"),
            ("トレーニング日", summary.activeDayCount, "日"),
            ("種目", summary.exerciseCount, "種目"),
        ]
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(items, id: \.0) { item in
                    overviewStat(label: item.0, value: item.1, unit: item.2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(items, id: \.0) { item in
                    overviewStat(label: item.0, value: item.1, unit: item.2)
                }
            }
        }
    }

    private func overviewStat(label: String, value: Int, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)")
                .font(.title.weight(.bold))
                .monospacedDigit()
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label)、\(value)\(unit)")
    }

    private func balanceBodyParts(_ summary: WeeklyTrainingVolumeSummary) -> some View {
        var parts = Self.balanceParts
        if summary.sets(for: .fullBody) > 0 { parts.append(.fullBody) }
        let maxSets = max(1, parts.map { summary.sets(for: $0) }.max() ?? 0)
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("部位別の主対象セット")
                    .font(.subheadline.weight(.semibold))
                Text("各種目のセット数を、主に鍛える1部位にだけ数えています。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(parts) { part in
                balanceRow(part, summary: summary, maxSets: maxSets)
            }
            if summary.unclassifiedSets > 0 {
                Text("複数部位（主対象を特定できない種目）：\(summary.unclassifiedSets)セット")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func balanceRow(_ part: BodyPart, summary: WeeklyTrainingVolumeSummary, maxSets: Int) -> some View {
        let sets = summary.sets(for: part)
        let isExpanded = expandedBalancePart == part
        let breakdown = summary.days.compactMap { day -> (Int, Int)? in
            let value = day.primarySetsByBodyPart[part] ?? 0
            return value > 0 ? (day.index, value) : nil
        }
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                expandedBalancePart = isExpanded ? nil : part
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(part.displayName)
                            .font(.subheadline)
                        Spacer(minLength: 8)
                        Text("\(sets)セット")
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(sets == 0 ? .secondary : .primary)
                        if !breakdown.isEmpty {
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        }
                    }
                    balanceBar(fraction: Double(sets) / Double(maxSets))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(breakdown.isEmpty)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(part.displayName)、\(sets)セット")
            .accessibilityHint(breakdown.isEmpty ? "" : (isExpanded ? "日ごとの内訳を閉じます" : "日ごとの内訳を表示します"))
            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(breakdown, id: \.0) { entry in
                        HStack {
                            Text("Day \(entry.0 + 1)")
                            Spacer()
                            Text("\(entry.1)セット").monospacedDigit()
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.leading, 12)
            }
        }
    }

    private func balanceBar(fraction: Double) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(AppTheme.accent.opacity(0.85))
                    .frame(width: fraction > 0 ? max(6, proxy.size.width * fraction) : 0)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    private func balanceDayStrip(_ summary: WeeklyTrainingVolumeSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("日ごとのセット")
                .font(.subheadline.weight(.semibold))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(summary.days, id: \.index) { day in
                        dayVolumeTile(day)
                    }
                }
            }
        }
    }

    private func dayVolumeTile(_ day: DayTrainingVolume) -> some View {
        let label = day.focusLabel
        return VStack(alignment: .leading, spacing: 4) {
            Text("Day \(day.index + 1)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.accent)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Text("\(day.totalSets)セット")
                .font(.headline)
                .monospacedDigit()
            Text("\(day.exerciseCount)種目")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 96, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Day \(day.index + 1)、\(label)、\(day.totalSets)セット、\(day.exerciseCount)種目")
    }

    // MARK: - Session

    private func sessionCard(_ session: TrainingSessionCandidate, index: Int, in candidate: WeeklyTrainingPlanCandidate) -> some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                Text(session.title)
                    .font(.subheadline.weight(.bold))
                if !session.focusBodyParts.isEmpty {
                    chipRow(session.focusBodyParts.map(\.displayName))
                }
                if session.exercises.isEmpty {
                    Text("このセッションに合うマシンが見つかりませんでした。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(Array(session.exercises.enumerated()), id: \.offset) { _, ex in
                            exerciseRow(ex, session: index)
                        }
                    }
                    regenerateDayButton(session, index: index, in: candidate)
                }
                if !session.notes.isEmpty {
                    Text(session.notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func regenerateDayButton(_ session: TrainingSessionCandidate, index: Int, in candidate: WeeklyTrainingPlanCandidate) -> some View {
        let allLocked = session.exercises.allSatisfy { isLocked($0.machineId, session: index) }
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                regenerateUnlocked(session: index, current: candidate)
            } label: {
                Label("ロック以外を再生成", systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(allLocked)
            .accessibilityHint(allLocked ? "すべての種目が固定されています" : "固定した種目を残して、この日の他の種目を変更します")
            Text(allLocked ? "すべての種目が固定されています。" : "固定した種目を残して、この日の他の種目を変更します。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func exerciseRow(_ ex: RoutineStepCandidate, session index: Int) -> some View {
        let locked = isLocked(ex.machineId, session: index)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(ex.exerciseName)
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Icon shape (open vs closed lock) and the「固定中」text carry
                // the state, so it never depends on color alone.
                Button {
                    toggleLock(ex.machineId, session: index)
                } label: {
                    Label(locked ? "固定中" : "固定", systemImage: locked ? "lock.fill" : "lock.open")
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(locked ? AppTheme.accent : Color.secondary)
                .accessibilityLabel(locked ? "\(ex.exerciseName)の固定を解除" : "\(ex.exerciseName)を固定")
                .accessibilityAddTraits(locked ? .isSelected : [])
            }
            if !ex.bodyParts.isEmpty {
                Text(ex.bodyParts.map(\.displayName).joined(separator: " / "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    exerciseMetrics(ex)
                }
                VStack(alignment: .leading, spacing: 6) {
                    exerciseMetrics(ex)
                }
            }

            // Only resolved standard movements with an authored guide show
            // the action. Custom fallback candidates (`exerciseId == nil`)
            // never do, so no misleading guide can appear.
            if let guideId = ex.exerciseId, FormGuideLibrary.hasGuide(for: guideId) {
                Button {
                    guideExerciseId = guideId
                } label: {
                    Label("フォームを見る", systemImage: "figure.strengthtraining.traditional")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.accent)
                .accessibilityLabel("\(ex.exerciseName) のフォームを見る")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    @ViewBuilder
    private func exerciseMetrics(_ ex: RoutineStepCandidate) -> some View {
        metricChip(icon: "repeat", text: ex.displaySetsAndRepsText)
        metricChip(icon: "timer", text: ex.displayRestText)
    }

    // MARK: - Save (review → confirm → save)

    @ViewBuilder
    private func saveSection(_ candidate: WeeklyTrainingPlanCandidate) -> some View {
        if case .saved(let count) = saveState {
            successCard(count: count)
        } else {
            saveCard(candidate)
        }
    }

    private func saveCard(_ candidate: WeeklyTrainingPlanCandidate) -> some View {
        let count = savableSessionCount
        return card {
            VStack(alignment: .leading, spacing: 12) {
                Text("ルーティンとして保存")
                    .font(.headline)
                Text("保存すると、各セッションが通常のルーティンとして追加されます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("生成された候補は保存前に確認してください。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if count == 0 {
                    Text("保存できるセッションがありません。対象部位や日数を変えて再生成してください。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                alternativePlanButton(candidate)

                VStack(alignment: .leading, spacing: 6) {
                    Text("プラン名")
                        .font(.subheadline.weight(.bold))
                    TextField(
                        SavedTrainingPlanStore.defaultName(for: candidate, split: split),
                        text: $planName
                    )
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.done)
                    .accessibilityHint("空欄の場合は条件から作った名前で保存します")
                }

                Button {
                    save(candidate)
                } label: {
                    Label("週次プランを保存", systemImage: "tray.and.arrow.down.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accentFilled)
                .disabled(count == 0)
            }
        }
    }

    private func successCard(count: Int) -> some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                Label("週次プランを保存しました", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)
                Text("\(count) 件のルーティンを追加しました")
                    .font(.headline)
                Text(WeeklyPlanSaveState.savedSummary(routineCount: count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("新しい条件で再生成すると、別の候補として保存できます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Builds routines purely via `RoutineFactory`, then inserts them on
    /// this explicit user action only. SwiftUI's `modelContext` autosaves,
    /// matching the machine-candidate and generated-plan save paths.
    private func save(_ candidate: WeeklyTrainingPlanCandidate) {
        do {
            guard let saved = try SavedTrainingPlanStore.save(
                candidate,
                split: split,
                name: planName,
                in: modelContext
            ) else { return }
            // Only after the commit succeeded.
            saveState = .saved(routineCount: saved.routines.count)
        } catch {
            saveErrorMessage = "週次プラン「\(planName)」を保存できませんでした。もう一度お試しください。（\(error.localizedDescription)）"
        }
    }

    // MARK: - Footer

    private var footerNote: some View {
        Text("保存すると各セッションが通常のルーティンとして追加されます。マシンカタログにセット数等が未登録の種目は目安値で保存されます。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    // MARK: - Reusable building blocks

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .pulseGlass(level: .functional, padding: 18)
    }

    private func metaPill(text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(AppTheme.accent.opacity(0.14)))
            .foregroundStyle(AppTheme.accent)
    }

    private func metricChip(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption2.weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .foregroundStyle(.secondary)
    }

    private func chipRow(_ items: [String]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                chipLabels(items)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 6) {
                chipLabels(items)
            }
        }
    }

    @ViewBuilder
    private func chipLabels(_ items: [String]) -> some View {
        ForEach(items, id: \.self) { item in
            Text(item)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(AppTheme.accent.opacity(0.12)))
                .foregroundStyle(AppTheme.accent)
        }
    }

    // MARK: - Background

    private var backgroundLayer: some View {
        let colors: [Color] = colorScheme == .dark
            ? [Color(red: 0.05, green: 0.07, blue: 0.12),
               Color(red: 0.07, green: 0.06, blue: 0.13)]
            : [AppTheme.surface, AppTheme.deepSpace]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// Decides whether a change to a generation-affecting input must invalidate a
/// previously shown weekly-plan candidate. Extracted so the "stale candidate
/// cannot survive an input change" contract is unit-testable without driving
/// the SwiftUI view (the view calls this directly). Pure.
enum WeeklyPlanInputChange {
    static func invalidatesCandidate(
        hasCandidate: Bool,
        saveState: WeeklyPlanSaveState,
        hasEquipmentNotice: Bool
    ) -> Bool {
        hasCandidate || saveState != .idle || hasEquipmentNotice
    }
}

/// Save lifecycle for the weekly-plan review screen. A top-level
/// (non-private) value type so its decisions can be unit-tested without
/// driving the SwiftUI view. Pure — it holds no `Routine`/`Step`/model
/// objects and performs no persistence; the view owns the actual insert.
enum WeeklyPlanSaveState: Equatable {
    /// No save has happened for the current candidate yet.
    case idle
    /// The current candidate was saved, creating `routineCount` routines.
    case saved(routineCount: Int)

    /// Whether the current candidate may still be saved. Becomes `false`
    /// once saved — this is how the UI prevents accidental duplicate saves
    /// of the same generated candidate (the save button is replaced by a
    /// confirmation card). Regenerating resets to `.idle`, re-enabling save.
    var canSave: Bool {
        if case .idle = self { return true }
        return false
    }

    /// Localized summary shown after a successful save. Makes explicit that
    /// each non-empty session became a normal routine.
    static func savedSummary(routineCount: Int) -> String {
        "各セッションが通常のルーティンとして追加されました（\(routineCount) 件）。ルーティン一覧から開始したり、内容を編集できます。"
    }
}

/// Repository-backed equipment boundary for weekly plan generation.
/// Kept outside the SwiftUI view so tests can prove the UI call path
/// cannot silently widen an active gym's equipment back to the full
/// bundled catalog.
@MainActor
enum WeeklyPlanEquipmentProvider {
    static let noAvailableEquipmentMessage = "利用できるマシンがありません。My Gymで使用するマシンを選択してください。"
    static let needsActiveGymMessage = "使用するジムをMy Gymで選択してください。"

    enum Resolution: Equatable {
        case ready([AvailableEquipment])
        case activeGymHasNoAvailableEquipment
        case needsActiveGym
    }

    static func resolve(repository: GymRepository) -> Resolution {
        if let activeGym = repository.activeGym() {
            let equipment = repository.availableEquipment(for: activeGym, availableOnly: true)
            return equipment.isEmpty ? .activeGymHasNoAvailableEquipment : .ready(equipment)
        }

        if repository.allGyms().isEmpty {
            return .ready(AvailableEquipment.standardCatalog())
        }

        return .needsActiveGym
    }
}

#Preview {
    NavigationStack {
        WeeklyTrainingPlanCandidateReviewView()
    }
    .modelContainer(for: [Routine.self, Step.self], inMemory: true)
}

// MARK: - Saved weekly plans
//
// Kept in this file (rather than new files) so the feature ships without an
// Xcode project-file change. Days are ordinary routines: detail rows open the
// existing `RoutineEditorView` and start through the shared `WorkoutStarter`.

struct SavedTrainingPlanListView: View {
    @Query(sort: [SortDescriptor(\SavedTrainingPlan.updatedAt, order: .reverse)])
    private var plans: [SavedTrainingPlan]

    var body: some View {
        List {
            if plans.isEmpty {
                ContentUnavailableView(
                    "保存済みプランはありません",
                    systemImage: "folder",
                    description: Text("週間プランで候補を作り、名前を付けて保存するとここに表示されます。")
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(plans) { plan in
                    NavigationLink {
                        SavedTrainingPlanDetailView(plan: plan)
                    } label: {
                        SavedTrainingPlanRow(plan: plan)
                    }
                }
            }
        }
        .navigationTitle("保存済みプラン")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SavedTrainingPlanRow: View {
    let plan: SavedTrainingPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(plan.name)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text("\(plan.goalDisplayName) · \(plan.splitDisplayName) · 週\(plan.daysPerWeek)日")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("更新 \(plan.updatedAt.formatted(date: .abbreviated, time: .omitted))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

struct SavedTrainingPlanDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var runnerViewModel: RunnerViewModel
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var dataScope: WorkoutDataScopeResolver
    @Query private var routines: [Routine]
    @Query private var steps: [Step]
    @Query private var sessions: [Session]
    @State private var restStore = RoutineRestPreferenceStore()
    /// Every routine that has been a Day of this plan (`WeeklyPlanDayMemory`).
    @State private var knownDayIds: Set<UUID> = []
    @State private var renameText = ""
    @State private var isRenaming = false
    @State private var isConfirmingDelete = false
    @State private var persistError: String?
    /// Day editor, presented like WorkoutView's: a sheet with its own stack.
    /// Pushing it onto the shared stack made this list re-render in a loop.
    @State private var editorRoutine: Routine?
    @State private var routinePendingStart: Routine?

    @Bindable var plan: SavedTrainingPlan

    init(plan: SavedTrainingPlan) {
        self.plan = plan
        let planId: UUID? = plan.id
        self._routines = Query(filter: #Predicate<Routine> { $0.savedTrainingPlanId == planId })
    }

    private var days: [Routine] { SavedTrainingPlanStore.routines(of: plan, in: dataScope.scope.visible(routines)) }

    private func makeProgress() -> WeeklyPlanProgress {
        WeeklyPlanProgressQuery.make(
            planCreatedAt: plan.createdAt, target: plan.daysPerWeek,
            dayRoutineIds: knownDayIds.union(days.map(\.id)),
            sessions: dataScope.scope.visible(sessions)
        )
    }

    var body: some View {
        // Once per pass: the section and every Day row read it.
        let progress = makeProgress()
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(plan.name)
                        .font(.title2.weight(.bold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("週\(plan.daysPerWeek)日 · \(plan.splitDisplayName) · \(plan.goalDisplayName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            WeeklyPlanProgressSection(progress: progress)

            Section("Day") {
                if days.isEmpty {
                    Text("このプランのルーティンはありません。")
                        .foregroundStyle(.secondary)
                }
                ForEach(days) { routine in
                    Button {
                        editorRoutine = routine
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(routine.name)
                                    .font(.body.weight(.semibold))
                                Text("\(steps.filter { $0.routineId == routine.id }.count) 種目")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            if progress.doneThisWeek.contains(routine.id) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(AppTheme.accent)
                                    .accessibilityLabel("今週実施済み")
                            }
                        }
                    }
                }
            }

            Section {
                Button("プラン名を変更") {
                    renameText = plan.name
                    isRenaming = true
                }
                Button("プランを削除", role: .destructive) {
                    isConfirmingDelete = true
                }
            } footer: {
                Text("プランを削除しても、各Dayのルーティンと履歴は通常のルーティンとして残ります。")
            }
        }
        .navigationTitle("プラン詳細")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { knownDayIds = WeeklyPlanDayMemory().remember(Set(days.map(\.id)), for: plan.id) }
        .sheet(item: $editorRoutine, onDismiss: startPendingRoutine) { routine in
            NavigationStack {
                RoutineEditorView(routine: routine) { selected in
                    // Start only after the sheet is gone, as WorkoutView does.
                    routinePendingStart = selected
                    editorRoutine = nil
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("閉じる") { editorRoutine = nil }
                    }
                }
            }
        }
        .alert("プラン名を変更", isPresented: $isRenaming) {
            TextField("プラン名", text: $renameText)
            Button("キャンセル", role: .cancel) {}
            Button("保存", action: renamePlan)
        } message: {
            Text("各Dayのルーティン名は変わりません。")
        }
        .confirmationDialog(
            "「\(plan.name)」を削除しますか？",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("プランだけ削除", role: .destructive, action: deletePlan)
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("ルーティンと履歴は削除されず、通常のルーティンとして残ります。")
        }
        .alert("保存できませんでした", isPresented: Binding(
            get: { persistError != nil },
            set: { if !$0 { persistError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(persistError ?? "")
        }
    }

    private func startPendingRoutine() {
        guard let routine = routinePendingStart else { return }
        routinePendingStart = nil
        start(routine)
    }

    private func start(_ routine: Routine) {
        WorkoutStarter.start(
            routine: routine,
            steps: steps.filter { $0.routineId == routine.id },
            modelContext: modelContext,
            restStore: restStore,
            appDefaultRestSeconds: settings.defaultRestSeconds,
            runner: runnerViewModel
        )
    }

    /// Saved explicitly: an edit left to autosave was lost when the app was
    /// terminated right after renaming.
    private func renamePlan() {
        do {
            try SavedTrainingPlanStore.rename(plan, to: renameText, in: modelContext)
        } catch {
            persistError = "プラン名「\(renameText)」の保存に失敗しました: \(error.localizedDescription)"
        }
    }

    private func deletePlan() {
        let name = plan.name
        do {
            try SavedTrainingPlanStore.deletePlanKeepingRoutines(plan, in: modelContext)
            dismiss()
        } catch {
            persistError = "プラン「\(name)」の削除に失敗しました: \(error.localizedDescription)"
        }
    }
}

/// This week's progress against a saved plan, past weeks and the streak.
/// Worded as a record, never a demand: rest days are part of the plan.
private struct WeeklyPlanProgressSection: View {
    let progress: WeeklyPlanProgress

    var body: some View {
        if let week = progress.thisWeek {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(week.completedDays) / \(week.target)回")
                            .font(.title3.weight(.bold).monospacedDigit())
                        Spacer(minLength: 8)
                        Text(week.rate, format: .percent.precision(.fractionLength(0)))
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: week.rate)
                        .tint(AppTheme.accent)
                        .accessibilityHidden(true)
                    Text(Self.statusText(week))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if progress.streakWeeks >= 2 {
                        Label("\(progress.streakWeeks)週連続で達成", systemImage: "flame")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.accent)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            } header: {
                Text("今週の実行状況")
            } footer: {
                Text("このプランのDayを完了した日数です。中断したワークアウトとプラン外のワークアウトは含めません。")
            }

            if !progress.pastWeeks.isEmpty {
                Section("これまでの週") {
                    ForEach(progress.pastWeeks.prefix(7)) { past in
                        HStack {
                            Text(Self.weekLabel(past.weekStart))
                            Spacer(minLength: 8)
                            Text("\(past.completedDays) / \(past.target)回")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            Image(systemName: past.isAchieved ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(past.isAchieved ? AppTheme.accent : .secondary)
                                .accessibilityHidden(true)
                        }
                        .font(.subheadline)
                        .accessibilityElement(children: .combine)
                        .accessibilityValue(past.isAchieved ? "達成" : "")
                    }
                }
            }
        }
    }

    static func statusText(_ week: WeeklyPlanProgress.Week) -> String {
        var text: String
        if week.isAchieved {
            text = "今週の予定を達成しました。残りの日は休養に充てられます。"
        } else {
            text = "今週はあと\(week.target - week.completedDays)回の予定です。休養日も計画のうちです。"
        }
        if week.outsidePlanWorkouts > 0 { text += "\nプラン外のワークアウト: \(week.outsidePlanWorkouts)回" }
        return text
    }

    static func weekLabel(_ start: Date) -> String {
        start.formatted(Date.FormatStyle(locale: Locale(identifier: "ja_JP")).month(.defaultDigits).day()) + "の週"
    }
}
