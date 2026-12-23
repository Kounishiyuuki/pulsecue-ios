//
//  ExerciseGuideView.swift
//  Pulse Cue
//
//  Form Guide. For the 10 MVP-guided exercises this now shows an actual
//  RealityKit 3D movement demo (`Guide3DSection` → `Exercise3DViewer`)
//  ABOVE the authored Japanese text sections. The 3D is additive: the text
//  guide remains the authoritative instruction and renders even if the 3D
//  scene fails to construct. Exercises without a motion profile show text
//  only.
//
//  It reads nothing and writes nothing — opening or dismissing it creates
//  no `Routine`/`Step` and mutates no repository state. It is theme-aware
//  (system colors) and built for Dynamic Type + VoiceOver.
//

import SwiftUI

/// Presentation decisions for the Form Guide's "3D first" composition.
/// Pure and top-level so the fallback/discoverability rules are unit-testable
/// without constructing the SwiftUI view or a RealityKit scene.
enum FormGuidePresentation {
    /// Whether the text guide should start expanded. When there is no 3D demo
    /// to lead with, the text is the only instruction, so it opens immediately
    /// instead of hiding behind a collapsed disclosure. When a 3D demo exists,
    /// the text stays collapsed to keep the calm "3D first" one-purpose screen
    /// (it is auto-expanded at runtime only if the scene fails to render).
    static func instructionsInitiallyExpanded(hasMotionProfile: Bool) -> Bool {
        !hasMotionProfile
    }
}

struct ExerciseGuideView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let exerciseId: ExerciseID
#if DEBUG
    /// DEBUG-only: freeze the 3D demo at a fixed progress for deterministic
    /// screenshots. Always `nil` on production paths.
    var debugStaticProgress: Float? = nil
#endif
    @State private var instructionsExpanded: Bool

#if DEBUG
    init(
        exerciseId: ExerciseID,
        debugStaticProgress: Float? = nil,
        debugInstructionsExpanded: Bool = false
    ) {
        self.exerciseId = exerciseId
        self.debugStaticProgress = debugStaticProgress
        let noThreeD = ExerciseMotionLibrary.profile(for: exerciseId) == nil
        _instructionsExpanded = State(
            initialValue: debugInstructionsExpanded
                || FormGuidePresentation.instructionsInitiallyExpanded(hasMotionProfile: !noThreeD)
        )
    }
#else
    init(exerciseId: ExerciseID) {
        self.exerciseId = exerciseId
        let hasThreeD = ExerciseMotionLibrary.profile(for: exerciseId) != nil
        _instructionsExpanded = State(
            initialValue: FormGuidePresentation.instructionsInitiallyExpanded(hasMotionProfile: hasThreeD)
        )
    }
