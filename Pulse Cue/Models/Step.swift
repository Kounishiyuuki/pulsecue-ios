//
//  Step.swift
//  Pulse Cue
//
//  Created by Codex.
//

import Foundation
import SwiftData

@Model
final class Step {
    @Attribute(.unique) var id: UUID
    var routineId: UUID
    var order: Int
    var title: String
    var sets: Int
    var repsTarget: Int
    var restSeconds: Int
    var note: String
    var isWarmup: Bool
    /// Optional stable Exercise Library identity (schema V4+). Stored as a
    /// plain `ExerciseID.rawValue` string — NOT a relationship, enum, or
    /// transformable — so persisted data survives library type changes and
    /// unknown/deprecated ids stay readable. `nil` for pre-V4 rows, manual
    /// steps, and custom/unresolved exercises. It is enhancement metadata:
    /// `title` remains the universal display/runtime value, so a `nil` (or
    /// unresolvable) id never blocks a workout. Never inferred from `title`.
    var exerciseId: String?
    /// The superset this exercise belongs to (schema V19+), shared by the
    /// steps of one group in one routine. `nil`: a plain exercise — every
    /// pre-V19 step. A group is only ever read within one routine
    /// (`SupersetPlan`), so the same id elsewhere never joins it.
    var supersetGroupId: UUID?
    /// The account of the routine this step belongs to (V20), kept in step
    /// with `Routine.ownerAccountID`; nil for guest and undetermined.
    var ownerAccountID: UUID?
    /// Last local change (V20). nil for every pre-V20 step: no earlier
    /// edit time is known, and none is made up. Informational only — sync
    /// decides by server revision, never by this clock.
    var updatedAt: Date?

    init(
        id: UUID = UUID(),
        routineId: UUID,
        order: Int,
        title: String,
        sets: Int,
        repsTarget: Int,
        restSeconds: Int,
        note: String = "",
        isWarmup: Bool = false,
        exerciseId: String? = nil,
        supersetGroupId: UUID? = nil
    ) {
        self.id = id
        self.routineId = routineId
        self.order = order
        self.title = title.isEmpty ? "無題" : title
        self.sets = Step.clampSets(sets)
        self.repsTarget = max(1, repsTarget)
        self.restSeconds = Step.clampRest(restSeconds)
        self.note = note
        self.isWarmup = isWarmup
        self.exerciseId = exerciseId
        self.supersetGroupId = supersetGroupId
    }

    static func clampRest(_ value: Int) -> Int {
        min(max(value, 0), 600)
    }

    static func clampSets(_ value: Int) -> Int {
        min(max(value, 1), 20)
    }

    /// Creates an exact semantic copy of this persisted exercise. Raw
    /// `exerciseId` is preserved even when the current library cannot
    /// resolve it; validation only applies when creating Steps from planner
    /// candidates.
    func duplicated(
        id: UUID = UUID(),
        routineId: UUID? = nil,
        order: Int? = nil
    ) -> Step {
        Step(
            id: id,
            routineId: routineId ?? self.routineId,
            order: order ?? self.order,
            title: title,
            sets: sets,
            repsTarget: repsTarget,
            restSeconds: restSeconds,
            note: note,
            isWarmup: isWarmup,
            exerciseId: exerciseId,
            supersetGroupId: supersetGroupId
        )
    }

    /// A manual movement-name change invalidates the previous identity.
    /// No replacement is inferred from user-entered or localized text.
    func rename(to newTitle: String) {
        let resolvedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "無題"
            : newTitle
        guard resolvedTitle != title else { return }
        title = resolvedTitle
        exerciseId = nil
    }
}

// MARK: - Supersets (#295)

/// The run order of one routine's steps with their supersets (schema V19+):
/// pure, built from values, so it is the same for the Runner, Free Workout
/// and History.
///
/// Rules:
/// - A group is the steps of *one routine* sharing a `supersetGroupId`;
///   steps of other routines are ignored, so the same id elsewhere never
///   joins it. A group needs two members; an id carried by one step only
///   reads as a plain exercise, and so does every member of a group another
///   exercise splits (groups are consecutive steps).
/// - Members run in `order` (ties by id); `position` is 0-based in that
///   order.
/// - Round `r` is set `r` of every member that plans one: no set is made up
///   and no member's planned sets change, so a shorter member just drops out
///   of the later rounds (A 3 / B 2 / C 1 → A1 B1 C1 · A2 B2 · A3).
/// - No rest between members; after each round, the group's rest — the
///   last member's `restSeconds`, the same in every round even when that
///   member has no set left in it.
/// - Only planned sets are slots (`setIndex < sets`). A drop is recorded past
///   the planned range, so it is never a round: it belongs to its set, and
///   the next slot comes after the set's drops (`next(after:)`).
struct SupersetPlan: Equatable {
    struct Item: Equatable {
        let stepId: UUID
        let routineId: UUID
        let order: Int
        let sets: Int
        let restSeconds: Int
        /// Nil for a warm-up exercise (`Step.isWarmup`): a whole warm-up
        /// exercise is never part of a superset and runs plain.
        let groupId: UUID?

