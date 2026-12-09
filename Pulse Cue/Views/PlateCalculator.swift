//
//  PlateCalculator.swift
//  Pulse Cue
//
//  Which plates go on each side of a barbell for a target total. Pure: no
//  UI, no store, no network. The sheet (`PlateCalculatorSheet`) is the only
//  caller; it never writes a set by itself.
//

import Foundation

/// One plate weight the user owns, with how many *pairs* (one per side) they
/// have. Counting pairs, never single plates, means an odd stock can never
/// produce a lopsided bar.
struct PlateOption: Codable, Equatable, Identifiable {
    var weightKg: Double
    var isEnabled: Bool = true
    /// Pairs available; nil = as many as needed.
    var pairLimit: Int? = nil

    var id: Double { weightKg }
}

/// The calculator's saved setup. Stored on its own key so no other setting is
/// read, reset, or migrated by it.
struct PlateCalculatorSettings: Codable, Equatable {
    static let defaultPlates: [Double] = [25, 20, 15, 10, 5, 2.5, 1.25]
    static let barChoices: [Double] = [20, 15, 10, 5]

    var barKg: Double = 20
    var plates: [PlateOption] = defaultPlates.map { PlateOption(weightKg: $0) }

    static let defaultsKey = "settings.plateCalculator"

    /// A missing or unreadable value gives the defaults; nothing is written
    /// until the user changes something.
    static func load(from defaults: UserDefaults = .standard) -> PlateCalculatorSettings {
        guard let data = defaults.data(forKey: defaultsKey),
              let value = try? JSONDecoder().decode(PlateCalculatorSettings.self, from: data) else { return .init() }
        return value.normalized()
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(normalized()) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    /// Drops plates the calculator cannot use (see `PlateCalculator.plateUnits`),
    /// merges duplicates, sorts heaviest first, and falls back to a 20 kg bar
    /// for an unusable bar weight.
    func normalized() -> PlateCalculatorSettings {
        var seen = Set<Int>()
        var kept: [PlateOption] = []
        for plate in plates.sorted(by: { $0.weightKg > $1.weightKg }) {
            guard let units = PlateCalculator.plateUnits(plate.weightKg), seen.insert(units).inserted else { continue }
            var plate = plate
            plate.pairLimit = plate.pairLimit.map { min(max($0, 0), PlateCalculator.maxPairsPerPlate) }
            kept.append(plate)
        }
        let bar = PlateCalculator.centi(barKg) != nil ? (barKg * 100).rounded() / 100 : 20
        return PlateCalculatorSettings(barKg: bar, plates: kept)
    }
}

enum PlateCalculator {
    /// Plates are counted in 0.25 kg units: every common plate (0.25, 0.5,
    /// 1.25, 2.5 …) is one, and it keeps the search table small.
    static let unitCenti = 25
    static let maxPlateKg: Double = 50
    /// More pairs than any bar holds; also bounds the search.
    static let maxPairsPerPlate = 30
    static let maxPlateTypes = 12

    struct PlateCount: Equatable {
        let weightKg: Double
        /// Per side.
        let count: Int
    }

    struct Loadout: Equatable {
        let totalKg: Double
        let perSideKg: Double
        /// Heaviest first.
        let perSide: [PlateCount]
        var platesPerSide: Int { perSide.reduce(0) { $0 + $1.count } }
        var platesTotal: Int { platesPerSide * 2 }
    }

    struct Result: Equatable {
        let targetKg: Double
        let barKg: Double
        /// Equal to the target, if any loadout is.
        let exact: Loadout?
        /// Closest under the target (only when there is no exact one).
        let below: Loadout?
        /// Closest over the target (only when there is no exact one).
        let above: Loadout?

        var isExact: Bool { exact != nil }
        /// What to show first: the exact loadout, else the one under the
        /// target — never the heavier one unless nothing lighter exists.
        var best: Loadout? { exact ?? below ?? above }
        func difference(_ loadout: Loadout) -> Double { ((loadout.totalKg - targetKg) * 100).rounded() / 100 }
    }

    /// A kg value as whole hundredths, or nil if it is not a usable load.
    static func centi(_ kg: Double) -> Int? {
        guard kg.isFinite, kg >= 0, kg <= SetWeight.maximumKg else { return nil }
        return Int((kg * 100).rounded())
    }

