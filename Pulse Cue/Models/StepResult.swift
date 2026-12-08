//
//  StepResult.swift
//  Pulse Cue
//
//  Created by Codex.
//

import Foundation
import SwiftData

@Model
final class StepResult {
    @Attribute(.unique) var id: UUID
    var sessionId: UUID
    var stepId: UUID
    var setIndex: Int
    var done: Bool
    var actualReps: Int?
    var memo: String?
    /// Sync owner, mirroring `Session.ownerAccountID` for the parent session.
    ///
    /// The truth lives on the session; it is duplicated here because the
    /// server's `step_results` row carries `user_id` of its own (composite key
    /// `(user_id, id)`, composite FK `(user_id, session_id)`), and because
    /// there is no SwiftData relationship to traverse — `sessionId` is a plain
    /// UUID. `AccountScopedSyncStore` is the only writer, and it never leaves
    /// a result owned by an account other than its session's.
    var ownerAccountID: UUID?
    /// Load actually used for this set, in kilograms (schema V12+). `nil` means
    /// not recorded — every pre-V12 result, skipped sets, and sets the user
    /// left blank. `0` is a real value ("no added load"), never a stand-in for
    /// "unknown". Not the body weight on `DayLog.weightKg`.
    var weightKg: Double?
    /// How many sets this step was planned for when this session ran it
    /// (schema V13+). `Step.sets` is the live, editable value, so it cannot
    /// say what an earlier session planned. Every result of one
    /// (session, step) carries the same value: the first one written takes
    /// `step.sets`, later ones copy it. `nil` for every pre-V13 result —
    /// unknown, and never backfilled or guessed.
    var plannedSetsAtExecution: Int?
    /// The exercise this step was when this session ran it (schema V14+):
    /// `Step.exerciseId` / `Step.title` are live and change on a Runner
    /// replacement or a Routine edit, so they cannot say what an earlier
    /// session did. Same rule as `plannedSetsAtExecution`: the first result of
    /// one (session, step) takes the step's values, later ones copy them, and
    /// an existing result's values are never rewritten. `nil` for every
    /// pre-V14 result — unknown, never backfilled from the live step.
    var exerciseIdAtExecution: String?
    var exerciseTitleAtExecution: String?
    /// How long a done set of a timed exercise actually ran, in seconds
    /// (schema V15+). Always > 0 when present; `nil` for every other set, and
    /// for every timed set recorded before V15 or without a duration — such a
    /// set still reads as "実施済み", never as a guessed time.
    var actualDurationSeconds: Int?
    /// Reps in reserve (RIR) the user reported for a done rep-counted set
    /// (schema V16+): 0...4, where 4 means "4+". `nil` means not recorded —
    /// every pre-V16 result, skipped sets, timed sets, and sets the user left
    /// blank — never a guessed value. Not required to complete a set; set
    /// only through `StepResultWriter.recordRepsInReserve`.
    var repsInReserve: Int?
    /// What kind of set this was (schema V17+), as a `WorkoutSetType` raw
    /// value. `nil` means a working set: every pre-V17 result, and every set
    /// stored as working (working is always written as `nil`). Read through
    /// `setType`; set only through `StepResultWriter`. Timed sets never carry
    /// one. Independent of `Step.isWarmup`, which marks a whole exercise.
    var setTypeRaw: String?
    /// The working set this drop belongs to, by its `StepResult.id` (schema
    /// V18+). Only a drop carries one, and only when its parent was recorded
    /// and could be told for certain; `nil` otherwise — every pre-V18 result,
    /// a drop whose parent was not recorded yet, and a stray drop. A drop with
    /// `nil` reads its parent from position (`DropParentLink`). Set only by
    /// `DropParentLink.linkMissing`; never rewritten to another parent.
    var dropParentResultId: UUID?
    /// The superset the set was recorded in, and its exercise's 0-based
    /// position in that group (schema V19+). Taken from the step when the
    /// set is recorded and never rewritten, like the other `*AtExecution`
    /// values, so a later routine edit never moves a past set into or out of
    /// a group. `nil` for both: not in a superset — every pre-V19 result.
    /// Unrelated to `dropParentResultId`.
    var supersetGroupIdAtExecution: UUID?
    var supersetPositionAtExecution: Int?

