//
//  WorkoutProgressView.swift
//  Pulse Cue
//
//  The "進捗" screen reached from Home and Training. Read-only over History:
//  this week's totals and lifted volume, the last eight weeks' volume, recent
//  personal records, and every exercise trained, each opening its own
//  strength history (`ExerciseStrengthDetailView`). All figures come from the
//  pure `WorkoutProgress` / `StrengthProgress` derivations, recomputed on
//  appear and when History changes — never per body render.
//

import SwiftUI
import SwiftData
import Charts

struct WorkoutProgressView: View {
    @EnvironmentObject private var dataScope: WorkoutDataScopeResolver
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Query(sort: [SortDescriptor(\Session.startedAt, order: .reverse)])
    private var allSessions: [Session]
    @Query private var allStepResults: [StepResult]
    @Query private var allRoutines: [Routine]
    private var routines: [Routine] { dataScope.scope.visible(allRoutines) }
    @Query private var allSteps: [Step]

    /// Progress is a claim about the signed-in account's own training.
    private var sessions: [Session] { dataScope.scope.visible(allSessions) }
    private var stepResults: [StepResult] { dataScope.scope.visible(allStepResults) }

    @State private var summary: HomeProgressSummary = .empty
    @State private var histories: [ExerciseStrengthHistory] = []
    @State private var durationInsights: [ExerciseDurationProgressInsight] = []
    @State private var weeklyVolumes: [WeeklyVolume] = []
    @State private var recentRecords: [PersonalRecord] = []
    @State private var searchText = ""