    /// A plate weight in 0.25 kg units, or nil if it is not one the
    /// calculator takes (not positive, over 50 kg, or not a 0.25 kg step).
    static func plateUnits(_ kg: Double) -> Int? {
        guard kg.isFinite, kg > 0, kg <= maxPlateKg, let c = centi(kg), c % unitCenti == 0 else { return nil }
        return c / unitCenti
    }

    /// nil only when the target or bar is not a usable load.
    static func calculate(targetKg: Double, barKg: Double, plates: [PlateOption]) -> Result? {
        guard let target = centi(targetKg), let bar = centi(barKg) else { return nil }
        // Usable plate types, lightest first (the table is built in that order).
        var types: [(units: Int, kg: Double, pairs: Int)] = []
        for plate in plates where plate.isEnabled {
            guard let units = plateUnits(plate.weightKg), !types.contains(where: { $0.units == units }) else { continue }
            let pairs = min(max(plate.pairLimit ?? maxPairsPerPlate, 0), maxPairsPerPlate)
            if pairs > 0 { types.append((units, Double(units * unitCenti) / 100, pairs)) }
        }
        types.sort { $0.units < $1.units }
        types = Array(types.suffix(maxPlateTypes))

        let barOnly = Loadout(totalKg: Double(bar) / 100, perSideKg: 0, perSide: [])
        let resultTarget = Double(target) / 100, resultBar = Double(bar) / 100
        guard target > bar else {
            return target == bar
                ? Result(targetKg: resultTarget, barKg: resultBar, exact: barOnly, below: nil, above: nil)
                : Result(targetKg: resultTarget, barKg: resultBar, exact: nil, below: nil, above: barOnly)
        }

        // Per side, in units: under-or-equal and over-or-equal bounds.
        let gap = target - bar                       // both sides, centi
        let pairUnit = unitCenti * 2
        let floorSide = gap / pairUnit
        let ceilSide = (gap + pairUnit - 1) / pairUnit
        let heaviest = types.last?.units ?? 0
        let maxSide = min(ceilSide + heaviest, (centi(SetWeight.maximumKg)! - bar) / pairUnit)
        guard maxSide >= 0 else { return nil }

        // table[i][s]: fewest plates per side summing to s with the i
        // lightest types (Int.max = unreachable). Bounded: ≤ 13 × (≈ 2000 + 1).
        let unreachable = Int.max
        var table: [[Int]] = [[Int](repeating: unreachable, count: maxSide + 1)]
        table[0][0] = 0
        for type in types {
            let prev = table[table.count - 1]
            var next = prev
            if type.units <= maxSide {
                for s in 1...maxSide {
                    var k = 1
                    while k <= type.pairs, k * type.units <= s {
                        let p = prev[s - k * type.units]
                        if p != unreachable, p + k < next[s] { next[s] = p + k }
                        k += 1
                    }
                }
            }
            table.append(next)
        }
        let reach = table[table.count - 1]

        // Fewest plates; among those, as many heavy plates as possible.
        func loadout(_ side: Int) -> Loadout {
            var remaining = side, counts: [PlateCount] = []
            for i in stride(from: types.count, to: 0, by: -1) {
                let type = types[i - 1], goal = table[i][remaining]
                var k = min(type.pairs, remaining / type.units)
                while k > 0 {
                    let p = table[i - 1][remaining - k * type.units]
                    if p != unreachable, p + k == goal { break }
                    k -= 1
                }
                if k > 0 { counts.append(PlateCount(weightKg: type.kg, count: k)); remaining -= k * type.units }
            }
            let sideCenti = side * unitCenti
            return Loadout(totalKg: Double(bar + sideCenti * 2) / 100, perSideKg: Double(sideCenti) / 100, perSide: counts)
        }

        let exactSide = gap % pairUnit == 0 && floorSide <= maxSide && reach[floorSide] != unreachable ? floorSide : nil
        if let exactSide {
            return Result(targetKg: resultTarget, barKg: resultBar, exact: loadout(exactSide), below: nil, above: nil)
        }
        let below = (0...min(floorSide, maxSide)).reversed().first { reach[$0] != unreachable }
        let above = ceilSide <= maxSide ? (ceilSide...maxSide).first { reach[$0] != unreachable && $0 * pairUnit > gap } : nil
        return Result(targetKg: resultTarget, barKg: resultBar, exact: nil,
                      below: below.map(loadout), above: above.map(loadout))
    }
}
