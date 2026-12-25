//
//  TodayTrainingCard.swift
//  Pulse Cue
//
//  Everything about today's training, in one place, with one obvious action.
//
//  Home used to spread this across four competing surfaces: a filled 開始
//  button, a Gym/Quick Plan card with three CTAs of its own, a progress card
//  with a "repeat last workout" button, and a weekly stats row. All of them
//  looked equally important, so opening Home meant choosing a *feature*
//  rather than doing the thing you came to do.
//
//  The rule here is one primary action at a time, decided by state rather
//  than offered as a menu:
//
//    a workout is running  →  続ける
//    routines exist        →  ワークアウトを開始
//    nothing yet           →  メニューを作る
//
//  Plan creation is real and stays reachable, but it is secondary: it sits
//  behind a disclosure that reveals the existing `TodayGymPlanCard`
//  unchanged — same states, same Quick Plan flow, same gym switching. Nothing
//  about how a plan is generated was touched; it simply stopped competing
//  with starting one.
//

import SwiftUI

/// What Home needs to know about today's training. Pure presentation: every
/// value is derived from state the app already owns.
struct HomeTrainingSummary: Equatable {
    /// A workout is in progress right now.
    let isRunning: Bool
    /// Current exercise, when running. Shown as progress, not as an action.
    let currentStepTitle: String?
    let currentSet: Int?
    let totalSets: Int?
    /// Whether the picker this card leads to has anything in it.
    ///
    /// Not "are there any Routine rows": Quick Plan writes
    /// `.workoutGenerated` routines that never appear in the library, and
    /// counting those produced a Start button that opened an empty list.
    /// `RoutineLibrary` answers the same question the picker does.
    let hasRoutines: Bool
    /// Name of the most recently completed workout, if any.
    let lastWorkoutName: String?

    /// Today's training, as both screens build it.
    ///
    /// Home and Training each assembled this from the same six expressions,
    /// which meant either was free to answer "is there anything to start"
    /// differently from the other — and from the picker the button opens. The
    /// two screens must agree: the card, its label and its action are the
    /// same on both, so the inputs have to be too.
    ///
    /// Nothing is fetched here. Callers pass what their queries already hold.
    static func make(
        runner: RunnerViewModel,
        routines: [Routine],
        lastWorkoutName: String?
    ) -> HomeTrainingSummary {
        HomeTrainingSummary(
            isRunning: runner.isRunning,
            currentStepTitle: runner.currentStep?.title,
            currentSet: runner.currentStep.map { _ in runner.currentSetIndex + 1 },
            totalSets: runner.currentStep?.sets,
            // `RoutineLibrary` and not `routines.isEmpty`: Quick Plan writes
            // `.workoutGenerated` routines that never appear in the library,
            // and counting those produced a Start button that opened an empty
            // picker.
            hasRoutines: RoutineLibrary.hasStartable(routines),
            lastWorkoutName: lastWorkoutName
        )
    }
}

struct TodayTrainingCard: View {
    let summary: HomeTrainingSummary
    /// Start or resume. Owned by `TodayView`; this view never touches the
    /// Runner or creates a Session.
    let onPrimaryAction: () -> Void
    /// Starts a Free Workout. When set, the card offers it beside the
    /// routine start as an equal choice; `TodayView` passes it only while
    /// nothing is in progress, so a resume always wins.
    var onStartFreeWorkout: (() -> Void)? = nil
    var isFreeWorkoutBusy = false

    @State private var showsPlanOptions = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            statusLine

            if let onStartFreeWorkout, !summary.isRunning {
                startChoices(onStartFreeWorkout)
            } else {
                primaryButton
            }