        init(stepId: UUID, routineId: UUID, order: Int, sets: Int, restSeconds: Int, groupId: UUID?,
             isWarmup: Bool = false) {
            self.stepId = stepId
            self.routineId = routineId
            self.order = order
            self.sets = sets
            self.restSeconds = restSeconds
            self.groupId = isWarmup ? nil : groupId
        }

        init(_ step: Step) {
            self.init(stepId: step.id, routineId: step.routineId, order: step.order, sets: step.sets,
                      restSeconds: step.restSeconds, groupId: step.supersetGroupId, isWarmup: step.isWarmup)
        }
    }

    struct Group: Equatable {
        let id: UUID
        /// In run order: `members[i]` is at position `i`.
        let members: [Item]
        var rounds: Int { members.map(\.sets).max() ?? 0 }
        /// The rest after every round.
        var restSeconds: Int { members.last?.restSeconds ?? 0 }
    }

    enum Block: Equatable {
        case single(Item)
        case superset(Group)
    }

    /// One planned set, in run order.
    struct Slot: Equatable {
        let stepId: UUID
        let setIndex: Int
        /// Nil for a plain exercise.
        let groupId: UUID?
        let position: Int?
        /// 0-based round; nil for a plain exercise.
        let round: Int?
        /// The rest after this set: 0 between members of a round, the
        /// group's rest after a round, the step's own rest otherwise. What
        /// happens after the last set of the workout is the caller's rule.
        let restAfterSeconds: Int
        let endsRound: Bool
        let endsGroup: Bool
    }

    let routineId: UUID
    let blocks: [Block]
    let slots: [Slot]

    init(routineId: UUID, items: [Item]) {
        self.routineId = routineId
        let own = items.filter { $0.routineId == routineId }
            .sorted { ($0.order, $0.stepId.uuidString) < ($1.order, $1.stepId.uuidString) }
        let counts = Dictionary(own.compactMap(\.groupId).map { ($0, 1) }, uniquingKeysWith: +)
        var blocks: [Block] = []
        var placed: Set<UUID> = []
        // A group must be one unbroken run in `order`. Members split by
        // another exercise are invalid data: every one of them runs as a plain
        // exercise where it stands, so nothing moves, vanishes or repeats.
        let grouped = Set(counts.compactMap { groupId, count -> UUID? in
            let indices = own.indices.filter { own[$0].groupId == groupId }
            guard count >= 2, let first = indices.first, let last = indices.last,
                  last - first + 1 == count else { return nil }
            return groupId
        })
        for item in own {
            guard let groupId = item.groupId, grouped.contains(groupId) else {
                blocks.append(.single(item))
                continue
            }
            guard placed.insert(groupId).inserted else { continue }
            blocks.append(.superset(Group(id: groupId, members: own.filter { $0.groupId == groupId })))
        }
        self.blocks = blocks
        self.slots = blocks.flatMap(Self.slots(for:))
    }

    init(routineId: UUID, steps: [Step]) {
        self.init(routineId: routineId, items: steps.map(Item.init))
    }

    private static func slots(for block: Block) -> [Slot] {
        switch block {
        case let .single(item):
            return (0..<max(0, item.sets)).map {
                Slot(stepId: item.stepId, setIndex: $0, groupId: nil, position: nil, round: nil,
                     restAfterSeconds: item.restSeconds, endsRound: false, endsGroup: false)
            }
        case let .superset(group):
            var slots: [Slot] = []
            for round in 0..<group.rounds {
                let inRound = group.members.enumerated().filter { round < $0.element.sets }
                for (offset, entry) in inRound.enumerated() {
                    let last = offset == inRound.count - 1
                    slots.append(Slot(stepId: entry.element.stepId, setIndex: round, groupId: group.id,
                                      position: entry.offset, round: round,
                                      restAfterSeconds: last ? group.restSeconds : 0,
                                      endsRound: last, endsGroup: last && round == group.rounds - 1))
                }
            }
            return slots
        }
    }

