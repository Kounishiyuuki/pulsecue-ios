//
//  WorkoutProgressView.swift
//  Pulse Cue
//
//  The "進捗" detail screen reached from Home. Read-only over History: this
//  week's volume, and per-exercise recent progress (latest vs previous reps
//  and a reps-only personal best; for timed exercises, latest / previous /
//  best workout duration). All figures come from the pure
//  `WorkoutProgress` derivations, recomputed on appear / History change — not
//  per body render. No chart, no invented metrics.
//

import SwiftUI
import SwiftData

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
    @State private var insights: [ExerciseProgressInsight] = []
    @State private var durationInsights: [ExerciseDurationProgressInsight] = []

    var body: some View {
        ZStack {
            PulseAtmosphericBackground().ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if summary.hasHistory {
                        weeklyCard
                        exerciseSection
                    } else {
                        emptyCard
                    }
                    Color.clear.frame(height: 8)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
        }
        .navigationTitle("進捗")
        .navigationBarTitleDisplayMode(.inline)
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
            // This screen also renders per-exercise insights, so the reps,
            // positions and exercise identities they are built from are part
            // of what "changed" means here.
            allSteps: allSteps
        )
    }

    private func recompute() {
        summary = HomeProgressSummary.make(sessions: sessions, results: stepResults, routines: routines)
        insights = WorkoutProgressQuery.exerciseInsights(steps: allSteps, sessions: sessions, results: stepResults, limit: 8)
        durationInsights = WorkoutProgressQuery.durationInsights(steps: allSteps, sessions: sessions, results: stepResults, limit: 8)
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

    // MARK: - Exercise progress

    private var exerciseSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PulseSectionHeader("種目の進捗", icon: "chart.line.uptrend.xyaxis")
            VStack(spacing: 12) {
                ForEach(insights) { insight in
                    exerciseRow(insight)
                }
                ForEach(durationInsights) { insight in
                    durationRow(insight)
                }
            }
        }
    }

    private func exerciseRow(_ insight: ExerciseProgressInsight) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(insight.exerciseName)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                trendTag(insight.trend)
            }
            // Side by side when it fits; stacked otherwise — at accessibility
            // sizes and on a narrow phone, "10 / 10 / 10 回" broke mid-value
            // (#318).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    repsMeta(insight)
                    Spacer(minLength: 8)
                    bestBadge(insight)
                }
                // The last resort: here a value may wrap rather than run off
                // the card (a five-set "10 / 10 / 10 / 10 / 10 回" at AX5).
                VStack(alignment: .leading, spacing: 6) {
                    repsMeta(insight, wraps: true)
                    bestBadge(insight).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .pulseCard()
    }

    /// A timed exercise: per-workout totals instead of rep lists, laid out
    /// like `exerciseRow`.
    private func durationRow(_ insight: ExerciseDurationProgressInsight) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(insight.exerciseName)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                trendTag(insight.trend)
            }
            // As the reps row: one line when it fits, stacked otherwise.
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

    private func repsText(_ reps: [Int]) -> String {
        reps.map(String.init).joined(separator: " / ") + " 回"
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

    private func bestBadge(_ insight: ExerciseProgressInsight) -> some View {
        Text("最多 \(insight.personalBestReps) 回")
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppTheme.accent)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(AppTheme.accentSoft))
            .fixedSize()
    }

    @ViewBuilder
    private func repsMeta(_ insight: ExerciseProgressInsight, wraps: Bool = false) -> some View {
        metaLabel("最新", repsText(insight.latestReps), wraps: wraps)
        if let previous = insight.previousReps {
            metaLabel("前回", repsText(previous), wraps: wraps)
        }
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
