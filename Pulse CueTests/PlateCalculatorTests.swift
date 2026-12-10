//
//  PlateCalculatorTests.swift
//  Pulse CueTests
//
//  The plate search (exact first, fewest plates, heavy plates first, the
//  nearest under / over otherwise), its saved setup, and the Runner's apply.
//

import Foundation
import SwiftData
import Testing
@testable import Pulse_Cue

@MainActor
struct PlateCalculatorTests {
    private let standard = PlateCalculatorSettings().plates

    private func calc(_ target: Double, bar: Double = 20, _ plates: [PlateOption]? = nil) throws -> PlateCalculator.Result {
        try #require(PlateCalculator.calculate(targetKg: target, barKg: bar, plates: plates ?? standard))
    }

    private func side(_ loadout: PlateCalculator.Loadout?) -> [Double: Int] {
        Dictionary(uniqueKeysWithValues: (loadout?.perSide ?? []).map { ($0.weightKg, $0.count) })
    }

    @Test func hundredOnATwentyBarIsFortyPerSide() throws {
        let r = try calc(100)
        #expect(r.isExact)
        #expect(r.exact?.perSideKg == 40)
        #expect(side(r.exact) == [25: 1, 15: 1])
        #expect(r.exact?.platesTotal == 4)
        #expect(r.exact?.totalKg == 100)
    }

    @Test func theBarAloneNeedsNoPlates() throws {
        let r = try calc(20)
        #expect(r.isExact && r.exact?.perSide.isEmpty == true && r.exact?.totalKg == 20)
    }

    @Test func underTheBarOffersOnlyTheBar() throws {
        let r = try calc(15)
        #expect(!r.isExact && r.below == nil && r.above?.totalKg == 20)
        #expect(r.best?.totalKg == 20)
    }

    @Test func fractionalPlatesAddUp() throws {
        let r = try calc(62.5)
        #expect(r.isExact)
        #expect(side(r.exact) == [20: 1, 1.25: 1])
    }

    @Test func noExactMatchGivesTheNearestUnderAndOver() throws {
        let r = try calc(101)
        #expect(!r.isExact)
        #expect(r.below?.totalKg == 100 && r.above?.totalKg == 102.5)
        #expect(r.best?.totalKg == 100, "never heavier unless asked")
        #expect(r.difference(r.below!) == -1)
    }

    @Test func disabledPlatesAreNotUsed() throws {
        let plates = standard.map { var p = $0; p.isEnabled = p.weightKg != 25; return p }
        let r = try calc(70, plates)
        #expect(r.isExact && side(r.exact)[25] == nil && side(r.exact) == [20: 1, 5: 1])
    }

    @Test func pairLimitsAreRespected() throws {
        let plates = [PlateOption(weightKg: 20, pairLimit: 1), PlateOption(weightKg: 10, pairLimit: 1)]
        let r = try calc(140, plates)                     // needs 60/side, only 30 owned
        #expect(!r.isExact && r.below?.totalKg == 80 && r.above == nil)
    }

    @Test func pairsMeanAnOddStockNeverLoadsOneSide() throws {
        // One pair of 10 = two plates, one per side; a 30 kg/side target
        // cannot borrow a third 10.
        let plates = [PlateOption(weightKg: 10, pairLimit: 1)]
        let r = try calc(80, plates)
        #expect(!r.isExact && r.below?.totalKg == 40)
        #expect(r.below.map { $0.perSide.allSatisfy { $0.count <= 1 } } == true)
    }

    @Test func greedyMissesWhatTheSearchFinds() throws {
        // 30/side with 25, 15, 15 (no 5): greedy takes 25 and gets stuck.
        let plates = [PlateOption(weightKg: 25), PlateOption(weightKg: 15, pairLimit: 2)]
        let r = try calc(80, plates)
        #expect(r.isExact && side(r.exact) == [15: 2])
    }

    @Test func fewestPlatesWin() throws {
        // 20/side: one 20 beats 15+5 and 10+10.
        let r = try calc(60)
        #expect(side(r.exact) == [20: 1])
    }

    @Test func tiesGoToHeavierPlatesDeterministically() throws {
        // 30/side in two plates: 25+5 or 20+10 or 15+15 — heaviest first.
        let a = try calc(80), b = try calc(80)
        #expect(side(a.exact) == [25: 1, 5: 1])
        #expect(a == b)
    }

    @Test func invalidInputDoesNotCrash() {
        for bad in [Double.nan, .infinity, -.infinity, -5, 2000] {
            #expect(PlateCalculator.calculate(targetKg: bad, barKg: 20, plates: standard) == nil)
            #expect(PlateCalculator.calculate(targetKg: 100, barKg: bad, plates: standard) == nil)
        }
        let junk = [PlateOption(weightKg: .nan), PlateOption(weightKg: -10), PlateOption(weightKg: 0),
                    PlateOption(weightKg: 0.3), PlateOption(weightKg: 500), PlateOption(weightKg: 10, pairLimit: -3)]
        let r = PlateCalculator.calculate(targetKg: 100, barKg: 20, plates: junk)
        #expect(r?.isExact == false && r?.below?.totalKg == 20)
    }

    @Test func noPlatesLeavesTheBar() throws {
        let r = try calc(100, [])
        #expect(r.below?.totalKg == 20 && r.above == nil)
    }