    init(
        id: UUID = UUID(),
        sessionId: UUID,
        stepId: UUID,
        setIndex: Int,
        done: Bool,
        actualReps: Int? = nil,
        memo: String? = nil,
        ownerAccountID: UUID? = nil,
        weightKg: Double? = nil,
        plannedSetsAtExecution: Int? = nil,
        exerciseIdAtExecution: String? = nil,
        exerciseTitleAtExecution: String? = nil,
        actualDurationSeconds: Int? = nil,
        repsInReserve: Int? = nil,
        setTypeRaw: String? = nil,
        dropParentResultId: UUID? = nil,
        supersetGroupIdAtExecution: UUID? = nil,
        supersetPositionAtExecution: Int? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.stepId = stepId
        self.setIndex = setIndex
        self.done = done
        self.actualReps = actualReps
        self.memo = memo
        self.ownerAccountID = ownerAccountID
        self.weightKg = weightKg
        self.plannedSetsAtExecution = plannedSetsAtExecution
        self.exerciseIdAtExecution = exerciseIdAtExecution
        self.exerciseTitleAtExecution = exerciseTitleAtExecution
        self.actualDurationSeconds = actualDurationSeconds
        self.repsInReserve = repsInReserve
        self.setTypeRaw = setTypeRaw
        self.dropParentResultId = dropParentResultId
        self.supersetGroupIdAtExecution = supersetGroupIdAtExecution
        self.supersetPositionAtExecution = supersetPositionAtExecution
    }

    /// The set's kind as stored: `nil` and any value this version does not
    /// know read as working, so an unknown value never counts as a warm-up.
    /// Reading never rewrites `setTypeRaw`.
    var setType: WorkoutSetType { WorkoutSetType(storedRawValue: setTypeRaw) }
}

/// Whether a set was a warm-up or a working set. Only these two exist;
/// working is the default and is what every set without a stored kind is.
enum WorkoutSetType: String, CaseIterable {
    case warmup
    case working
    /// A drop of the working set above it: the nearest working row before it
    /// in `setIndex` order, with only drops between. Recorded like any set,
    /// counted in volume and reps, never performance (`WorkingSetSelection`).
    /// A build without this case reads it as working.
    case drop

    init(storedRawValue: String?) {
        self = storedRawValue.flatMap(WorkoutSetType.init(rawValue:)) ?? .working
    }

    /// What `StepResult.setTypeRaw` stores: working as `nil`, so a working
    /// set reads the same whether it predates V17 or not.
    var storedRawValue: String? { self == .working ? nil : rawValue }
}

/// How a set row is numbered once warm-ups exist: a warm-up reads "W" and
/// takes no number; a working set is numbered among the working sets only.
/// Display only — `setIndex` is never renumbered.
///
/// One rule for the Free Workout screen and History. A working set's number
/// is its `setIndex + 1` minus the warm-ups before it in the same record, so
/// rows without warm-ups read exactly as before ("セット 3" stays 3 even when
/// a Runner record has an unrecorded set before it), and a skipped working
/// set still takes its number.
enum SetTypeNumbering {
    enum Label: Equatable {
        case warmup
        case working(Int)
        /// The working set it drops from (its number; 0 for a drop with no
        /// working set above it), and its place among that set's drops.
        case drop(set: Int, number: Int)

        /// "W" / "3" / "D1".
        var shortText: String {
            switch self {
            case .warmup: return "W"
            case let .working(number): return "\(number)"
            case let .drop(_, number): return "D\(number)"
            }
        }

        /// "W" / "セット 3" / "ドロップ1".
        var text: String {
            switch self {
            case .warmup: return "W"
            case let .working(number): return "セット \(number)"
            case let .drop(_, number): return "ドロップ\(number)"
            }
        }

        /// "ウォームアップセット" / "セット 3" / "セット 3のドロップ1", for VoiceOver.
        var spokenText: String {
            switch self {
            case .warmup: return "ウォームアップセット"
            case let .working(number): return "セット \(number)"
            case let .drop(set, number): return set > 0 ? "セット \(set)のドロップ\(number)" : "ドロップ\(number)"
            }
        }
    }

