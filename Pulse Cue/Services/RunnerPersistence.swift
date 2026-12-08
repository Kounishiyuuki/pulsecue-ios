//
//  RunnerPersistence.swift
//  Pulse Cue
//
//  Where a workout in progress is left when the app goes away, and whose it is.
//
//  This used to be one key for the device. That was right while there were no
//  accounts and wrong the moment there were: B starting a workout overwrote
//  the single slot, so A came back to a half-finished session with no position
//  to return to. Scoping the *rows* was not enough — the resume metadata
//  pointing at them was still shared.
//
//  So there is one slot per scope. Guest keeps the original key, which is not
//  a convenience: state written before this version was written by a device
//  with no account, and guest is what that data is. Reading it as guest is the
//  same rule the workout rows themselves migrate under, so no in-progress
//  workout is lost to the upgrade — and none is quietly attributed to whoever
//  signs in next.
//
//  `.undetermined` has no slot at all. There is no honest key to write under
//  while the app does not yet know whose session it is.
//

import Foundation

struct RunnerPersistentState: Codable {
    var sessionId: UUID
    var routineId: UUID
    var phase: RunnerPhase
    var stepIndex: Int
    var setIndex: Int
    var currentReps: Int? = nil
    /// Optional so state saved before weights existed still decodes (as nil).
    var currentWeightKg: Double? = nil
    /// The timed set's duration as typed and not yet completed, kept as text
    /// so an invalid entry comes back as it was. Bound to the step it was
    /// typed for; optional so older saved state still decodes (as none).
    var durationStepId: UUID? = nil
    var durationMinutes: String? = nil
    var durationSeconds: String? = nil
    var restDeadline: Date?
    var lastUpdatedAt: Date
    /// The rep-counted set completed last, whose RIR stays editable (#258).
    /// Optional so state saved before it existed still decodes (as none).
    var lastCompletedStepId: UUID? = nil
    var lastCompletedSetIndex: Int? = nil
    /// The rest's Live Activity identity and its start (#281), so a rest
    /// restored after a relaunch is still the rest its Activity names.
    /// Optional so state saved before them still decodes (as none); a rest
    /// restored without one gets a new identity, and the old Activity's
    /// buttons are refused.
    var restIdentity: UUID? = nil
    var restStartedAt: Date? = nil
    /// The drop being entered (Runner Drop Set): the working set it drops
    /// from, and the id its result will be written under — chosen before the
    /// write, so a relaunch after the write but before this state caught up
    /// finds that result instead of writing a second drop. Both or neither;
    /// optional so older state decodes as "not in a drop". While a drop holds
    /// a completed set's rest, `restDeadline` / `restStartedAt` carry that rest.
    var currentDropParentResultId: UUID? = nil
    var currentDropResultId: UUID? = nil
    /// Drops added after the one being entered (or, before the working set is
    /// recorded, all of them). Optional so older state decodes as none.
    var queuedDropCount: Int? = nil
    /// The supersets as they were when the workout started (#295), so editing
    /// the routine mid-workout never regroups it. Only grouped steps are
    /// listed; plain steps run from the routine as before. Nil — older state,
    /// or a routine without supersets — means no supersets.
    var supersetMembers: [RunnerSupersetMember]? = nil
}

/// One grouped step frozen at the start of a workout: everything a round
/// depends on (`SupersetPlan`), so the group, its order, its sets and its
/// rest stay as they started.
struct RunnerSupersetMember: Codable, Equatable {
    var stepId: UUID
    var groupId: UUID
    var order: Int
    var sets: Int
    var restSeconds: Int
}

struct RunnerPersistence {
    /// The pre-account key, which is now the guest slot. Never reused for an
    /// account: the account slots are suffixed with the account's own UUID —
    /// the server's, never a provider subject or an address.
    private static let guestKey = "runner.persistent.state"

    /// The slot for a scope, or nil when there is no honest one.
    static func key(for scope: WorkoutDataScope) -> String? {
        switch scope {
        case .guest:
            return guestKey
        case let .account(id):
            return "\(guestKey).\(id.uuidString)"
        case .undetermined:
            return nil
        }
    }

    static func save(_ state: RunnerPersistentState, scope: WorkoutDataScope = .guest) {
        guard let key = key(for: scope) else { return }
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(state) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func load(scope: WorkoutDataScope = .guest) -> RunnerPersistentState? {
        guard let key = key(for: scope),
              let data = UserDefaults.standard.data(forKey: key)
        else { return nil }
        let decoder = JSONDecoder()
        return try? decoder.decode(RunnerPersistentState.self, from: data)
    }

    /// Clears one scope's slot and no other.
    ///
    /// Finishing or abandoning a workout says something about that account's
    /// workout. Somebody else's half-finished session is not part of it, and
    /// neither is the guest data sitting alongside.
    static func clear(scope: WorkoutDataScope = .guest) {
        guard let key = key(for: scope) else { return }
        UserDefaults.standard.removeObject(forKey: key)
    }
}