#endif

    private var exercise: Exercise? { ExerciseLibrary.exercise(for: exerciseId) }
    private var guide: ExerciseGuide? { FormGuideLibrary.guide(for: exerciseId) }
    private var motionProfile: ExerciseMotionProfile? { ExerciseMotionLibrary.profile(for: exerciseId) }

    var body: some View {
        NavigationStack {
            ZStack {
                PulseAtmosphericBackground()
                    .ignoresSafeArea()

                Group {
                    if let exercise, let guide {
                        content(exercise: exercise, guide: guide)
                    } else {
                        unavailable
                    }
                }
            }
            .navigationTitle("フォームガイド")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }

    // MARK: - Content

    private func content(exercise: Exercise, guide: ExerciseGuide) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header(exercise: exercise)

                if let motionProfile {
                    Guide3DSection(
                        profile: motionProfile,
                        reduceMotion: reduceMotion,
                        staticProgress: visualQAStaticProgress,
                        onSceneFailedChange: { failed in
                            // When the 3D demo can't render, the text guide is
                            // the only usable instruction — surface it at once
                            // instead of leaving it collapsed.
                            if failed { instructionsExpanded = true }
                        }
                    )
                    if let muscles = MuscleMap.forExercise(motionProfile.exerciseId) {
                        MuscleLegend(map: muscles)
                    }
                }

                instructionsDisclosure(guide)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var visualQAStaticProgress: Float? {
#if DEBUG
        debugStaticProgress
#else
        nil
#endif
    }

    private func header(exercise: Exercise) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(exercise.displayName)
                .font(.title.weight(.bold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            // Target body parts as readable text (not color-coded).
            FlowChips(labels: exercise.bodyParts.map(\.displayName))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("対象部位: " + exercise.bodyParts.map(\.displayName).joined(separator: "、"))

            if let equipmentText = equipmentContext(for: exercise) {
                Label(equipmentText, systemImage: "dumbbell")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func instructionsDisclosure(_ guide: ExerciseGuide) -> some View {
        DisclosureGroup(isExpanded: $instructionsExpanded) {
            VStack(alignment: .leading, spacing: 24) {
                Divider()
                section(title: "基本の動き", systemImage: "figure.strengthtraining.traditional") {
                    numberedList(guide.instructions)
                }
                section(title: "よくあるミス", systemImage: "exclamationmark.triangle") {
                    bulletList(guide.commonMistakes, bullet: "•")
                }
                section(title: "チェックポイント", systemImage: "checkmark.circle") {
                    bulletList(guide.safetyNotes, bullet: "✓")
                }
                disclaimer
            }
            .padding(.top, 16)
        } label: {
            Label(
                instructionsExpanded ? "テキストガイドを閉じる" : "テキストガイドを表示",
                systemImage: "text.book.closed"
            )
            .font(.headline)
            .foregroundStyle(.primary)
            .frame(minHeight: 44)
        }
        .tint(AppTheme.accent)
        .pulseGlass(level: .functional, padding: 16)
        .accessibilityHint("3Dの動きを文章でも確認できます")
    }

    private func section<Content: View>(
        title: String,
        systemImage: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func numberedList(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(index + 1)")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(AppTheme.accentFilled))
                        .accessibilityHidden(true)
                    Text(item)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("手順\(index + 1): \(item)")
            }
        }
    }

    private func bulletList(_ items: [String], bullet: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(bullet)
                        .font(.body.weight(.bold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(item)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var disclaimer: some View {
        Text(FormGuideLibrary.sharedDisclaimer)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
    }

    private var unavailable: some View {
        ContentUnavailableView(
            "ガイドは準備中です",
            systemImage: "book.closed",
            description: Text("この種目のフォームガイドはまだ用意されていません。")
        )
        .foregroundStyle(.primary)
    }

    // MARK: - Helpers

    /// Compatible equipment names from `MachineCatalog`, joined for a
    /// short "対応マシン" line. `nil` when none resolve.
    private func equipmentContext(for exercise: Exercise) -> String? {
        let names = exercise.compatibleMachineIds
            .compactMap { MachineCatalog.entry(for: $0)?.displayName }
        guard !names.isEmpty else { return nil }
        return "対応マシン: " + names.joined(separator: "、")
    }
}

/// Owns the RealityKit scene controller lifecycle for one guide viewing.
/// Isolated as its own view so the `@StateObject` is created only when a
/// motion profile exists, and is torn down on disappear. If the 3D scene
/// fails to construct, a concise non-blocking fallback is shown while the
/// surrounding text guide keeps working.
private struct Guide3DSection: View {
    let profile: ExerciseMotionProfile
    let reduceMotion: Bool
    /// Reports the 3D scene's failure state to the parent so it can reveal the
    /// text guide when the demo cannot render. Called on appear and on change.
    let onSceneFailedChange: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var envReduceMotion
    @StateObject private var controller: Exercise3DSceneController

    init(
        profile: ExerciseMotionProfile,
        reduceMotion: Bool,
        staticProgress: Float? = nil,
        onSceneFailedChange: @escaping (Bool) -> Void = { _ in }
    ) {
        self.profile = profile
        self.reduceMotion = reduceMotion
        self.onSceneFailedChange = onSceneFailedChange
        _controller = StateObject(
            wrappedValue: Exercise3DSceneController(
                profile: profile, reduceMotion: reduceMotion, staticProgress: staticProgress
            )
        )
    }

    var body: some View {
        Group {
            if controller.sceneFailed {
                fallback
            } else {
                Exercise3DViewer(controller: controller)
            }
        }
        // Keep the controller in sync if Reduce Motion changes at runtime so
        // the badge and the RealityKit playback never disagree.
        .onChange(of: envReduceMotion) { _, newValue in
            controller.setReduceMotion(newValue)
        }
        .onChange(of: controller.sceneFailed) { _, failed in
            onSceneFailedChange(failed)
        }
        .onAppear { onSceneFailedChange(controller.sceneFailed) }
        .onDisappear { controller.teardown() }
    }

    private var fallback: some View {
        Label(
            "3Dデモを表示できませんでした。下の説明を参考にしてください。",
            systemImage: "cube.transparent"
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
    }
}

/// Simple wrapping chip row for target body parts. Text-only, no
/// color-only meaning, wraps under Dynamic Type.
private struct FlowChips: View {
    let labels: [String]

    var body: some View {
        // A LazyVGrid adaptive layout keeps chips wrapping on narrow
        // screens and at large text sizes without manual width math.
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 64), spacing: 8, alignment: .leading)],
            alignment: .leading,
            spacing: 8
        ) {
            ForEach(labels, id: \.self) { label in
                Text(label)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(AppTheme.accent.opacity(0.15)))
                    .foregroundStyle(AppTheme.accent)
            }
        }
    }
}

/// Names the highlighted muscles by role. The marks differ in shape (filled
/// vs. outlined) as well as tint, and every name is spelled out, so the
/// highlight never has to be read from color alone.
struct MuscleLegend: View {
    let map: MuscleMap

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            row(title: "主働筋", regions: map.primary, mark: "circle.fill", tint: AppTheme.accent)
            if !map.secondary.isEmpty {
                row(title: "補助筋", regions: map.secondary, mark: "circle.dashed", tint: AppTheme.accent.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pulseCard(padding: 14)
    }

    private func row(title: String, regions: [MuscleRegion], mark: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: mark)
                .font(.caption.weight(.bold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text(Self.names(regions))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    static func names(_ regions: [MuscleRegion]) -> String {
        regions.map(\.displayName).joined(separator: "、")
    }
}