    /// Labels of one record's rows, keyed by `setIndex`. `rows` may come in
    /// any order; each `setIndex` should appear once.
    static func labels(_ rows: [(setIndex: Int, setType: WorkoutSetType)]) -> [Int: Label] {
        var labels: [Int: Label] = [:]
        var unnumberedBefore = 0
        var lastWorking: Int?
        var dropsInGroup = 0
        for row in rows.sorted(by: { $0.setIndex < $1.setIndex }) {
            switch row.setType {
            case .warmup:
                labels[row.setIndex] = .warmup
                unnumberedBefore += 1
                lastWorking = nil
                dropsInGroup = 0
            case .working:
                let number = row.setIndex + 1 - unnumberedBefore
                labels[row.setIndex] = .working(number)
                lastWorking = number
                dropsInGroup = 0
            case .drop:
                // Not numbered among the sets; names the working set it drops
                // from (none, for a stray drop read from storage) and its place.
                dropsInGroup += 1
                labels[row.setIndex] = .drop(set: lastWorking ?? 0, number: dropsInGroup)
                unnumberedBefore += 1
            }
        }
        return labels
    }

    /// Labels of one record's results, keyed by `StepResult.id`. Warm-ups and
    /// working sets are numbered exactly as `labels(_:)` numbers them. A drop
    /// with a valid stored parent takes that set's number and its place among
    /// that set's drops, wherever it is stored (a Runner drop is stored after
    /// the planned sets). A drop without one keeps its position label; one
    /// whose stored parent is no longer valid names no set.
    /// `kind` reads a result's kind (History reads a timed set as working).
    static func labels(forResults results: [StepResult], kind: (StepResult) -> WorkoutSetType = { $0.setType }) -> [UUID: Label] {
        let positional = labels(results.map { (setIndex: $0.setIndex, setType: kind($0)) })
        let byId = Dictionary(results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var dropsOfParent: [UUID: Int] = [:]
        var invalidDrops = 0
        var out: [UUID: Label] = [:]
        let ordered = results.sorted { $0.setIndex != $1.setIndex ? $0.setIndex < $1.setIndex : $0.id.uuidString < $1.id.uuidString }
        for result in ordered {
            let base = positional[result.setIndex] ?? .working(result.setIndex + 1)
            guard kind(result) == .drop else {
                out[result.id] = base
                continue
            }
            switch DropParentLink.parent(of: result, among: results) {
            case let .explicit(parentId):
                let number = (dropsOfParent[parentId] ?? 0) + 1
                dropsOfParent[parentId] = number
                var set = 0
                if let parent = byId[parentId], case let .working(n)? = positional[parent.setIndex] { set = n }
                out[result.id] = .drop(set: set, number: number)
            case .invalid:
                // Counted among such drops only: its position may sit after
                // another set's drops, and it must not read as one of them.
                invalidDrops += 1
                out[result.id] = .drop(set: 0, number: invalidDrops)
            case .position, .none:
                out[result.id] = base
            }
        }
        return out
    }
}

/// Validation for a set's reps in reserve.
enum RepsInReserve {
    /// 0...4; the top value reads as "4+". Anything outside is rejected, never
    /// clamped: 5 is not stored as 4.
    static let range = 0...4

    /// `nil` (clearing it) is always acceptable.
    static func isValid(_ value: Int?) -> Bool {
        guard let value else { return true }
        return range.contains(value)
    }

    /// A stored value as shown: "2", and the top of the range as "4+".
    static func valueText(_ value: Int) -> String {
        value >= range.upperBound ? "\(range.upperBound)+" : "\(value)"
    }

    /// A stored value as read by VoiceOver: "2", and the top as "4以上".
    static func spokenValueText(_ value: Int) -> String {
        value >= range.upperBound ? "\(range.upperBound)以上" : "\(value)"
    }

    /// "RIR 2" / "RIR 4+" for one set.
    static func displayText(_ value: Int) -> String { "RIR \(valueText(value))" }

    /// "RIR 2" / "RIR 4以上" for one set.
    static func spokenText(_ value: Int) -> String { "RIR \(spokenValueText(value))" }
}

/// Validation and display for a timed set's actual duration.
enum SetDuration {
    /// Only a positive number of seconds is a duration; 0 or less is no
    /// recording at all.
    static func validated(_ seconds: Int?) -> Int? {
        guard let seconds, seconds > 0 else { return nil }
        return seconds
    }

