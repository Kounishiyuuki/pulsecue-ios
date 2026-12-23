//
//  ExerciseStrengthDetailView.swift
//  Pulse Cue
//
//  One exercise's strength history: a chart of the chosen metric over the
//  chosen period, its personal bests, and every workout's figures. Read-only;
//  everything comes from the `ExerciseStrengthHistory` it is handed.
//

import SwiftUI
import Charts

struct ExerciseStrengthDetailView: View {
    let history: ExerciseStrengthHistory

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var metric: StrengthMetric?
    @State private var range: ChartRange = .sixMonths

    enum ChartRange: String, CaseIterable, Identifiable {
        case threeMonths, sixMonths, oneYear, all
        var id: String { rawValue }
        var title: String {
            switch self {
            case .threeMonths: return "3か月"
            case .sixMonths: return "6か月"
            case .oneYear: return "1年"
            case .all: return "すべて"
            }
        }
        var months: Int? {
            switch self {
            case .threeMonths: return 3
            case .sixMonths: return 6
            case .oneYear: return 12
            case .all: return nil
            }
        }
    }

    private var selectedMetric: StrengthMetric { metric ?? history.primaryMetric }

    /// Points in range that have the selected metric, oldest first.
    private var chartPoints: [StrengthSessionPoint] {
        let start = range.months.flatMap { Calendar.current.date(byAdding: .month, value: -$0, to: .now) }
        return history.points.filter { point in
            point.value(selectedMetric) != nil && (start.map { point.date >= $0 } ?? true)
        }
    }