            // With nothing to start, the primary CTA *is* the create action,
            // so the secondary row would repeat it under the same name and
            // send the user somewhere else. One label, one destination.
            if Self.showsPlanDisclosure(for: summary, expanded: showsPlanOptions) {
                planOptions
            }
        }
        .padding(16)
        .pulseCard()
        .accessibilityElement(children: .contain)
    }

    /// 「トレーニングを開始」: the routine start and Free Workout as two
    /// equal tiles — same size, type, color and tap area. Side by side when
    /// they fit, stacked otherwise (large text).
    private func startChoices(_ startFree: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("トレーニングを開始")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            let routine = startTile(
                title: summary.hasRoutines ? "ワークアウト" : "メニューを作る",
                caption: summary.hasRoutines ? "ルーティンから開始" : "ルーティンを用意",
                systemImage: "list.bullet.rectangle",
                accessibilityLabel: primaryAccessibilityLabel,
                action: primaryAction
            )
            let free = startTile(
                title: "フリーワークアウト",
                caption: "自由に種目を追加",
                systemImage: "square.and.pencil",
                accessibilityLabel: "フリーワークアウトを開始",
                action: startFree
            )
            .disabled(isFreeWorkoutBusy)
            if isAccessibilitySize {
                VStack(spacing: 10) { routine; free }
            } else {
                // Equal heights: the taller tile sets both.
                HStack(spacing: 10) { routine; free }
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func startTile(
        title: String,
        caption: String,
        systemImage: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .bold))
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
                Text(caption)
                    .font(.caption)
                    .opacity(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.white)
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(AppTheme.accentFilled)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
    }

    private var primaryButton: some View {
            Button(action: primaryAction) {
                HStack(spacing: 10) {
                    if !isAccessibilitySize {
                        Image(systemName: summary.isRunning ? "figure.run" : "play.fill")
                            .font(.system(size: 15, weight: .bold))
                    }
                    Text(primaryTitle)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(
                            maxWidth: .infinity,
                            alignment: isAccessibilitySize ? .center : .leading
                        )
                    if !isAccessibilitySize {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .bold))
                            .opacity(0.85)
                    }
                }
                .foregroundStyle(.white)
                .padding(.vertical, 15)
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(AppTheme.accentFilled)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(primaryAccessibilityLabel)
    }

    /// True from the first accessibility size upward.
    private var isAccessibilitySize: Bool { dynamicTypeSize.isAccessibilitySize }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                headerIcon
                headerTitle
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 4) {
                headerIcon
                headerTitle
            }
        }
    }

    private var headerIcon: some View {
        Image(systemName: "figure.strengthtraining.traditional")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AppTheme.accent)
            .accessibilityHidden(true)
    }

    private var headerTitle: some View {
        Text("今日のトレーニング")
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// One line of context, never more. During a workout it is the exercise
    /// you are on; otherwise it is what you last did, or nothing at all.
    @ViewBuilder
    private var statusLine: some View {
        if summary.isRunning, let title = summary.currentStepTitle {
            let setText = setProgressText
            Text(setText.map { "\(title)・\($0)" } ?? title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(
                    setText.map { "実行中 \(title) \($0)" } ?? "実行中 \(title)"
                )
        } else if !summary.hasRoutines {
            Text("まだメニューがありません")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else if let last = summary.lastWorkoutName {
            Text("前回: \(last)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                // Wraps at accessibility sizes rather than losing the name,
                // which is the only thing this line carries.
                .lineLimit(isAccessibilitySize ? 3 : 1)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var setProgressText: String? {
        guard let set = summary.currentSet, let total = summary.totalSets, total > 0 else {
            return nil
        }
        return "\(set)/\(total) セット"
    }

    /// Plan creation, deliberately behind one tap.
    ///
    /// `TodayGymPlanCard` is reused as-is rather than reimplemented: it holds
    /// the gym state machine, the Quick Plan entry and the body-part flow, and
    /// none of that changed. It simply no longer sits at the same level as
    /// starting a workout.
    private var planOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                setPlanOptions(!showsPlanOptions)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                    Text(showsPlanOptions ? "作成方法を閉じる" : "メニューを作る")
                        .font(.subheadline.weight(.semibold))
                    Image(systemName: showsPlanOptions ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.bold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(AppTheme.accent)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showsPlanOptions ? "作成方法を閉じる" : "メニューを作る")

            if showsPlanOptions {
                TodayGymPlanCard()
            }
        }
    }

    // MARK: - CTA contract
    //
    // Static so the rules can be tested directly. A test that only checked
    // the summary values it was handed would pass no matter what the card
    // rendered, which is the mistake these replace.

    /// The one filled action, chosen by state. Never more than one.
    static func primaryTitle(for summary: HomeTrainingSummary) -> String {
        if summary.isRunning { return "続ける" }
        return summary.hasRoutines ? "ワークアウトを開始" : "メニューを作る"
    }

    /// With no startable routine there is nothing to start, so the primary
    /// button opens the creation options instead of the empty picker.
    static func primaryOpensPlanOptions(for summary: HomeTrainingSummary) -> Bool {
        !summary.isRunning && !summary.hasRoutines
    }

    /// Whether the secondary 「メニューを作る」 row is shown.
    ///
    /// Hidden while it would duplicate the primary CTA's label, and hidden
    /// mid-workout, where the only thing to offer is 続ける.
    static func showsPlanDisclosure(
        for summary: HomeTrainingSummary,
        expanded: Bool
    ) -> Bool {
        if summary.isRunning { return expanded }
        return summary.hasRoutines || expanded
    }

    private var primaryTitle: String { Self.primaryTitle(for: summary) }

    private var primaryOpensPlanOptions: Bool {
        Self.primaryOpensPlanOptions(for: summary)
    }

    private func primaryAction() {
        guard primaryOpensPlanOptions else {
            onPrimaryAction()
            return
        }
        setPlanOptions(true)
    }

    /// Respects Reduce Motion: the disclosure still opens, it just does not
    /// animate for someone who asked the system not to.
    private func setPlanOptions(_ open: Bool) {
        if reduceMotion {
            showsPlanOptions = open
        } else {
            withAnimation(.easeInOut(duration: 0.2)) { showsPlanOptions = open }
        }
    }

    private var primaryAccessibilityLabel: String {
        if summary.isRunning { return "実行中のワークアウトを続ける" }
        return summary.hasRoutines ? "ワークアウトを開始" : "メニューを作る"
    }
}