    /// "30秒", "1分", "1分30秒", "12分30秒", "1時間", "1時間1分5秒" — zero
    /// parts omitted. Also read as is by VoiceOver. Not `DateUtils.formatDuration`
    /// ("12:30"), which is the session clock: a set's time reads as an amount.
    static func text(_ seconds: Int) -> String {
        let total = max(0, seconds)
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        var parts: [String] = []
        if hours > 0 { parts.append("\(hours)時間") }
        if minutes > 0 { parts.append("\(minutes)分") }
        if secs > 0 || parts.isEmpty { parts.append("\(secs)秒") }
        return parts.joined()
    }
}

/// A timed set's duration as typed: minutes and seconds kept as entered, so
/// an out-of-range value is shown back with its reason instead of being
/// silently corrected — 90 seconds is never turned into 59 or into 1:30.
/// Both empty is "not entered yet": a new set has no fake default.
struct DurationEntry: Equatable {
    /// 24 hours: anything longer is a typo, not a set.
    static let maximumMinutes = 24 * 60

    enum Issue: Equatable {
        case empty, invalidMinutes, invalidSeconds, zero

        /// Why the set cannot be completed yet, in one line.
        var message: String {
            switch self {
            case .empty: return "時間を入力してください"
            case .invalidMinutes: return "分は0〜\(DurationEntry.maximumMinutes)で入力してください"
            case .invalidSeconds: return "秒は0〜59で入力してください"
            case .zero: return "0秒より長い時間を入力してください"
            }
        }
    }

    var minutes: String = ""
    var seconds: String = ""

    init(minutes: String = "", seconds: String = "") {
        self.minutes = minutes
        self.seconds = seconds
    }

    /// A recorded duration, shown as whole minutes and remaining seconds.
    init(totalSeconds: Int?) {
        guard let total = SetDuration.validated(totalSeconds) else { return }
        minutes = "\(total / 60)"
        seconds = total % 60 == 0 ? "" : "\(total % 60)"
    }

    var issue: Issue? {
        let m = minutes.trimmingCharacters(in: .whitespaces)
        let s = seconds.trimmingCharacters(in: .whitespaces)
        if m.isEmpty && s.isEmpty { return .empty }
        guard let mins = m.isEmpty ? 0 : Self.number(m), mins <= Self.maximumMinutes else { return .invalidMinutes }
        guard let secs = s.isEmpty ? 0 : Self.number(s), secs <= 59 else { return .invalidSeconds }
        return mins * 60 + secs > 0 ? nil : .zero
    }

    /// The duration in seconds, or nil while `issue` is not nil.
    var totalSeconds: Int? {
        guard issue == nil else { return nil }
        let m = minutes.trimmingCharacters(in: .whitespaces), s = seconds.trimmingCharacters(in: .whitespaces)
        return (Self.number(m) ?? 0) * 60 + (Self.number(s) ?? 0)
    }

    /// −1分 / +1分: whole minutes, never below 0, seconds untouched. Empty
    /// minutes count as 0. Minutes that cannot be read, or are already past
    /// the maximum, are left exactly as typed — the step does nothing rather
    /// than replace them, so the validation message stays true.
    func adjustingMinutes(by delta: Int) -> DurationEntry {
        let typed = minutes.trimmingCharacters(in: .whitespaces)
        let current: Int
        if typed.isEmpty {
            current = 0
        } else if let value = Self.number(typed), value <= Self.maximumMinutes {
            current = value
        } else {
            return self
        }
        let next = min(Self.maximumMinutes, max(0, current + delta))
        return DurationEntry(minutes: "\(next)", seconds: seconds)
    }

    /// "12 分 30 秒", "12 分", "30 秒"; "未入力" when nothing was typed.
    var displayText: String {
        if issue == .empty { return "未入力" }
        let m = minutes.trimmingCharacters(in: .whitespaces), s = seconds.trimmingCharacters(in: .whitespaces)
        return [m.isEmpty ? nil : "\(m) 分", s.isEmpty ? nil : "\(s) 秒"].compactMap { $0 }.joined(separator: " ")
    }