    @Test func theHeaviestLoadStaysWithinTheCeilingAndIsFast() throws {
        let tiny = standard + [PlateOption(weightKg: 0.25), PlateOption(weightKg: 0.5)]
        let start = Date()
        let r = try calc(SetWeight.maximumKg, tiny)
        #expect(r.best.map { $0.totalKg <= SetWeight.maximumKg } == true)
        #expect(r.best.map { $0.perSide.allSatisfy { $0.count <= PlateCalculator.maxPairsPerPlate } } == true)
        #expect(Date().timeIntervalSince(start) < 2)
        let odd = try calc(999.99, tiny)
        #expect(!odd.isExact && odd.below != nil)
    }

    @Test func theCustomBarIsUsed() throws {
        let r = try calc(57.5, bar: 7.5)
        #expect(r.isExact && r.exact?.perSideKg == 25)
    }

    // MARK: Saved setup

    @Test func settingsRoundTripAndDefaultWhenMissing() throws {
        let defaults = try #require(UserDefaults(suiteName: "test.plates.\(UUID().uuidString)"))
        #expect(PlateCalculatorSettings.load(from: defaults) == PlateCalculatorSettings())
        #expect(defaults.object(forKey: PlateCalculatorSettings.defaultsKey) == nil, "loading writes nothing")
        var s = PlateCalculatorSettings()
        s.barKg = 15
        s.plates.append(PlateOption(weightKg: 0.5, pairLimit: 2))
        s.plates[0].isEnabled = false
        s.save(to: defaults)
        let back = PlateCalculatorSettings.load(from: defaults)
        #expect(back.barKg == 15)
        #expect(back.plates.first { $0.weightKg == 0.5 }?.pairLimit == 2)
        #expect(back.plates.first { $0.weightKg == 25 }?.isEnabled == false)
    }

    @Test func savingTheSetupLeavesOtherSettingsAlone() throws {
        let defaults = try #require(UserDefaults(suiteName: "test.plates.\(UUID().uuidString)"))
        defaults.set(90, forKey: "settings.defaultRestSeconds")
        PlateCalculatorSettings().save(to: defaults)
        #expect(defaults.integer(forKey: "settings.defaultRestSeconds") == 90)
    }

    @Test func unreadableSetupFallsBackToDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "test.plates.\(UUID().uuidString)"))
        defaults.set(Data("nope".utf8), forKey: PlateCalculatorSettings.defaultsKey)
        #expect(PlateCalculatorSettings.load(from: defaults) == PlateCalculatorSettings())
    }

    @Test func normalizingDropsUnusablePlatesAndBars() {
        let s = PlateCalculatorSettings(barKg: .nan, plates: [PlateOption(weightKg: 10), PlateOption(weightKg: 10),
                                                              PlateOption(weightKg: 0.3), PlateOption(weightKg: 20, pairLimit: 99)])
        let n = s.normalized()
        #expect(n.barKg == 20)
        #expect(n.plates.map(\.weightKg) == [20, 10])
        #expect(n.plates[0].pairLimit == PlateCalculator.maxPairsPerPlate)
    }
}

/// The Runner's apply: the on-screen set only, as the weight entry would.
@MainActor
struct RunnerPlateWeightTests {
    private func running() throws -> (RunnerViewModel, ModelContext) {
        let schema = Schema([Routine.self, Step.self, Session.self, StepResult.self, DayLog.self])
        let context = ModelContext(try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]))
        let routine = Routine(name: "Plates")
        context.insert(routine)
        context.insert(Step(routineId: routine.id, order: 0, title: "ベンチプレス", sets: 2, repsTarget: 5, restSeconds: 0))
        try context.save()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.plates.runner.\(UUID().uuidString)")!)
        settings.notificationsEnabled = false
        let vm = RunnerViewModel(settings: settings)
        vm.configure(modelContext: context)
        vm.start(routine: routine)
        return (vm, context)
    }

    @Test func applySetsTheCurrentWeightOnlyAndRecordsNothing() throws {
        let (vm, context) = try running()
        defer { vm.endSessionEarly() }
        let target = try #require(vm.plateWeightTarget)
        #expect(vm.applyPlateWeight(82.5, expecting: target))
        #expect(vm.currentWeightKg == 82.5)
        #expect(vm.currentSetIndex == 0 && vm.phase == .exercise)
        #expect(try context.fetch(FetchDescriptor<StepResult>()).isEmpty)
        #expect(vm.restDeadline == nil)
    }

    @Test func aTargetForAnEarlierSetIsRefused() throws {
        let (vm, _) = try running()
        defer { vm.endSessionEarly() }
        let first = try #require(vm.plateWeightTarget)
        vm.handle(action: .complete, context: try #require(vm.completeContext))
        // Rest 0: straight on to the next set (or a rest phase); either way
        // the first set's target is no longer the one on screen.
        #expect(vm.plateWeightTarget != first)
        let before = vm.currentWeightKg
        #expect(!vm.applyPlateWeight(120, expecting: first))
        #expect(vm.currentWeightKg == before)
    }

    @Test func anEndedWorkoutIsRefused() throws {
        let (vm, _) = try running()
        let target = try #require(vm.plateWeightTarget)
        vm.endSessionEarly()
        #expect(vm.plateWeightTarget == nil)
        #expect(!vm.applyPlateWeight(60, expecting: target))
    }
}