    var body: some View {
        ZStack {
            PulseAtmosphericBackground().ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    chartCard
                    trendCard
                    bestsSection
                    sessionsSection
                    Color.clear.frame(height: 8)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
        }
        .navigationTitle(history.exerciseName)
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Chart

    private var chartCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if history.metrics.count > 1 {
                Picker("指標", selection: Binding(get: { selectedMetric }, set: { metric = $0 })) {
                    ForEach(history.metrics) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            if history.evaluation != .load {
                Text(history.evaluation == .bodyweight
                     ? "自重の種目は、追加した重量ではなく回数で評価します。"
                     : "アシストの重量は負荷ではないため、回数で評価します。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if chartPoints.count >= 2 {
                chart
            } else {
                Text(chartPoints.isEmpty
                     ? "この期間に\(selectedMetric.title)の記録はありません。"
                     : "記録が2回以上になると推移を表示します。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
                    .multilineTextAlignment(.center)
            }
            Picker("期間", selection: $range) {
                ForEach(ChartRange.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if selectedMetric == .estimatedOneRepMax {
                Text("推定1RMは、各セットの重量と回数から Epley 式で求めた目安です（12回以下のセットのみ）。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .pulseGlass(level: .hero, cornerRadius: AppTheme.heroRadius, padding: 0)
    }

    private var chart: some View {
        let points = chartPoints
        // Earliest wins a tie, as on the best cards and in the records.
        let bestId = points.max { lhs, rhs in
            let l = lhs.value(selectedMetric)!, r = rhs.value(selectedMetric)!
            return l != r ? l < r : lhs.date > rhs.date
        }?.id
        let values = points.compactMap { $0.value(selectedMetric) }
        let lower = values.min() ?? 0, upper = values.max() ?? 1
        let pad = max((upper - lower) * 0.15, selectedMetric == .bestReps ? 1 : 2.5)
        return Chart(points) { point in
            let value = point.value(selectedMetric) ?? 0
            LineMark(x: .value("日付", point.date), y: .value(selectedMetric.title, value))
                .foregroundStyle(AppTheme.accent)
                .interpolationMethod(.monotone)
            PointMark(x: .value("日付", point.date), y: .value(selectedMetric.title, value))
                // Primary reads in both appearances; size, not color alone, marks the best.
                .foregroundStyle(point.id == bestId ? Color.primary : AppTheme.accent)
                .symbolSize(point.id == bestId ? 110 : 30)
                .accessibilityLabel(point.date.formatted(.dateTime.year().month(.defaultDigits).day()))
                .accessibilityValue(StrengthFormat.spoken(value, selectedMetric) + (point.id == bestId ? "、ベスト" : ""))
        }
        .chartYScale(domain: max(0, lower - pad)...(upper + pad))
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.2))
                AxisValueLabel {
                    if let number = value.as(Double.self) {
                        Text(selectedMetric == .volume ? WorkoutProgressView.compactKg(number) : SetWeight.number(number.rounded()))
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: dynamicTypeSize.isAccessibilitySize ? 2 : 4)) { _ in
                // Greedy drops a label rather than overlapping or clipping it.
                AxisValueLabel(format: .dateTime.month(.defaultDigits).day(), collisionResolution: .greedy(minimumSpacing: 6))
            }
        }
        .frame(height: dynamicTypeSize.isAccessibilitySize ? 240 : 190)
        .accessibilityLabel("\(selectedMetric.title)の推移")
    }

    // MARK: - Trend

    /// Plateau / decline / progress over the recent comparable workouts, worded
    /// as a possibility. Nothing when there is too little to judge.
    @ViewBuilder
    private var trendCard: some View {
        let trend = StrengthTrendAssessor.assess(history)
        if let summary = trend.summary(metric: StrengthTrendAssessor.metric(for: history)) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: trendIcon(trend))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(trendColor(trend))
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(trendTitle(trend)).font(.subheadline.weight(.semibold))
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .pulseCard()
            .accessibilityElement(children: .combine)
        }
    }

    private func trendTitle(_ trend: StrengthTrend) -> String {
        switch trend {
        case .progressing: return "伸びています"
        case .plateau: return "停滞の可能性"
        case .declining: return "下がり気味"
        case .insufficientData: return ""
        }
    }

    private func trendIcon(_ trend: StrengthTrend) -> String {
        switch trend {
        case .progressing: return "arrow.up.right"
        case .plateau: return "arrow.right"
        case .declining, .insufficientData: return "arrow.down.right"
        }
    }

    private func trendColor(_ trend: StrengthTrend) -> Color {
        switch trend {
        case .progressing: return .green
        case .plateau: return .secondary
        case .declining, .insufficientData: return .orange
        }
    }

    // MARK: - Bests

    private var bestsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PulseSectionHeader("自己ベスト", icon: "trophy")
            let columns = dynamicTypeSize.isAccessibilitySize
                ? [GridItem(.flexible())]
                : [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                ForEach(history.metrics) { metric in
                    bestCard(metric)
                }
            }
        }
    }

    private func bestCard(_ metric: StrengthMetric) -> some View {
        let best = history.best(metric)
        let value = best?.value(metric)
        let text: String = {
            guard let value else { return "—" }
            if metric == .topWeight, let reps = best?.topWeightReps { return "\(SetWeight.display(value)) × \(reps)" }
            return StrengthFormat.value(value, metric)
        }()
        return VStack(alignment: .leading, spacing: 4) {
            Text(metric.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(text)
                .font(.title3.weight(.bold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(best.map { $0.date.formatted(.dateTime.year().month(.defaultDigits).day()) } ?? "記録なし")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .pulseCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(metric.title)のベスト")
        .accessibilityValue(value.map { v in
            var spoken = StrengthFormat.spoken(v, metric)
            if metric == .topWeight, let reps = best?.topWeightReps { spoken += "、\(reps)回" }
            return spoken + "、" + best!.date.formatted(.dateTime.year().month(.defaultDigits).day())
        } ?? "記録なし")
    }

    // MARK: - Sessions

    private var sessionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PulseSectionHeader("ワークアウトごとの記録", icon: "list.bullet")
            VStack(spacing: 10) {
                ForEach(history.points.reversed()) { point in
                    sessionRow(point)
                }
            }
        }
    }

    private func sessionRow(_ point: StrengthSessionPoint) -> some View {
        let parts = sessionParts(point)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(point.date.formatted(Date.FormatStyle(locale: Locale(identifier: "ja_JP")).year().month(.defaultDigits).day().weekday(.abbreviated)))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                Text("\(point.workingSetCount) セット")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(parts.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .pulseCard()
        .accessibilityElement(children: .combine)
    }

    private func sessionParts(_ point: StrengthSessionPoint) -> [String] {
        var parts: [String] = []
        if let kg = point.topWeightKg, let reps = point.topWeightReps {
            parts.append("最大 \(SetWeight.display(kg)) × \(reps)")
        }
        if let estimate = point.estimatedOneRepMaxKg {
            parts.append("1RM \(SetWeight.display(estimate))")
        }
        if history.evaluation != .load, let reps = point.bestReps {
            parts.append("最多 \(reps) 回")
        }
        if point.volumeKg > 0 {
            parts.append("ボリューム \(WorkoutCompletionSummary.volumeText(point.volumeKg))")
        }
        if parts.isEmpty, let reps = point.bestReps {
            parts.append("最多 \(reps) 回")
        }
        return parts
    }
}
