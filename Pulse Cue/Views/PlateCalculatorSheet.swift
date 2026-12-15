//
//  PlateCalculatorSheet.swift
//  Pulse Cue
//
//  A small sheet opened from a set's weight: target → plates per side. It
//  edits nothing but its own setup (`PlateCalculatorSettings`); the set's
//  weight changes only through `onApply`, which the caller re-validates.
//

import SwiftUI

struct PlateCalculatorSheet: View {
    /// Shown as context when opened from a set.
    let exerciseTitle: String?
    /// Called with the loadout's total; nil hides the apply button. Returns
    /// false when the set can no longer take it (moved, logged, ended).
    let onApply: ((Double) -> Bool)?

    @Environment(\.dismiss) private var dismiss
    @State private var targetKg: Double
    @State private var settings = PlateCalculatorSettings.load()
    @State private var useAbove = false
    @State private var showSetup = false
    @State private var entry: Entry?
    @State private var entryText = ""
    @State private var applyFailed = false

    private enum Entry: Identifiable { case target, bar, plate; var id: Self { self } }

    init(exerciseTitle: String? = nil, initialKg: Double?, onApply: ((Double) -> Bool)? = nil) {
        self.exerciseTitle = exerciseTitle
        self.onApply = onApply
        _targetKg = State(initialValue: SetWeight.validated(initialKg) ?? 20)
    }

    private var result: PlateCalculator.Result? {
        PlateCalculator.calculate(targetKg: targetKg, barKg: settings.barKg, plates: settings.plates)
    }

    private var shown: PlateCalculator.Loadout? {
        guard let result else { return nil }
        if useAbove, !result.isExact, let above = result.above { return above }
        return result.best
    }

    var body: some View {
        NavigationStack {
            List {
                targetSection
                if let result, let shown { resultSection(result, shown) }
                setupSection
            }
            .navigationTitle("プレート計算")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(onApply == nil ? "閉じる" : "キャンセル") { dismiss() }
                }
            }
            .onChange(of: settings) { _, new in new.save() }
            .onChange(of: targetKg) { _, _ in useAbove = false }
            .alert(entryTitle, isPresented: Binding(get: { entry != nil }, set: { if !$0 { entry = nil } })) {
                TextField("例: 60", text: $entryText).keyboardType(.decimalPad)
                Button("設定") { commitEntry() }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text(entry == .plate ? "0.25 kg 単位、50 kg まで" : "0〜\(SetWeight.number(SetWeight.maximumKg)) kg")
            }
            .alert("重量を適用できませんでした", isPresented: $applyFailed) {
                Button("閉じる") { dismiss() }
            } message: {
                Text("このセットは移動・記録・終了などで変わったため、重量は変更していません。")
            }
        }
        .pulsePreferredColorScheme()
    }

    // MARK: Sections

    private var targetSection: some View {
        Section {
            if let exerciseTitle {
                Text(exerciseTitle).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                stepButton("−2.5", label: "2.5キログラム減らす") { setTarget(targetKg - 2.5) }
                Button {
                    begin(.target, SetWeight.number(targetKg))
                } label: {
                    VStack(spacing: 2) {
                        Text("目標").font(.caption).foregroundStyle(.secondary)
                        Text(SetWeight.display(targetKg)).font(.title2.weight(.bold)).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("目標重量 \(SetWeight.number(targetKg))キログラム")
                .accessibilityHint("タップして重量を入力")
                stepButton("+2.5", label: "2.5キログラム増やす") { setTarget(targetKg + 2.5) }
            }
            .accessibilityIdentifier("plateCalculator.target")
        }
    }

    private func resultSection(_ result: PlateCalculator.Result, _ loadout: PlateCalculator.Loadout) -> some View {
        Section {
            BarbellDiagram(loadout: loadout)
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)

            LabeledContent("片側", value: SetWeight.display(loadout.perSideKg))
            if loadout.perSide.isEmpty {
                Text("プレートなし（バーのみ）").foregroundStyle(.secondary)
            } else {
                ForEach(loadout.perSide, id: \.weightKg) { plate in
                    LabeledContent(SetWeight.display(plate.weightKg), value: "片側 \(plate.count) 枚")
                        .accessibilityElement(children: .combine)
                }
                LabeledContent("左右合計", value: "\(loadout.platesTotal) 枚")
            }
            LabeledContent("総重量（バー \(SetWeight.number(result.barKg)) kg 込み）") {
                Text(SetWeight.display(loadout.totalKg)).font(.headline).monospacedDigit()
            }
            .accessibilityIdentifier("plateCalculator.total")

            if !result.isExact { mismatchRows(result, loadout) }

            if let onApply {
                Button {
                    if onApply(loadout.totalKg) { dismiss() } else { applyFailed = true }
                } label: {
                    Text("\(SetWeight.display(loadout.totalKg)) をセットに適用").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accentFilled)
                .accessibilityIdentifier("plateCalculator.apply")
            }
        } footer: {
            Text("左右対称に付ける前提です。")
        }
    }

    @ViewBuilder
    private func mismatchRows(_ result: PlateCalculator.Result, _ loadout: PlateCalculator.Loadout) -> some View {
        let diff = result.difference(loadout)
        Label("目標と一致しません（差 \(diff > 0 ? "+" : "")\(SetWeight.number(diff)) kg）", systemImage: "exclamationmark.triangle")
            .foregroundStyle(AppTheme.warning)
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
        if result.below != nil, let above = result.above {
            // Heavier than asked only on an explicit choice.
            Button(useAbove ? "目標以下の構成に戻す" : "目標を超える構成を表示（\(SetWeight.display(above.totalKg))）") {
                useAbove.toggle()
            }
        }
    }

    private var setupSection: some View {
        Section {
            Menu {
                ForEach(PlateCalculatorSettings.barChoices, id: \.self) { kg in
                    Button(SetWeight.display(kg)) { settings.barKg = kg }
                }
                Button("任意の重量…") { begin(.bar, SetWeight.number(settings.barKg)) }
            } label: {
                LabeledContent("バー", value: SetWeight.display(settings.barKg))
            }
            .accessibilityIdentifier("plateCalculator.bar")

            DisclosureGroup("使えるプレート", isExpanded: $showSetup) {
                ForEach($settings.plates) { $plate in
                    PlateOptionRow(plate: $plate)
                }
                .onDelete { settings.plates.remove(atOffsets: $0) }
                Button("プレートを追加…") { begin(.plate, "") }
                Button("初期設定に戻す", role: .destructive) { settings.plates = PlateCalculatorSettings().plates }
            }
        } footer: {
            Text("枚数は左右1組（2枚）を1として数えます。")
        }
    }

    // MARK: Helpers

    private func stepButton(_ title: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold)).monospacedDigit().frame(minWidth: 56, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(label)
    }

    private func setTarget(_ kg: Double) {
        if let valid = SetWeight.validated(kg) { targetKg = valid }
    }

    private var entryTitle: String {
        switch entry {
        case .target: return "目標重量（kg）"
        case .bar: return "バー重量（kg）"
        case .plate: return "プレート重量（kg）"
        case nil: return ""
        }
    }

    private func begin(_ kind: Entry, _ text: String) {
        entryText = text
        entry = kind
    }

    private func commitEntry() {
        guard let kind = entry, let kg = SetWeight.parse(entryText) else { return }
        switch kind {
        case .target: targetKg = kg
        case .bar: settings.barKg = kg
        case .plate:
            guard PlateCalculator.plateUnits(kg) != nil, !settings.plates.contains(where: { $0.weightKg == kg }) else { return }
            settings.plates.append(PlateOption(weightKg: kg))
            settings = settings.normalized()
        }
    }
}