    var body: some View {
        ZStack {
            PulseAtmosphericBackground().ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !summary.hasHistory {
                        emptyCard
                    } else if isSearching {
                        exerciseSection
                    } else {
                        weeklyCard
                        if !recentRecords.isEmpty { recordsSection }
                        exerciseSection
                    }
                    Color.clear.frame(height: 8)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
        }
        .navigationTitle("進捗")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "種目を検索")
        .task { recompute() }
        .onChange(of: progressSignature) { _, _ in recompute() }
    }

    /// What the cached figures are derived from — row identity and the scope,
    /// not row counts. Counting is what let an account switch between two
    /// people with the same number of workouts leave the previous account's
    /// totals on screen.
    private var progressSignature: ScopedProgressSignature {
        ScopedProgressSignature(
            scope: dataScope.scope,
            allSessions: allSessions,
            allResults: allStepResults,
            routines: routines,
            // This screen also renders per-exercise figures, so the reps,
            // weights, positions and exercise identities they are built from
            // are part of what "changed" means here.
            allSteps: allSteps
        )
    }

    private func recompute() {
        summary = HomeProgressSummary.make(sessions: sessions, results: stepResults, routines: routines)
        histories = StrengthProgressQuery.histories(steps: allSteps, sessions: sessions, results: stepResults)
        durationInsights = WorkoutProgressQuery.durationInsights(steps: allSteps, sessions: sessions, results: stepResults, limit: .max)
        weeklyVolumes = WeeklyVolumeQuery.weeks(steps: allSteps, sessions: sessions, results: stepResults)
        recentRecords = Array(StrengthProgressQuery.recentRecords(histories: histories).prefix(5))
    }

    private var isSearching: Bool { !query.isEmpty }
    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var visibleHistories: [ExerciseStrengthHistory] {
        isSearching ? histories.filter { $0.exerciseName.localizedCaseInsensitiveContains(query) } : histories
    }

    private var visibleDurationInsights: [ExerciseDurationProgressInsight] {
        isSearching ? durationInsights.filter { $0.exerciseName.localizedCaseInsensitiveContains(query) } : durationInsights
    }

    // MARK: - Weekly

    private var weeklyCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("今週")
                .font(.title3.weight(.bold))
            // Standard sizes: four across when they fit, two by two on a
            // narrow phone (SE), where four across split "1:42:00" (#318).
            // Accessibility sizes: always two by two, and a value too wide
            // for its half scales down rather than running off the card.
            if dynamicTypeSize.isAccessibilitySize {
                twoByTwo(fixed: false)
            } else {
                ViewThatFits(in: .horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 12) {
                        GridRow {
                            stat("\(summary.weeklyWorkoutCount)", "回数", fixed: true)
                            stat("\(summary.weeklyTrainingDays)", "日数", fixed: true)
                            stat("\(summary.weeklyCompletedSets)", "セット", fixed: true)
                            stat(weeklyDuration, "合計時間", fixed: true)
                        }
                    }
                    twoByTwo(fixed: true)
                }
            }
            if weeklyVolumes.contains(where: { $0.volumeKg > 0 }) {
                Divider().opacity(0.4)
                volumeChart
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .pulseGlass(level: .hero, cornerRadius: AppTheme.heroRadius, padding: 0)
    }

    private var weeklyDuration: String {
        DateUtils.formatDuration(seconds: max(0, summary.weeklyDurationSeconds))
    }

    private func twoByTwo(fixed: Bool) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 12) {
            GridRow {
                stat("\(summary.weeklyWorkoutCount)", "回数", fixed: fixed)
                stat("\(summary.weeklyTrainingDays)", "日数", fixed: fixed)
            }
            GridRow {
                stat("\(summary.weeklyCompletedSets)", "セット", fixed: fixed)
                stat(weeklyDuration, "合計時間", fixed: fixed)
            }
        }
    }

    /// `fixed`: never wrapped, so `ViewThatFits` can tell four across does
    /// not fit. Otherwise one line that scales down before it would clip.
    private func stat(_ value: String, _ label: String, fixed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.title3.weight(.bold)).foregroundStyle(.primary)
                .lineLimit(1).minimumScaleFactor(fixed ? 1 : 0.5)
                .fixedSize(horizontal: fixed, vertical: false)
            Text(label).font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: fixed, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var thisWeekVolume: Double { weeklyVolumes.last?.volumeKg ?? 0 }

    private var volumeChart: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Side by side when it fits; stacked at large sizes, where the
            // value otherwise broke between the number and "kg".
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    volumeTitle
                    Spacer(minLength: 8)
                    volumeValue.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    volumeTitle
                    volumeValue.lineLimit(1).minimumScaleFactor(0.6)
                }
            }
            .accessibilityElement(children: .combine)
            Chart(weeklyVolumes) { week in
                BarMark(
                    x: .value("週", week.weekStart, unit: .weekOfYear),
                    y: .value("総ボリューム", week.volumeKg)
                )
                .foregroundStyle(week.id == weeklyVolumes.last?.id ? AppTheme.accent : AppTheme.accent.opacity(0.35))
                .cornerRadius(3)
                .accessibilityLabel(Self.weekLabel(week.weekStart))
                .accessibilityValue("\(SetWeight.number(week.volumeKg))キログラム、\(week.workoutCount)回")
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .weekOfYear, count: 2)) { _ in
                    AxisValueLabel(format: .dateTime.month(.defaultDigits).day(), centered: true)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.2))
                    AxisValueLabel {
                        if let kg = value.as(Double.self) { Text(Self.compactKg(kg)) }
                    }
                }
            }
            .frame(height: dynamicTypeSize.isAccessibilitySize ? 180 : 120)
            .accessibilityLabel("直近8週間の総ボリューム")
            Text("ウォームアップとドロップを含む、重量 × 回数の合計です。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var volumeTitle: some View {
        Text("総ボリューム").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }

    private var volumeValue: some View {
        Text(WorkoutCompletionSummary.volumeText(thisWeekVolume)).font(.headline.monospacedDigit())
    }

    static func weekLabel(_ start: Date) -> String {
        "\(start.formatted(.dateTime.month(.defaultDigits).day()))からの週"
    }

    /// "7.5k" from 1,000 up so the axis stays narrow; exact values are in the
    /// header and in VoiceOver.
    static func compactKg(_ kg: Double) -> String {
        kg >= 1_000 ? "\(SetWeight.number((kg / 100).rounded() / 10))k" : SetWeight.number(kg.rounded())
    }

    // MARK: - Records

    private var recordsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PulseSectionHeader("最近の自己ベスト", icon: "trophy")
            VStack(spacing: 10) {
                ForEach(recentRecords) { record in
                    PersonalRecordRow(record: record)
                }
            }
        }
    }

    // MARK: - Exercises

    private var exerciseSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PulseSectionHeader("種目の進捗", icon: "chart.line.uptrend.xyaxis")
            if visibleHistories.isEmpty && visibleDurationInsights.isEmpty {
                Text(isSearching ? "「\(query)」に一致する種目はありません。" : "回数を記録した種目がまだありません。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .pulseCard()
            }
            VStack(spacing: 12) {
                ForEach(visibleHistories) { history in
                    NavigationLink {
                        ExerciseStrengthDetailView(history: history)
                    } label: {
                        strengthRow(history)
                    }
                    .buttonStyle(.plain)
                }
                ForEach(visibleDurationInsights) { insight in
                    durationRow(insight)
                }
            }
        }
    }

    private func strengthRow(_ history: ExerciseStrengthHistory) -> some View {
        let metric = history.primaryMetric
        let latest = history.points.last { $0.value(metric) != nil }?.value(metric)
        let best = history.best(metric)?.value(metric)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(history.exerciseName)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                trendTag(history.trend(metric))
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    strengthMeta(metric: metric, latest: latest, history: history)
                    Spacer(minLength: 8)
                    if let best { bestBadge(metric: metric, value: best) }
                }
                VStack(alignment: .leading, spacing: 6) {
                    strengthMeta(metric: metric, latest: latest, history: history, wraps: true)
                    if let best { bestBadge(metric: metric, value: best).fixedSize(horizontal: false, vertical: true) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .pulseCard()
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("推移と自己ベストを表示します")
    }

    @ViewBuilder
    private func strengthMeta(metric: StrengthMetric, latest: Double?, history: ExerciseStrengthHistory, wraps: Bool = false) -> some View {
        if let latest {
            metaLabel(metric.title, StrengthFormat.value(latest, metric), wraps: wraps)
        }
        metaLabel("最終", history.lastTrained.formatted(.dateTime.month(.defaultDigits).day()), wraps: wraps)
    }

    private func bestBadge(metric: StrengthMetric, value: Double) -> some View {
        Text("ベスト \(StrengthFormat.value(value, metric))")
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppTheme.accent)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(AppTheme.accentSoft))
            .fixedSize()
    }

    /// A timed exercise: per-workout totals instead of strength figures.
    private func durationRow(_ insight: ExerciseDurationProgressInsight) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(insight.exerciseName)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                trendTag(insight.trend)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    durationMeta(insight)
                    Spacer(minLength: 8)
                    durationBest(insight)
                }
                VStack(alignment: .leading, spacing: 6) {
                    durationMeta(insight, wraps: true)
                    durationBest(insight).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .pulseCard()
    }

    @ViewBuilder
    private func durationMeta(_ insight: ExerciseDurationProgressInsight, wraps: Bool = false) -> some View {
        metaLabel("最新", SetDuration.text(insight.latestSeconds), wraps: wraps)
        if let previous = insight.previousSeconds {
            metaLabel("前回", SetDuration.text(previous), wraps: wraps)
        }
    }

    private func durationBest(_ insight: ExerciseDurationProgressInsight) -> some View {
        Text("ベスト \(SetDuration.text(insight.bestSeconds))")
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppTheme.accent)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(AppTheme.accentSoft))
            .fixedSize()
    }

    /// Unwrapped so the layouts above can tell when a row does not fit;
    /// `wraps` for the last, stacked layout, where nothing is left to try.
    private func metaLabel(_ title: String, _ value: String, wraps: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(title).font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            Text(value).font(.caption).foregroundStyle(.primary)
        }
        .fixedSize(horizontal: !wraps, vertical: true)
    }

    @ViewBuilder
    private func trendTag(_ trend: ExerciseProgressInsight.Trend) -> some View {
        switch trend {
        case .up:
            tag("上昇", "arrow.up.right", .green)
        case .down:
            tag("低下", "arrow.down.right", .orange)
        case .flat:
            tag("維持", "arrow.right", .secondary)
        case .unknown:
            EmptyView()
        }
    }

    private func tag(_ text: String, _ icon: String, _ color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
    }

    // MARK: - Empty

    private var emptyCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("まだトレーニング記録がありません", systemImage: "sparkles")
                .font(.headline)
            Text("ワークアウトを完了すると、今週の実績や種目ごとの進捗がここに表示されます。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .pulseCard()
    }
}

