//
//  TrainingView.swift
//  Pulse Cue
//
//  The root of the トレーニング tab.
//
//  Opening Training used to mean opening a routine picker — 「ルーティンを選択」
//  and a list. That is the right screen for choosing what to do *next week*,
//  but not for the question people actually arrive with, which is whether
//  they are training today and how far through it they are.
//
//  Top to bottom:
//
//    Today       what is running or ready to start, and the one action for it
//    その他の機能  one row into `TrainingMoreView`
//    Plan        the routine library
//
//  History is a tap away in the toolbar.
//
//  More sits *above* the library rather than below it, and that is the whole
//  reason it is a single row: the library is unbounded, so anything after it
//  gets further away the more routines someone saves. Above it, the cost of
//  reaching Gym or the machine catalogue is the same at one routine and at
//  twenty. A single entry rather than the six destinations, because raising
//  the group must not spend the first screenful on choices needed
//  occasionally.
//
//  The Today card is `TodayTrainingCard`, the same component Home uses. Not
//  for reuse's sake: it owns the rule that there is one primary action and
//  which one it is, and a second implementation here is exactly how Home and
//  Training would come to disagree about whether you can start a workout.
//  That card owns the screen's only filled action — which is why the routine
//  library's empty-state Create is deliberately quieter (see
//  `RoutineLibraryPlaceholder`).
//

import SwiftData
import SwiftUI

struct TrainingView: View {
    @EnvironmentObject private var runnerViewModel: RunnerViewModel
    @EnvironmentObject private var dataScope: WorkoutDataScopeResolver

    /// Re-present the Runner for an already-active workout. Owned by
    /// `ContentView`, exactly as Home's is, so starting from either tab is
    /// the same lifecycle and neither creates a second Session.
    let onResumeRunner: () -> Void

    /// The tab's routines, and the only query over them on this screen.
    ///
    /// Three things need them — the Today card's "is there anything to
    /// start", the progress summary's routine names, and the library below —
    /// and each of those used to be free to fetch its own. Same descriptor as
    /// the library's was, so ordering is unchanged.
    @Query(sort: [SortDescriptor(\Routine.updatedAt, order: .reverse)])
    private var allRoutines: [Routine]
    private var routines: [Routine] { dataScope.scope.visible(allRoutines) }
    @Query(sort: [SortDescriptor(\Session.startedAt, order: .reverse)])
    private var allSessions: [Session]
    @Query private var allStepResults: [StepResult]

    /// The signed-in account's training, and only theirs.
    private var sessions: [Session] { dataScope.scope.visible(allSessions) }
    private var stepResults: [StepResult] { dataScope.scope.visible(allStepResults) }

    @State private var progressSummary: HomeProgressSummary = .empty
    /// Free Workout's start / resume card state.
    @StateObject private var freeWorkout = FreeWorkoutLauncher()
    @State private var showRoutinePicker = false
    @State private var pendingRoutine: Routine?

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [AppTheme.deepSpace.opacity(0.95), AppTheme.screenBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    TodayTrainingCard(
                        summary: trainingSummary,
                        onPrimaryAction: primaryAction
                    )

                    // Start, or resume / discard one left in progress.
                    FreeWorkoutEntryCard(launcher: freeWorkout)

                    moreEntry

                    planSection

                    Color.clear.frame(height: 24)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
        }
        .navigationTitle("トレーニング")
        .navigationBarTitleDisplayMode(.large)
        // History stays one tap away, where the tab-bar reorganisation put it.
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    HistoryView()
                } label: {
                    Label("履歴", systemImage: "clock.arrow.circlepath")
                }
                .accessibilityLabel("履歴")
            }
        }
        .freeWorkoutScreen(freeWorkout)
        .sheet(isPresented: $showRoutinePicker, onDismiss: startPendingRoutine) {
            RoutinePickerSheet(onSelect: { pendingRoutine = $0 })
        }
        .task { recomputeProgressSummary() }
        .onChange(of: progressSignature) { _, _ in recomputeProgressSummary() }
        .pulsePreferredColorScheme()
    }

    // MARK: - Today

    /// The same summary Home builds, through the same constructor.
    private var trainingSummary: HomeTrainingSummary {
        HomeTrainingSummary.make(
            runner: runnerViewModel,
            routines: routines,
            lastWorkoutName: progressSummary.lastWorkout?.routineName
        )
    }

    /// Resume an active workout, or open the picker. Never both, and never a
    /// second Session — the decision belongs to `TodayTrainingCard`.
    private func primaryAction() {
        if runnerViewModel.isRunning {
            onResumeRunner()
        } else {
            showRoutinePicker = true
        }
    }

    private func startPendingRoutine() {
        guard let routine = pendingRoutine else { return }
        pendingRoutine = nil
        runnerViewModel.start(routine: routine)
    }

    /// Refresh signal for the cached summary.
    ///
    /// Counting rows missed two things the summary shows: the completion of a
    /// workout, which mutates an existing `Session` rather than adding one,
    /// and the name of the routine it was — see `changeSignature`.
    private var progressSignature: ScopedProgressSignature {
        ScopedProgressSignature(
            scope: dataScope.scope,
            allSessions: allSessions,
            allResults: allStepResults,
            routines: routines
        )
    }

    private func recomputeProgressSummary() {
        progressSummary = HomeProgressSummary.make(
            sessions: sessions, results: stepResults, routines: routines
        )
    }

    // MARK: - Plan

    /// The routine library, unchanged and one section below today's action.
    ///
    /// Embedded rather than pushed: the routines *are* the plan, and hiding
    /// them behind another tap would trade one problem for a worse one. What
    /// changed is only that they no longer arrive before the question of
    /// whether you are training right now.
    private var planSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            PulseSectionHeader("プラン", icon: "list.bullet.rectangle")
            RoutineLibrarySection(routines: routines)
        }
    }

    // MARK: - More

    /// One row, at a fixed distance from the top, into `TrainingMoreView`.
    ///
    /// The six destinations used to be listed here in full, below the routine
    /// library — so the distance to My Gym or the machine catalogue grew with
    /// the number of routines the user had saved. Someone who used the app
    /// more had a harder time reaching them.
    ///
    /// This sits above the library instead, where the cost is the same at one
    /// routine and at twenty. A single row rather than the six: the point of
    /// putting it high is to make the group reachable, not to spend the first
    /// screenful on choices that are needed occasionally. It is deliberately
    /// quieter than the Today card above it — a plain row with a chevron, not
    /// a second thing competing for the first action of the session.
    private var moreEntry: some View {
        NavigationLink {
            TrainingMoreView()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "ellipsis.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 26)

                VStack(alignment: .leading, spacing: 3) {
                    Text("その他の機能")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("ジム・種目ライブラリ・進捗・週間プラン")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(AppTheme.cardBackground.opacity(0.5))
            )
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
        // 「その他の機能」 alone says nothing about what is behind it, so the
        // destinations are read out as the hint rather than left to be
        // discovered by opening it.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("その他の機能")
        .accessibilityHint("マイジム、種目ライブラリ、マシンカタログ、進捗、週間プラン、AI プラン相談")
        .accessibilityAddTraits(.isButton)
    }
}