/// One owned plate weight: on/off and how many pairs, or unlimited.
private struct PlateOptionRow: View {
    @Binding var plate: PlateOption

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(SetWeight.display(plate.weightKg), isOn: $plate.isEnabled)
            if plate.isEnabled {
                HStack {
                    Toggle("枚数を制限", isOn: Binding(
                        get: { plate.pairLimit != nil },
                        set: { plate.pairLimit = $0 ? 1 : nil }
                    ))
                    .font(.subheadline)
                }
                if let limit = plate.pairLimit {
                    Stepper(value: Binding(get: { limit }, set: { plate.pairLimit = $0 }),
                            in: 0...PlateCalculator.maxPairsPerPlate) {
                        Text("\(limit) 組（\(limit * 2) 枚）").font(.subheadline).monospacedDigit()
                    }
                }
            }
        }
    }
}

/// The bar from the sleeve outward: one side drawn, sized by weight, each
/// plate labelled — colour is never the only cue.
private struct BarbellDiagram: View {
    let loadout: PlateCalculator.Loadout
    @ScaledMetric(relativeTo: .caption) private var maxHeight: CGFloat = 96

    private var plates: [Double] { loadout.perSide.flatMap { Array(repeating: $0.weightKg, count: $0.count) } }

    var body: some View {
        // Scrolls rather than squeezes when a side holds many plates.
        ScrollView(.horizontal, showsIndicators: false) { bar }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(plates.isEmpty ? "バーのみ" : "片側のプレート " + plates.map { "\(SetWeight.number($0))キロ" }.joined(separator: "、"))
    }

    private var bar: some View {
        HStack(spacing: 2) {
            Capsule().fill(Color.secondary.opacity(0.6)).frame(width: 36, height: 10)
            Rectangle().fill(Color.secondary).frame(width: 6, height: 28)
            ForEach(Array(plates.enumerated()), id: \.offset) { _, kg in
                RoundedRectangle(cornerRadius: 3)
                    .fill(kg >= 10 ? AppTheme.accent : AppTheme.accent.opacity(0.55))
                    .frame(width: kg >= 10 ? 16 : 11, height: max(26, maxHeight * min(1, CGFloat(kg / 25).squareRoot())))
                    .overlay {
                        Text(SetWeight.number(kg))
                            .font(.system(size: 9, weight: .bold).monospacedDigit())
                            .foregroundStyle(AppTheme.onAccent)
                            .rotationEffect(.degrees(-90))
                            .fixedSize()
                    }
            }
            Capsule().fill(Color.secondary.opacity(0.6)).frame(width: 24, height: 10)
        }
        .frame(height: maxHeight)
        .padding(.vertical, 4)
    }
}