    /// Plain digits only: no sign, no decimals.
    private static func number(_ text: String) -> Int? {
        guard !text.isEmpty, text.count <= 6, text.allSatisfy(\.isASCIIDigit) else { return nil }
        return Int(text)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// Validation and display for a per-set load in kilograms. One place so the
/// Runner, History, and tests agree on what is storable and how it reads.
enum SetWeight {
    /// Generous sanity ceiling: only rejects obvious input mistakes (an extra
    /// digit), not any real lift.
    static let maximumKg: Double = 1000

    /// The value if it is storable — finite, not negative, within the ceiling —
    /// rounded to 0.01 kg so repeated ± steps cannot accumulate float noise.
    /// `nil` for anything else.
    static func validated(_ kg: Double?) -> Double? {
        guard let kg, kg.isFinite, kg >= 0, kg <= maximumKg else { return nil }
        return (kg * 100).rounded() / 100
    }

    /// "60", "62.5", "61.25" — no forced trailing zero, always "." as separator.
    static func number(_ kg: Double) -> String {
        kg.formatted(.number.precision(.fractionLength(0...2)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
    }

    /// "60 kg".
    static func display(_ kg: Double) -> String { "\(number(kg)) kg" }

    /// Parses typed input ("62.5" or "62,5"). `nil` when blank or invalid.
    static func parse(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !trimmed.isEmpty, let value = Double(trimmed) else { return nil }
        return validated(value)
    }
}

/// The one place a set's `StepResult` is written, so the Runner and Free
/// Workout cannot drift on the execution snapshots.
///
/// Rules (V12–V14, unchanged from the Runner):
/// - re-recording a (session, step, setIndex) overwrites done / reps / weight
///   only; the `…AtExecution` snapshots stay as first written;
/// - a new result copies the exercise id / title snapshot from the step's
///   first sibling in this session — so one record never carries two
///   identities — and reads the live step only when it is the first;
/// - the owner comes from the parent session, never the current account.
///
/// The planned set count is the one rule that differs by caller, see
/// `PlannedSets`.
enum StepResultWriter {

    enum PlannedSets {
        /// Routine Runner: the first result snapshots `step.sets`, later ones
        /// copy it, so a mid-session routine edit cannot split one record
        /// across two plans.
        case firstWritten
        /// Free Workout: the plan *is* the live set list, which changes while
        /// the workout runs. Every result of the record is kept equal to
        /// `step.sets`, so the record can never be inconsistent or stale.
        case currentStepSets
    }

    @discardableResult
    static func record(
        in context: ModelContext,
        sessionId: UUID,
        ownerAccountID: UUID?,
        step: Step,
        setIndex: Int,
        done: Bool,
        actualReps: Int?,
        weightKg: Double?,
        actualDurationSeconds: Int? = nil,
        plannedSets: PlannedSets = .firstWritten,
        setType: WorkoutSetType? = nil
    ) -> StepResult {
        let siblings = results(in: context, sessionId: sessionId, stepId: step.id)
        // What the set was when it ran decides what it can carry: a timed set
        // has no reps, any other set has no duration, and a duration is kept
        // only on a done set and only when positive.
        let existingSet = siblings.first(where: { $0.setIndex == setIndex })
        let recordExerciseId = (existingSet ?? siblings.first).map(\.exerciseIdAtExecution) ?? step.exerciseId
        let isTimed = !WorkoutSetSemantics.countsReps(exerciseId: recordExerciseId ?? step.exerciseId)
        let reps = isTimed ? nil : actualReps
        let duration = (isTimed && done) ? SetDuration.validated(actualDurationSeconds) : nil
        defer {
            if case .currentStepSets = plannedSets {
                for result in self.results(in: context, sessionId: sessionId, stepId: step.id) {
                    result.plannedSetsAtExecution = step.sets
                }
            }
        }
        if let existing = existingSet {
            existing.done = done
            existing.actualReps = reps
            existing.weightKg = weightKg
            existing.actualDurationSeconds = duration
            // Re-recording a done rep set keeps its RIR; it is changed only
            // through `recordRepsInReserve`. A skipped or timed set has none.
            if !done || isTimed { existing.repsInReserve = nil }
            // `setType` nil means "unchanged": re-recording keeps a warm-up a
            // warm-up. A timed set has no kind.
            if isTimed {
                existing.setTypeRaw = nil
            } else if let setType {
                existing.setTypeRaw = setType.storedRawValue
            }
            // Only a drop has a parent.
            if existing.setType != .drop { existing.dropParentResultId = nil }
            return existing
        }
        let firstSibling = siblings.min { $0.setIndex < $1.setIndex }
        // A sibling's nil (a session begun before V13 / V14) is copied as is,
        // never filled in from the live step.
        let planned: Int?
        switch plannedSets {
        case .firstWritten: planned = firstSibling.map(\.plannedSetsAtExecution) ?? step.sets
        case .currentStepSets: planned = step.sets
        }
        let exerciseId = firstSibling.map(\.exerciseIdAtExecution) ?? step.exerciseId
        let exerciseTitle = firstSibling.map(\.exerciseTitleAtExecution) ?? step.title
        let result = StepResult(
            sessionId: sessionId,
            stepId: step.id,
            setIndex: setIndex,
            done: done,
            actualReps: reps,
            ownerAccountID: ownerAccountID,
            weightKg: weightKg,
            plannedSetsAtExecution: planned,
            exerciseIdAtExecution: exerciseId,
            exerciseTitleAtExecution: exerciseTitle,
            actualDurationSeconds: duration,
            setTypeRaw: isTimed ? nil : setType?.storedRawValue
        )
        context.insert(result)
        return result
    }

    /// Sets or clears (`nil`) the reps in reserve of an already done
    /// rep-counted set, leaving every other value as it was. Refused (nil,
    /// nothing written) when the set has no result yet, was skipped, is
    /// timed, or the value is outside `RepsInReserve.range`. The latest value
    /// replaces the previous one; no history is kept.
    @discardableResult
    static func recordRepsInReserve(
        _ value: Int?,
        in context: ModelContext,
        sessionId: UUID,
        step: Step,
        setIndex: Int
    ) -> StepResult? {
        guard RepsInReserve.isValid(value),
              let result = results(in: context, sessionId: sessionId, stepId: step.id).first(where: { $0.setIndex == setIndex }),
              result.done,
              WorkoutSetSemantics.countsReps(exerciseId: result.exerciseIdAtExecution ?? step.exerciseId)
        else { return nil }
        result.repsInReserve = value
        return result
    }

    /// Changes the kind of one already recorded rep-counted set, leaving every
    /// other value as it was. The set is named by its `StepResult.id`, never
    /// by position: a Free Workout renumbers sets when one is removed, so a
    /// position can come to mean another set. Refused (nil, nothing written)
    /// unless that result exists in this session's step, is done, and is not
    /// timed. (A skipped set keeps the kind it was recorded with.)
    @discardableResult
    static func recordSetType(
        _ setType: WorkoutSetType,
        in context: ModelContext,
        resultId: UUID,
        sessionId: UUID,
        step: Step
    ) -> StepResult? {
        let stepId = step.id
        let descriptor = FetchDescriptor<StepResult>(
            predicate: #Predicate<StepResult> { $0.id == resultId && $0.sessionId == sessionId && $0.stepId == stepId }
        )
        guard let result = (try? context.fetch(descriptor))?.first, result.done,
              WorkoutSetSemantics.countsReps(exerciseId: result.exerciseIdAtExecution ?? step.exerciseId)
        else { return nil }
        result.setTypeRaw = setType.storedRawValue
        if setType != .drop { result.dropParentResultId = nil }
        return result
    }

    enum DropInsert {
        case inserted(StepResult)
        /// A result with this id already exists as this drop: the operation
        /// was already applied (a relaunch, a repeated tap). Nothing written.
        case alreadyRecorded(StepResult)
        /// Refused: nothing written.
        case refused
    }

    /// Records a Runner drop of `parentResultId` as a new result with the id
    /// chosen before the attempt, so repeating the same operation can never
    /// make a second drop. Insert-only — it never overwrites a result, and is
    /// never routed through `record`'s position upsert. Stored after every
    /// existing result and never inside the planned range, so planned set
    /// indexes do not move.
    ///
    /// Refused unless the parent is a recorded working set of this session,
    /// step and owner, and the exercise counts reps. An existing result with
    /// this id is `alreadyRecorded` only when it is this drop (same record,
    /// owner and parent), otherwise refused.
    static func insertDrop(
        in context: ModelContext,
        id: UUID,
        sessionId: UUID,
        ownerAccountID: UUID?,
        step: Step,
        parentResultId: UUID,
        done: Bool,
        actualReps: Int?,
        weightKg: Double?
    ) -> DropInsert {
        let siblings = results(in: context, sessionId: sessionId, stepId: step.id)
        guard let parent = siblings.first(where: { $0.id == parentResultId }),
              parent.ownerAccountID == ownerAccountID,
              DropParentLink.isWorking(parent),
              WorkoutSetSemantics.countsReps(exerciseId: parent.exerciseIdAtExecution ?? step.exerciseId)
        else { return .refused }
        let resultId = id
        let sameId = (try? context.fetch(FetchDescriptor<StepResult>(predicate: #Predicate<StepResult> { $0.id == resultId }))) ?? []
        if let existing = sameId.first {
            let isThisDrop = existing.sessionId == sessionId && existing.stepId == step.id
                && existing.ownerAccountID == ownerAccountID && DropParentLink.isDrop(existing)
                && existing.dropParentResultId == parentResultId
            return isThisDrop ? .alreadyRecorded(existing) : .refused
        }
        let setIndex = max(siblings.map(\.setIndex).max() ?? -1, step.sets - 1) + 1
        let first = siblings.min { $0.setIndex < $1.setIndex }
        let result = StepResult(
            id: id,
            sessionId: sessionId,
            stepId: step.id,
            setIndex: setIndex,
            done: done,
            actualReps: done ? actualReps.map { max(0, $0) } : nil,
            ownerAccountID: ownerAccountID,
            weightKg: done ? SetWeight.validated(weightKg) : nil,
            plannedSetsAtExecution: first?.plannedSetsAtExecution ?? step.sets,
            exerciseIdAtExecution: first?.exerciseIdAtExecution ?? step.exerciseId,
            exerciseTitleAtExecution: first?.exerciseTitleAtExecution ?? step.title,
            setTypeRaw: WorkoutSetType.drop.rawValue,
            dropParentResultId: parentResultId
        )
        context.insert(result)
        return .inserted(result)
    }

    /// Every result of one (session, step) record, pending inserts included.
    static func results(in context: ModelContext, sessionId: UUID, stepId: UUID) -> [StepResult] {
        let descriptor = FetchDescriptor<StepResult>(
            predicate: #Predicate<StepResult> { $0.sessionId == sessionId && $0.stepId == stepId }
        )
        return (try? context.fetch(descriptor)) ?? []
    }
}

/// Which working set a drop belongs to.
///
/// A drop's explicit `dropParentResultId` wins when it is valid. A drop
/// without one (recorded before V18, or before its parent was recorded) reads
/// its parent from position, and only when position leaves no doubt. An
/// explicit parent that is no longer valid is never swapped for another set:
/// the drop then has no parent.
enum DropParentLink {

    enum Parent: Equatable {
        /// Its stored parent, still valid.
        case explicit(UUID)
        /// No stored parent; position names this one without doubt.
        case position(UUID)
        /// No stored parent and position is ambiguous or names none.
        case none
        /// A stored parent that is missing, not a working set, or not in the
        /// same record and owner.
        case invalid
    }

    /// Stored as a working set — `nil`, or the working raw value written by
    /// hand. A value this version does not know reads as working for display
    /// but is never trusted as a parent.
    static func isWorking(_ result: StepResult) -> Bool {
        result.setTypeRaw == nil || result.setTypeRaw == WorkoutSetType.working.rawValue
    }

    static func isDrop(_ result: StepResult) -> Bool {
        result.setTypeRaw == WorkoutSetType.drop.rawValue
    }

    /// Whether `parent` may be `drop`'s parent: another result of the same
    /// session, step and owner, stored as a working set.
    static func canBeParent(_ parent: StepResult, of drop: StepResult) -> Bool {
        parent.id != drop.id
            && parent.sessionId == drop.sessionId
            && parent.stepId == drop.stepId
            && parent.ownerAccountID == drop.ownerAccountID
            && isWorking(parent)
    }

    /// The parent position gives: walking down from the row above, every
    /// `setIndex` must hold exactly one result of the same record; drops are
    /// passed over and the first working set is the parent. A warm-up, an
    /// unknown kind, a missing or doubled index, or the start of the record
    /// gives none.
    static func positionalParent(of drop: StepResult, among siblings: [StepResult]) -> StepResult? {
        let record = siblings.filter {
            $0.sessionId == drop.sessionId && $0.stepId == drop.stepId && $0.ownerAccountID == drop.ownerAccountID
        }
        let byIndex = Dictionary(grouping: record, by: \.setIndex)
        var index = drop.setIndex - 1
        while index >= 0 {
            guard let atIndex = byIndex[index], atIndex.count == 1, let row = atIndex.first else { return nil }
            if isDrop(row) {
                index -= 1
                continue
            }
            return canBeParent(row, of: drop) ? row : nil
        }
        return nil
    }

    /// The parent of `drop` among the results of its record.
    static func parent(of drop: StepResult, among siblings: [StepResult]) -> Parent {
        if let parentId = drop.dropParentResultId {
            guard let parent = siblings.first(where: { $0.id == parentId }), canBeParent(parent, of: drop) else {
                return .invalid
            }
            return .explicit(parentId)
        }
        return positionalParent(of: drop, among: siblings).map { .position($0.id) } ?? .none
    }

    /// One record's results in the order they are shown: by `setIndex`, except
    /// that a drop with a valid stored parent follows that set (after its
    /// earlier drops). A Free Workout record reads exactly as before; a
    /// Runner drop, stored after the planned sets, moves up under its set.
    static func displayOrder(_ results: [StepResult]) -> [StepResult] {
        let sorted = results.sorted { $0.setIndex != $1.setIndex ? $0.setIndex < $1.setIndex : $0.id.uuidString < $1.id.uuidString }
        var children: [UUID: [StepResult]] = [:]
        var moved = Set<UUID>()
        for result in sorted where isDrop(result) {
            if case let .explicit(parentId) = parent(of: result, among: results) {
                children[parentId, default: []].append(result)
                moved.insert(result.id)
            }
        }
        var ordered: [StepResult] = []
        for result in sorted where !moved.contains(result.id) {
            ordered.append(result)
            ordered += children[result.id] ?? []
        }
        return ordered
    }

    /// Stores the parent of each drop in `siblings` that has none yet and
    /// whose parent position gives without doubt. A drop with a stored
    /// parent, valid or not, is left alone, so running it again changes
    /// nothing. Returns the drops it linked; does not save.
    @discardableResult
    static func linkMissing(in siblings: [StepResult]) -> [StepResult] {
        var linked: [StepResult] = []
        for drop in siblings where isDrop(drop) && drop.dropParentResultId == nil {
            if let parent = positionalParent(of: drop, among: siblings) {
                drop.dropParentResultId = parent.id
                linked.append(drop)
            }
        }
        return linked
    }
}

/// Links the drops recorded before V18 to their parents, once the store is
/// open. Separate from the migration, which only adds the empty field.
///
/// Reads only drops without a parent and the records they are in, so a store
/// with none costs one small fetch. Links only within one record and owner;
/// never touches a drop that has a parent. One save for the whole pass; if
/// it fails, every change is rolled back and the next launch tries again —
/// meanwhile the drops read their parent from position exactly as before.
enum DropParentBackfill {

    enum Outcome: Equatable {
        case linked(Int)
        case failed
    }

    @discardableResult
    static func run(in context: ModelContext, save: ((ModelContext) throws -> Void)? = nil) -> Outcome {
        let dropRaw: String? = WorkoutSetType.drop.rawValue
        let descriptor = FetchDescriptor<StepResult>(
            predicate: #Predicate<StepResult> { $0.setTypeRaw == dropRaw && $0.dropParentResultId == nil }
        )
        guard let unlinked = try? context.fetch(descriptor) else { return .failed }
        let records = Set(unlinked.map { RecordKey(sessionId: $0.sessionId, stepId: $0.stepId) })
        var linked: [StepResult] = []
        for record in records {
            linked += DropParentLink.linkMissing(
                in: StepResultWriter.results(in: context, sessionId: record.sessionId, stepId: record.stepId)
            )
        }
        guard !linked.isEmpty else { return .linked(0) }
        do {
            if let save { try save(context) } else { try context.save() }
            return .linked(linked.count)
        } catch {
            // `rollback()` alone does not reset objects already in memory, so
            // the links are undone by hand first: nothing half-linked is left
            // for a later save to write.
            for drop in linked { drop.dropParentResultId = nil }
            context.rollback()
            return .failed
        }
    }

    private struct RecordKey: Hashable {
        let sessionId: UUID
        let stepId: UUID
    }
}