    /// The group and 0-based position a set of `stepId` is recorded with
    /// (`StepResult.supersetGroupIdAtExecution` / `…PositionAtExecution`);
    /// nil for a plain exercise or a step not in this routine.
    func execution(of stepId: UUID) -> (groupId: UUID, position: Int)? {
        for case let .superset(group) in blocks {
            if let position = group.members.firstIndex(where: { $0.stepId == stepId }) {
                return (group.id, position)
            }
        }
        return nil
    }

    /// The planned set after `stepId`'s set `setIndex`; nil after the last
    /// one, or for a set that is not planned (a drop: ask for its set's).
    func next(after stepId: UUID, setIndex: Int) -> Slot? {
        guard let index = slots.firstIndex(where: { $0.stepId == stepId && $0.setIndex == setIndex }),
              index + 1 < slots.count else { return nil }
        return slots[index + 1]
    }

    func slot(_ stepId: UUID, setIndex: Int) -> Slot? {
        slots.first { $0.stepId == stepId && $0.setIndex == setIndex }
    }

    // MARK: Recorded sets

    /// A recorded set, as far as rounds care.
    struct RecordedSet: Equatable {
        let id: UUID
        let stepId: UUID
        let setIndex: Int
        let setType: WorkoutSetType
        let dropParentResultId: UUID?

        init(id: UUID, stepId: UUID, setIndex: Int, setType: WorkoutSetType = .working,
             dropParentResultId: UUID? = nil) {
            self.id = id
            self.stepId = stepId
            self.setIndex = setIndex
            self.setType = setType
            self.dropParentResultId = dropParentResultId
        }

        init(_ result: StepResult) {
            self.init(id: result.id, stepId: result.stepId, setIndex: result.setIndex,
                      setType: result.setType, dropParentResultId: result.dropParentResultId)
        }
    }

    /// How a working set finds its planned set.
    enum Numbering {
        /// The Runner: `setIndex` is the planned set (drops sit past the range).
        case setIndex
        /// Free Workout: warm-ups and drops share the index space, so a working
        /// set is the n-th working set of its step in `setIndex` order.
        case workingOrdinal
    }

    /// The planned set (and so the round) a recorded set belongs to.
    /// - A warm-up belongs to none: it is never part of a round.
    /// - A drop belongs to its explicit parent's slot, which must be a working
    ///   set of the same step among `records`; a missing, foreign or non-working
    ///   parent gives nil — never another set's slot. A drop without a parent
    ///   id gives nil too.
    /// - A skipped working set still owns its slot: it is processed, not done.
    func owningSlot(of record: RecordedSet, among records: [RecordedSet], numbering: Numbering) -> Slot? {
        switch record.setType {
        case .warmup:
            return nil
        case .drop:
            guard let parentId = record.dropParentResultId,
                  let parent = records.first(where: { $0.id == parentId }),
                  parent.stepId == record.stepId, parent.setType == .working else { return nil }
            return owningSlot(of: parent, among: records, numbering: numbering)
        case .working:
            switch numbering {
            case .setIndex:
                return slot(record.stepId, setIndex: record.setIndex)
            case .workingOrdinal:
                let before = records.filter {
                    $0.stepId == record.stepId && $0.setType == .working
                        && ($0.setIndex, $0.id.uuidString) < (record.setIndex, record.id.uuidString)
                }
                return slot(record.stepId, setIndex: before.count)
            }
        }
    }
}

// MARK: - Superset editing (#295)

/// Routine editor operations on `Step.supersetGroupId` and `order`, for the
/// steps of one routine. Every operation ends in `normalize`, so a user action
/// never leaves a split group or a group of one.
enum SupersetEditing {
    /// The steps in run order.
    static func sorted(_ steps: [Step]) -> [Step] {
        steps.sorted { ($0.order, $0.id.uuidString) < ($1.order, $1.id.uuidString) }
    }

