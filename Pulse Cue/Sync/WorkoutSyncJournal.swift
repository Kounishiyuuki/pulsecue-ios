//
//  WorkoutSyncJournal.swift
//  Pulse Cue
//
//  What the server has acknowledged, per account, kept next to the store.
//
//  Why a journal and not hooks on every write: SwiftData V19 has no revision
//  or "changed since sync" field on Session / StepResult, and a record can be
//  changed from many places (Runner, Free Workout, History, adoption). Instead
//  of trusting every one of them to also queue a mutation — and losing the
//  change when one forgets, or when the process dies between the two saves —
//  the engine compares each owned record with the content the server last
//  acknowledged. A record that differs is unsynced, whoever changed it and
//  whenever.
//
//  The journal holds that acknowledged content, its server revision, the pull
//  cursor and any conflicts, in one file written atomically. The cursor lives
//  here rather than in `SyncCursor` so it can never be ahead of the
//  acknowledgements it summarises. The two stores (SwiftData and this file)
//  are still separate transactions; every crash window between them is
//  recovered by comparing content again, which is what makes the order safe:
//
//  - local save, crash before sync: the record differs from the journal → sent.
//  - upload accepted, crash before the journal write: sent again; the server
//    finds the content equal and acknowledges it without writing.
//  - pull applied to SwiftData, crash before the journal write: the same page
//    is pulled again (cursor not moved); local now equals server → recorded.
//
//  A journal this version cannot read is never overwritten: sync stops and
//  says so, rather than starting over and re-deciding every record.
//

import Foundation

struct WorkoutSyncJournal: Codable, Equatable {
    static let currentVersion = 1

    /// What this device knows about one record on the server.
    struct Entry<Record: Codable & Equatable>: Codable, Equatable {
        /// The server revision the next edit is based on.
        var changeSeq: Int?
        /// The content the server acknowledged at `changeSeq`, or nil when the
        /// server has never acknowledged any (a conflict on first upload).
        var acked: Record?
        /// Set while the server holds a different version that this device
        /// has not decided about. Such a record is not uploaded again.
        var conflict: Conflict<Record>?
    }

    struct Conflict<Record: Codable & Equatable>: Codable, Equatable {
        /// nil: the server holds nothing for this id.
        var server: Record?
        var serverChangeSeq: Int?
        var detectedAt: Date
    }

    /// A server record this device cannot restore as it stands (a required
    /// field is missing, or its session is not here). Kept, not skipped: the
    /// cursor moves past it, so dropping it would lose it for good.
    struct Unresolved<Record: Codable & Equatable>: Codable, Equatable {
        var record: Record
        var changeSeq: Int
        var reason: String
    }

    var version: Int = Self.currentVersion
    var accountID: UUID
    var cursor: Int = 0
    var lastSyncedAt: Date?
    var sessions: [String: Entry<WorkoutSyncSessionRecord>] = [:]
    var stepResults: [String: Entry<WorkoutSyncStepResultRecord>] = [:]
    var unresolvedSessions: [String: Unresolved<WorkoutSyncSessionRecord>] = [:]
    var unresolvedStepResults: [String: Unresolved<WorkoutSyncStepResultRecord>] = [:]

    // Routines (#306). Optional on disk so a journal written before them is
    // read as it is — with no routine acknowledged yet — not as unreadable.
    private var routineEntries: [String: Entry<RoutineSyncRecord>]?
    private var unresolvedRoutineEntries: [String: Unresolved<RoutineSyncRecord>]?
    private var routineCursorValue: Int?

    var routines: [String: Entry<RoutineSyncRecord>] {
        get { routineEntries ?? [:] }
        set { routineEntries = newValue }
    }
    var unresolvedRoutines: [String: Unresolved<RoutineSyncRecord>] {
        get { unresolvedRoutineEntries ?? [:] }
        set { unresolvedRoutineEntries = newValue }
    }
    /// Routines are pulled from their own endpoint, with their own cursor.
    var routineCursor: Int {
        get { routineCursorValue ?? 0 }
        set { routineCursorValue = newValue }
    }

    init(accountID: UUID) {
        self.accountID = accountID
    }

    var conflictCount: Int {
        sessions.values.filter { $0.conflict != nil }.count + stepResults.values.filter { $0.conflict != nil }.count
            + routines.values.filter { $0.conflict != nil }.count
    }

    var unresolvedCount: Int { unresolvedSessions.count + unresolvedStepResults.count + unresolvedRoutines.count }
}

/// Reads and writes one journal file per account.
struct WorkoutSyncJournalStore {
    enum Load: Equatable {
        case missing
        case loaded(WorkoutSyncJournal)
        /// Present but not readable by this version. Never overwritten.
        case unreadable
    }

    enum StoreError: Error, Equatable {
        case unreadableJournal
        case writeFailed
    }

    let directory: URL

    static func `default`() -> WorkoutSyncJournalStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return WorkoutSyncJournalStore(directory: base.appendingPathComponent("WorkoutSync", isDirectory: true))
    }

    func url(for accountID: UUID) -> URL {
        directory.appendingPathComponent("\(accountID.uuidString.lowercased()).json")
    }

    func load(for accountID: UUID) -> Load {
        let url = url(for: accountID)
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url),
              let journal = try? JSONDecoder().decode(WorkoutSyncJournal.self, from: data),
              journal.version == WorkoutSyncJournal.currentVersion,
              journal.accountID == accountID
        else { return .unreadable }
        return .loaded(journal)
    }

    /// The journal to sync with: the stored one, a new one if none exists, or
    /// a refusal when one exists that cannot be read.
    func journalForSync(accountID: UUID) throws -> WorkoutSyncJournal {
        switch load(for: accountID) {
        case let .loaded(journal): return journal
        case .missing: return WorkoutSyncJournal(accountID: accountID)
        case .unreadable: throw StoreError.unreadableJournal
        }
    }

    func save(_ journal: WorkoutSyncJournal) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(journal)
            try data.write(to: url(for: journal.accountID), options: [.atomic])
        } catch {
            throw StoreError.writeFailed
        }
    }

    /// Account data cleanup only (`AccountLocalDataCleanup`).
    func remove(for accountID: UUID) throws {
        let url = url(for: accountID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    func exists(for accountID: UUID) -> Bool {
        FileManager.default.fileExists(atPath: url(for: accountID).path)
    }
}
