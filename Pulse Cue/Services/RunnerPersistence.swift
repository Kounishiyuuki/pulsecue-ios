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
import os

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

/// What is written to the file: the state and the format it is in, so a
/// later build's format is recognised instead of misread.
struct RunnerStateSnapshot: Codable {
    static let currentVersion = 1
    var version: Int
    var state: RunnerPersistentState
}

/// Where a workout in progress is kept (#293).
///
/// The state is a versioned snapshot in a file of its own per scope, written
/// atomically (temp file, then rename) by `FileRestSnapshotStorage` — the
/// same handling as the rest and Free Workout snapshots — and synchronously,
/// so a save that returns true is on disk, not in a cache waiting to be
/// flushed as UserDefaults is. An atomic write means the file is the old
/// state or the new one, never half of each; it is *not* a transaction with
/// SwiftData, and an OS crash or power loss right after a write can still
/// lose it. The Runner therefore never relies on this file for what was
/// recorded: `StepResult` rows are the truth, and the state only names the
/// ids they will be written under (see `RunnerViewModel.closeDrop`).
///
/// UserDefaults is read only as the place older builds left the state:
/// moved into the file on first load, and removed only once the file reads
/// back exactly what was written.
struct RunnerPersistence {
    /// The pre-account key, which is now the guest slot. Never reused for an
    /// account: the account slots are suffixed with the account's own UUID —
    /// the server's, never a provider subject or an address.
    private static let guestKey = "runner.persistent.state"
    private static let log = Logger(subsystem: "PulseCue", category: "RunnerPersistence")

    /// Per-slot storage replacing the file, for fault-injection tests only.
    /// Keyed by slot so tests on other slots are untouched.
    static var storageOverrides: [String: any RestSnapshotStorage] = [:]
    /// Where an unusable file is set aside, per slot, for tests only.
    static var quarantineOverrides: [String: any RestSnapshotStorage] = [:]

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

    private static func storage(for key: String) -> (any RestSnapshotStorage)? {
        if let override = storageOverrides[key] { return override }
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) else { return nil }
        return FileRestSnapshotStorage(url: base.appendingPathComponent("RunnerState", isDirectory: true)
            .appendingPathComponent("\(key).json"))
    }

    /// A new file beside the slot for a file this build cannot use, so
    /// starting a workout never destroys what a later build (or a damaged
    /// write) left. Each one gets its own name; nothing reads them back.
    private static func quarantine(for key: String) -> (any RestSnapshotStorage)? {
        if let override = quarantineOverrides[key] { return override }
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) else { return nil }
        return FileRestSnapshotStorage(url: base.appendingPathComponent("RunnerState", isDirectory: true)
            .appendingPathComponent("\(key).unreadable-\(UUID().uuidString).json"))
    }

    private static func isUsable(_ data: Data) -> Bool {
        struct Version: Decodable { var version: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: data),
              version.version == RunnerStateSnapshot.currentVersion else { return false }
        return (try? JSONDecoder().decode(RunnerStateSnapshot.self, from: data)) != nil
    }

    private static func encode(_ state: RunnerPersistentState) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(RunnerStateSnapshot(version: RunnerStateSnapshot.currentVersion, state: state))
    }

    /// True only once the state is in the file. A failure is logged and
    /// returned, never taken for a save.
    @discardableResult
    static func save(_ state: RunnerPersistentState, scope: WorkoutDataScope = .guest) -> Bool {
        guard let key = key(for: scope), let storage = storage(for: key), let data = encode(state) else {
            log.error("Runner state not saved: no slot, storage or encoding")
            return false
        }
        // What is there decides whether it may be replaced: a file that
        // cannot be read now is not "no file", and is never overwritten; one
        // this build cannot use is set aside first.
        let existing: Data?
        do {
            existing = try storage.read()
        } catch {
            log.error("Runner state not saved: the current file is unreadable now: \(String(describing: error), privacy: .public)")
            return false
        }
        if let existing, !isUsable(existing) {
            do {
                guard let aside = quarantine(for: key) else { throw CocoaError(.fileNoSuchFile) }
                try aside.write(existing)
            } catch {
                log.error("Runner state not saved: an unusable file could not be set aside: \(String(describing: error), privacy: .public)")
                return false
            }
        }
        do {
            try storage.write(data)
        } catch {
            log.error("Runner state not saved: \(String(describing: error), privacy: .public)")
            return false
        }
        // The file is now the state; an older copy here would only mislead.
        UserDefaults.standard.removeObject(forKey: key)
        return true
    }

    /// The saved state, or nil. The file wins over UserDefaults whenever it
    /// exists — even when it cannot be read now (locked, damaged, or from a
    /// later build): it is then left as it is and nothing older is used
    /// instead, so a stale copy can never bring back a finished workout.
    static func load(scope: WorkoutDataScope = .guest) -> RunnerPersistentState? {
        guard let key = key(for: scope), let storage = storage(for: key) else { return nil }
        let data: Data?
        do {
            data = try storage.read()
        } catch {
            log.error("Runner state unreadable now; kept: \(String(describing: error), privacy: .public)")
            return nil
        }
        if let data {
            guard isUsable(data), let snapshot = try? JSONDecoder().decode(RunnerStateSnapshot.self, from: data) else {
                log.error("Runner state not in a known format; kept")
                return nil
            }
            return snapshot.state
        }
        return migrateLegacy(key: key, storage: storage)
    }

    /// An older build's state: written to the file and read back before the
    /// old copy goes. Any failure keeps the old copy for the next launch.
    private static func migrateLegacy(key: String, storage: any RestSnapshotStorage) -> RunnerPersistentState? {
        guard let legacy = UserDefaults.standard.data(forKey: key),
              let state = try? JSONDecoder().decode(RunnerPersistentState.self, from: legacy) else { return nil }
        guard let data = encode(state) else { return state }
        do {
            try storage.write(data)
            guard try storage.read() == data else {
                log.error("Runner state migration not confirmed; old copy kept")
                return state
            }
        } catch {
            log.error("Runner state migration failed; old copy kept: \(String(describing: error), privacy: .public)")
            return state
        }
        UserDefaults.standard.removeObject(forKey: key)
        return state
    }

    /// Whether anything is kept for the scope, in either place.
    static func hasState(scope: WorkoutDataScope) -> Bool {
        guard let key = key(for: scope) else { return false }
        if UserDefaults.standard.object(forKey: key) != nil { return true }
        guard let storage = storage(for: key) else { return false }
        do {
            return try storage.read() != nil
        } catch {
            return true   // unreadable is not proof that nothing is there
        }
    }

    /// Clears one scope's slot and no other.
    ///
    /// Finishing or abandoning a workout says something about that account's
    /// workout. Somebody else's half-finished session is not part of it, and
    /// neither is the guest data sitting alongside. A file that cannot be
    /// removed is logged; it names a finished session, which `restore`
    /// refuses and clears again.
    static func clear(scope: WorkoutDataScope = .guest) {
        guard let key = key(for: scope) else { return }
        UserDefaults.standard.removeObject(forKey: key)
        do {
            try storage(for: key)?.remove()
        } catch {
            log.error("Runner state not removed: \(String(describing: error), privacy: .public)")
        }
    }
}