// MARK: - Shared formatting and rows

enum StrengthFormat {
    /// "93.3 kg", "6,420 kg", "12 回".
    static func value(_ value: Double, _ metric: StrengthMetric) -> String {
        switch metric {
        case .estimatedOneRepMax, .topWeight: return SetWeight.display(value)
        case .volume: return WorkoutCompletionSummary.volumeText(value)
        case .bestReps: return "\(Int(value)) 回"
        }
    }

    /// What VoiceOver reads for a value.
    static func spoken(_ value: Double, _ metric: StrengthMetric) -> String {
        metric == .bestReps ? "\(Int(value))回" : "\(SetWeight.number(value))キログラム"
    }

    /// "80 kg × 5" for a top-weight record, the plain value otherwise.
    static func recordValue(_ record: PersonalRecord) -> String {
        if record.metric == .topWeight, let reps = record.reps {
            return "\(SetWeight.display(record.value)) × \(reps)"
        }
        return value(record.value, record.metric)
    }
}

/// One personal record: exercise, metric, new value and the best it beat.
struct PersonalRecordRow: View {
    let record: PersonalRecord
    var showsDate = true

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "trophy.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(AppTheme.accent)
                .frame(width: 32, height: 32)
                .background(Circle().fill(AppTheme.accentSoft))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.exerciseName)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(StrengthFormat.recordValue(record))
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .pulseCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(record.exerciseName)、\(record.metric.title)の自己ベスト")
        .accessibilityValue(spokenValue)
    }

    private var detail: String {
        var parts = ["\(record.metric.title)", "前回ベスト \(StrengthFormat.value(record.previousBest, record.metric))"]
        if showsDate { parts.append(record.date.formatted(.dateTime.month(.defaultDigits).day())) }
        return parts.joined(separator: " · ")
    }

    private var spokenValue: String {
        var text = StrengthFormat.spoken(record.value, record.metric)
        if record.metric == .topWeight, let reps = record.reps { text += "、\(reps)回" }
        text += "。前回ベストは\(StrengthFormat.spoken(record.previousBest, record.metric))"
        if showsDate { text += "、\(record.date.formatted(.dateTime.month(.defaultDigits).day()))" }
        return text
    }
}