    /// Joins `step` with the step after it. Two groups meeting become one,
    /// under the first's id; otherwise a new id is made. False when there is
    /// no next step.
    @discardableResult
    static func linkWithNext(_ step: Step, in steps: [Step], newId: () -> UUID = UUID.init) -> Bool {
        let ordered = sorted(steps)
        guard let index = ordered.firstIndex(where: { $0.id == step.id }), index + 1 < ordered.count else { return false }
        let next = ordered[index + 1]
        guard canLink(step, next) else { return false }
        let groupId = step.supersetGroupId ?? next.supersetGroupId ?? newId()
        let absorbed = [step.supersetGroupId, next.supersetGroupId].compactMap { $0 }.filter { $0 != groupId }
        for member in ordered where member.id == step.id || member.id == next.id
            || absorbed.contains(where: { $0 == member.supersetGroupId }) {
            member.supersetGroupId = groupId
        }
        normalize(ordered)
        return true
    }

    /// A warm-up exercise (`Step.isWarmup`) is never grouped.
    static func canLink(_ step: Step, _ next: Step) -> Bool {
        !step.isWarmup && !next.isWarmup
    }

    /// Whether `step` can be linked with the step after it.
    static func canLinkWithNext(_ step: Step, in steps: [Step]) -> Bool {
        let ordered = sorted(steps)
        guard let index = ordered.firstIndex(where: { $0.id == step.id }), index + 1 < ordered.count else { return false }
        return canLink(step, ordered[index + 1])
    }

    /// Turns every member of the group back into a plain exercise.
    static func ungroup(_ groupId: UUID, in steps: [Step]) {
        for step in steps where step.supersetGroupId == groupId { step.supersetGroupId = nil }
    }

    /// Moves a step's whole block (its group, or itself) one block up (-1) or
    /// down (+1), keeping the order of everything else. False at an end.
    @discardableResult
    static func moveBlock(of step: Step, by offset: Int, in steps: [Step]) -> Bool {
        var blocks = self.blocks(sorted(steps))
        guard let index = blocks.firstIndex(where: { $0.contains { $0.id == step.id } }),
              offset == -1 || offset == 1, blocks.indices.contains(index + offset) else { return false }
        blocks.swapAt(index, index + offset)
        for (order, member) in blocks.joined().enumerated() { member.order = order }
        return true
    }

    /// Renumbers `order` 0… in run order and repairs groups: each unbroken run
    /// of one id is a group; a later run of an id already used gets a new id,
    /// and a run of one becomes a plain exercise.
    static func normalize(_ steps: [Step], newId: () -> UUID = UUID.init) {
        let ordered = sorted(steps)
        // A warm-up exercise leaves its group; the others stay where they are.
        for step in ordered where step.isWarmup && step.supersetGroupId != nil { step.supersetGroupId = nil }
        for (order, step) in ordered.enumerated() where step.order != order { step.order = order }
        var used: Set<UUID> = []
        for run in blocks(ordered) {
            guard let groupId = run.first?.supersetGroupId else { continue }
            if run.count < 2 {
                run[0].supersetGroupId = nil
            } else if !used.insert(groupId).inserted {
                let fresh = newId()
                for member in run { member.supersetGroupId = fresh }
            }
        }
    }

    /// Gives each group of `steps` a new id, the same for its members — for
    /// steps copied into another routine, so no two routines share a group.
    static func remapGroups(_ steps: [Step], newId: () -> UUID = UUID.init) {
        var map: [UUID: UUID] = [:]
        for step in steps {
            guard let old = step.supersetGroupId else { continue }
            if map[old] == nil { map[old] = newId() }
            step.supersetGroupId = map[old]
        }
    }

    /// Consecutive runs: a run of one id is one block, a plain step its own.
    static func blocks(_ ordered: [Step]) -> [[Step]] {
        var blocks: [[Step]] = []
        for step in ordered {
            if let groupId = step.supersetGroupId, let last = blocks.last?.last, last.supersetGroupId == groupId {
                blocks[blocks.count - 1].append(step)
            } else {
                blocks.append([step])
            }
        }
        return blocks
    }

    /// "A", "B", … for the groups of a routine in run order (valid groups only).
    static func groupLetters(_ steps: [Step]) -> [UUID: String] {
        var letters: [UUID: String] = [:]
        for run in blocks(sorted(steps)) where run.count >= 2 {
            guard let groupId = run[0].supersetGroupId, letters[groupId] == nil else { continue }
            let index = letters.count
            letters[groupId] = index < 26 ? String(UnicodeScalar(65 + index)!) : "\(index + 1)"
        }
        return letters
    }
}
