//
//  RoutineSyncWire.swift
//  Pulse Cue
//
//  `POST/GET /v1/sync/routines` (server/src/api/routes/syncRoutines.ts).
//  A routine and its steps are one record with one revision, so a reorder or
//  a superset change reaches another device whole or not at all.
//

import Foundation

struct RoutineSyncStepRecord: Codable, Equatable {
    var id: String
    var order: Int
    var title: String
    var sets: Int
    var repsTarget: Int
    var restSeconds: Int
    var note: String
    var isWarmup: Bool
    var exerciseId: String?
    var supersetGroupId: String?
    var updatedAt: Int?

    private enum CodingKeys: String, CodingKey {
        case id, order, title, sets, repsTarget, restSeconds, note, isWarmup, exerciseId, supersetGroupId, updatedAt
    }

    init(id: String, order: Int, title: String, sets: Int, repsTarget: Int, restSeconds: Int, note: String,
         isWarmup: Bool, exerciseId: String?, supersetGroupId: String?, updatedAt: Int?) {
        self.id = id
        self.order = order
        self.title = title
        self.sets = sets
        self.repsTarget = repsTarget
        self.restSeconds = restSeconds
        self.note = note
        self.isWarmup = isWarmup
        self.exerciseId = exerciseId
        self.supersetGroupId = supersetGroupId
        self.updatedAt = updatedAt
    }

    /// Every field, `null` included: the server canonicalises the steps and
    /// compares them as a whole.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(order, forKey: .order)
        try c.encode(title, forKey: .title)
        try c.encode(sets, forKey: .sets)
        try c.encode(repsTarget, forKey: .repsTarget)
        try c.encode(restSeconds, forKey: .restSeconds)
        try c.encode(note, forKey: .note)
        try c.encode(isWarmup, forKey: .isWarmup)
        try c.encode(exerciseId, forKey: .exerciseId)
        try c.encode(supersetGroupId, forKey: .supersetGroupId)
        try c.encode(updatedAt, forKey: .updatedAt)
    }
}

/// A routine as the server holds it. Content is nil only on a tombstone.
struct RoutineSyncRecord: Codable, Equatable {
    var id: String
    var name: String?
    var origin: String?
    var isPinned: Bool?
    var createdAt: Int?
    var updatedAt: Int?
    var steps: [RoutineSyncStepRecord]?
    var deleted: Bool

    private enum CodingKeys: String, CodingKey {
        case id, name, origin, isPinned, createdAt, updatedAt, steps, deleted
    }

    init(id: String, name: String?, origin: String?, isPinned: Bool?, createdAt: Int?, updatedAt: Int?,
         steps: [RoutineSyncStepRecord]?, deleted: Bool) {
        self.id = id
        self.name = name
        self.origin = origin
        self.isPinned = isPinned
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.steps = steps
        self.deleted = deleted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        origin = try c.decodeIfPresent(String.self, forKey: .origin)
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned)
        createdAt = try c.decodeIfPresent(Int.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(Int.self, forKey: .updatedAt)
        steps = try c.decodeIfPresent([RoutineSyncStepRecord].self, forKey: .steps)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }

    /// A delete is `{id, deleted: true}`; a live routine sends every field.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(deleted, forKey: .deleted)
        guard !deleted else { return }
        try c.encode(name, forKey: .name)
        try c.encode(origin, forKey: .origin)
        try c.encode(isPinned, forKey: .isPinned)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(steps, forKey: .steps)
    }
}

struct RoutineSyncUploadRequest: Encodable {
    var routines: [WorkoutSyncConditional<RoutineSyncRecord>]
}

struct RoutineSyncUploadResponse: Decodable, Equatable {
    var changeSeq: Int
    var routineSyncVersion: Int?
    var revisionVersion: Int?
    var accepted: [WorkoutSyncAccepted]?
    var conflicts: [WorkoutSyncConflict<RoutineSyncRecord>]?
}

struct RoutineSyncPullResponse: Decodable, Equatable {
    var changeSeq: Int
    var hasMore: Bool
    var routineSyncVersion: Int?
    var revisionVersion: Int?
    var routines: [WorkoutSyncPulled<RoutineSyncRecord>]
}

enum RoutineSyncCapability {
    static let routineSyncVersion = 1

    static func isSupported(routineSyncVersion: Int?, revisionVersion: Int?) -> Bool {
        (routineSyncVersion ?? 0) >= Self.routineSyncVersion
            && (revisionVersion ?? 0) >= WorkoutSyncCapability.revisionVersion
    }
}

enum RoutineSyncLimits {
    /// `MAX_ROUTINES_PER_REQUEST` in `server/src/api/db/routineSync.ts`.
    static let maxRoutinesPerUpload = 100
}

extension WorkoutSyncAPI {
    /// A server without routine sync answers 404; this default does the same
    /// for an API (a test double) that has no routines.
    func uploadRoutines(_ request: RoutineSyncUploadRequest, sessionToken: String) async throws -> RoutineSyncUploadResponse {
        throw WorkoutSyncAPIError.rejected(status: 404, code: nil)
    }

    func pullRoutines(since: Int, sessionToken: String) async throws -> RoutineSyncPullResponse {
        throw WorkoutSyncAPIError.rejected(status: 404, code: nil)
    }
}
