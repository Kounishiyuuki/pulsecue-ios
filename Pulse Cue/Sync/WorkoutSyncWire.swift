//
//  WorkoutSyncWire.swift
//  Pulse Cue
//
//  The `/v1/sync/workouts` contract (server migration 0007, revisionVersion 1)
//  and the HTTP calls that carry it. See Docs/workout-sync-design.md.
//
//  Every field is always encoded, `null` included. The server keeps a stored
//  value when a field is *absent*; this client knows every field, so it never
//  leaves one out, and a value cleared on the device is cleared on the server.
//

import Foundation

// MARK: - Records

/// A session as the server stores it. `Equatable` is the sync engine's
/// definition of "the same content": the client compares what it would send
/// with what the server last acknowledged.
struct WorkoutSyncSessionRecord: Codable, Equatable {
    var id: String
    var startedAt: Int
    var endedAt: Int?
    var title: String?
    var routineId: String?
    var dayDate: Int?
    var status: String?
    var totalSeconds: Int?
    var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id, startedAt, endedAt, title, routineId, dayDate, status, totalSeconds, deleted
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(endedAt, forKey: .endedAt)
        try c.encode(title, forKey: .title)
        try c.encode(routineId, forKey: .routineId)
        try c.encode(dayDate, forKey: .dayDate)
        try c.encode(status, forKey: .status)
        try c.encode(totalSeconds, forKey: .totalSeconds)
        try c.encode(deleted, forKey: .deleted)
    }

    init(id: String, startedAt: Int, endedAt: Int?, title: String?, routineId: String?,
         dayDate: Int?, status: String?, totalSeconds: Int?, deleted: Bool) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.title = title
        self.routineId = routineId
        self.dayDate = dayDate
        self.status = status
        self.totalSeconds = totalSeconds
        self.deleted = deleted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        startedAt = try c.decode(Int.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Int.self, forKey: .endedAt)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        routineId = try c.decodeIfPresent(String.self, forKey: .routineId)
        dayDate = try c.decodeIfPresent(Int.self, forKey: .dayDate)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        totalSeconds = try c.decodeIfPresent(Int.self, forKey: .totalSeconds)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }
}

struct WorkoutSyncStepResultRecord: Codable, Equatable {
    var id: String
    var sessionId: String
    var exerciseName: String
    var orderIndex: Int
    var reps: Int?
    var weightKg: Double?
    var durationSeconds: Int?
    var completedAt: Int?
    var repsInReserve: Int?
    var setType: String?
    var dropParentResultId: String?
    var supersetGroupIdAtExecution: String?
    var supersetPositionAtExecution: Int?
    var stepId: String?
    var setIndex: Int?
    var done: Bool?
    var memo: String?
    var plannedSetsAtExecution: Int?
    var exerciseIdAtExecution: String?
    var deleted: Bool
    /// Set metadata this record does not speak for: a key the payload left
    /// out, or a value of the wrong type (an RIR of 1.5). Applying the record
    /// keeps the local value of each, so a sender that lacks a field never
    /// erases it and one unreadable value never fails the whole page. Read
    /// from a pull only; never sent, and not part of the record's content.
    var unspecifiedMetadata = UnspecifiedMetadata()

    struct UnspecifiedMetadata: Equatable {
        var keys: Set<CodingKeys> = []
        static func == (_: Self, _: Self) -> Bool { true }
    }

    /// The optional set metadata (#250, #256, #263, #300).
    static let metadataKeys: Set<CodingKeys> = [
        .durationSeconds, .repsInReserve, .setType, .dropParentResultId,
        .supersetGroupIdAtExecution, .supersetPositionAtExecution,
    ]

    enum CodingKeys: String, CodingKey {
        case id, sessionId, exerciseName, orderIndex, reps, weightKg, durationSeconds, completedAt
        case repsInReserve, setType, dropParentResultId, supersetGroupIdAtExecution
        case supersetPositionAtExecution, stepId, setIndex, done, memo, plannedSetsAtExecution
        case exerciseIdAtExecution, deleted
        /// Only in the journal's copy of a pulled record, and only when it has
        /// unspecified metadata. The server never sends it; an upload never
        /// carries it (a tombstone built from an ack clears it first).
        case unspecifiedMetadata
    }

    init(id: String, sessionId: String, exerciseName: String, orderIndex: Int, reps: Int?,
         weightKg: Double?, durationSeconds: Int?, completedAt: Int?, repsInReserve: Int?,
         setType: String?, dropParentResultId: String?, supersetGroupIdAtExecution: String?,
         supersetPositionAtExecution: Int?, stepId: String?, setIndex: Int?, done: Bool?,
         memo: String?, plannedSetsAtExecution: Int?, exerciseIdAtExecution: String?, deleted: Bool) {
        self.id = id
        self.sessionId = sessionId
        self.exerciseName = exerciseName
        self.orderIndex = orderIndex
        self.reps = reps
        self.weightKg = weightKg
        self.durationSeconds = durationSeconds
        self.completedAt = completedAt
        self.repsInReserve = repsInReserve
        self.setType = setType
        self.dropParentResultId = dropParentResultId
        self.supersetGroupIdAtExecution = supersetGroupIdAtExecution
        self.supersetPositionAtExecution = supersetPositionAtExecution
        self.stepId = stepId
        self.setIndex = setIndex
        self.done = done
        self.memo = memo
        self.plannedSetsAtExecution = plannedSetsAtExecution
        self.exerciseIdAtExecution = exerciseIdAtExecution
        self.deleted = deleted
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(exerciseName, forKey: .exerciseName)
        try c.encode(orderIndex, forKey: .orderIndex)
        try c.encode(reps, forKey: .reps)
        try c.encode(weightKg, forKey: .weightKg)
        try c.encode(durationSeconds, forKey: .durationSeconds)
        try c.encode(completedAt, forKey: .completedAt)
        try c.encode(repsInReserve, forKey: .repsInReserve)
        try c.encode(setType, forKey: .setType)
        try c.encode(dropParentResultId, forKey: .dropParentResultId)
        try c.encode(supersetGroupIdAtExecution, forKey: .supersetGroupIdAtExecution)
        try c.encode(supersetPositionAtExecution, forKey: .supersetPositionAtExecution)
        try c.encode(stepId, forKey: .stepId)
        try c.encode(setIndex, forKey: .setIndex)
        try c.encode(done, forKey: .done)
        try c.encode(memo, forKey: .memo)
        try c.encode(plannedSetsAtExecution, forKey: .plannedSetsAtExecution)
        try c.encode(exerciseIdAtExecution, forKey: .exerciseIdAtExecution)
        try c.encode(deleted, forKey: .deleted)
        // A stored conflict or unresolved record must still say which metadata
        // it does not speak for, or a later "use the server's" would clear it.
        if !unspecifiedMetadata.keys.isEmpty {
            try c.encode(unspecifiedMetadata.keys.map(\.rawValue).sorted(), forKey: .unspecifiedMetadata)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        exerciseName = try c.decode(String.self, forKey: .exerciseName)
        orderIndex = try c.decode(Int.self, forKey: .orderIndex)
        reps = try c.decodeIfPresent(Int.self, forKey: .reps)
        weightKg = try c.decodeIfPresent(Double.self, forKey: .weightKg)
        completedAt = try c.decodeIfPresent(Int.self, forKey: .completedAt)
        // Metadata: absent, explicit null and unreadable are three things.
        // Null clears; absent and unreadable leave the local value alone.
        var unspecified = Set<CodingKeys>()
        func metadata<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> T? {
            guard c.contains(key) else { unspecified.insert(key); return nil }
            if (try? c.decodeNil(forKey: key)) == true { return nil }
            if let value = try? c.decode(type, forKey: key) { return value }
            unspecified.insert(key)
            return nil
        }
        durationSeconds = metadata(Int.self, .durationSeconds)
        repsInReserve = metadata(Int.self, .repsInReserve)
        setType = metadata(String.self, .setType)
        dropParentResultId = metadata(String.self, .dropParentResultId)
        supersetGroupIdAtExecution = metadata(String.self, .supersetGroupIdAtExecution)
        supersetPositionAtExecution = metadata(Int.self, .supersetPositionAtExecution)
        if let stored = try? c.decodeIfPresent([String].self, forKey: .unspecifiedMetadata) {
            unspecified.formUnion(stored.compactMap(CodingKeys.init(rawValue:)).filter(Self.metadataKeys.contains))
        }
        unspecifiedMetadata = UnspecifiedMetadata(keys: unspecified)
        stepId = try c.decodeIfPresent(String.self, forKey: .stepId)
        setIndex = try c.decodeIfPresent(Int.self, forKey: .setIndex)
        done = try c.decodeIfPresent(Bool.self, forKey: .done)
        memo = try c.decodeIfPresent(String.self, forKey: .memo)
        plannedSetsAtExecution = try c.decodeIfPresent(Int.self, forKey: .plannedSetsAtExecution)
        exerciseIdAtExecution = try c.decodeIfPresent(String.self, forKey: .exerciseIdAtExecution)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }
}

// MARK: - Requests and responses

/// A record plus the revision the edit is based on. `nil` base is sent as
/// JSON `null`: "this device has never seen it on the server".
struct WorkoutSyncConditional<Record: Codable & Equatable>: Encodable {
    var record: Record
    var baseChangeSeq: Int?

    private enum BaseKey: String, CodingKey { case baseChangeSeq }

    func encode(to encoder: Encoder) throws {
        try record.encode(to: encoder)
        var c = encoder.container(keyedBy: BaseKey.self)
        try c.encode(baseChangeSeq, forKey: .baseChangeSeq)
    }
}

struct WorkoutSyncUploadRequest: Encodable {
    var sessions: [WorkoutSyncConditional<WorkoutSyncSessionRecord>]
    var stepResults: [WorkoutSyncConditional<WorkoutSyncStepResultRecord>]
}

struct WorkoutSyncAccepted: Decodable, Equatable {
    var id: String
    var changeSeq: Int
}

struct WorkoutSyncConflict<Record: Decodable & Equatable>: Decodable, Equatable {
    var id: String
    /// What the server holds, or nil when it holds nothing for this id.
    var server: WorkoutSyncPulled<Record>?
}

/// A pulled record and its revision.
struct WorkoutSyncPulled<Record: Decodable & Equatable>: Decodable, Equatable {
    var record: Record
    var changeSeq: Int

    private enum Key: String, CodingKey { case changeSeq }

    init(record: Record, changeSeq: Int) {
        self.record = record
        self.changeSeq = changeSeq
    }

    init(from decoder: Decoder) throws {
        record = try Record(from: decoder)
        changeSeq = try decoder.container(keyedBy: Key.self).decode(Int.self, forKey: .changeSeq)
    }
}

struct WorkoutSyncUploadResponse: Decodable, Equatable {
    struct Accepted: Decodable, Equatable {
        var sessions: [WorkoutSyncAccepted]
        var stepResults: [WorkoutSyncAccepted]
    }
    struct Conflicts: Decodable, Equatable {
        var sessions: [WorkoutSyncConflict<WorkoutSyncSessionRecord>]
        var stepResults: [WorkoutSyncConflict<WorkoutSyncStepResultRecord>]
    }
    var changeSeq: Int
    var setMetadataVersion: Int?
    var revisionVersion: Int?
    var accepted: Accepted?
    var conflicts: Conflicts?
}

struct WorkoutSyncPullResponse: Decodable, Equatable {
    var changeSeq: Int
    var hasMore: Bool
    var setMetadataVersion: Int?
    var revisionVersion: Int?
    var sessions: [WorkoutSyncPulled<WorkoutSyncSessionRecord>]
    var stepResults: [WorkoutSyncPulled<WorkoutSyncStepResultRecord>]
}

/// The server capabilities this client needs before it treats anything as
/// synced. An older server answers 200 while dropping fields it does not
/// know, or overwriting despite `baseChangeSeq`.
enum WorkoutSyncCapability {
    static let setMetadataVersion = 1
    static let revisionVersion = 1

    static func isSupported(setMetadataVersion: Int?, revisionVersion: Int?) -> Bool {
        (setMetadataVersion ?? 0) >= Self.setMetadataVersion && (revisionVersion ?? 0) >= Self.revisionVersion
    }
}

// MARK: - Limits (server/src/api/routes/syncWorkouts.ts)

enum WorkoutSyncLimits {
    /// Sessions and step results together, per upload.
    static let maxRecordsPerUpload = 500
}

// MARK: - HTTP

enum WorkoutSyncAPIError: Error, Equatable {
    case notConfigured
    /// Network, timeout, 5xx. Retry later.
    case unavailable
    /// 401/403. The session is not valid for sync; do not retry until it is.
    case unauthorized
    /// The server refused the request as built. Retrying it unchanged cannot
    /// succeed, so it is reported rather than retried.
    case rejected(status: Int, code: String?)
    /// 429. Waiting helps; `Retry-After` (seconds) when the server sent one.
    case rateLimited(retryAfterSeconds: Int?)
    /// 503 `sync_paused`: the server has sync turned off for now, or not yet
    /// open to this account. Nothing was stored; waiting helps.
    case paused(retryAfterSeconds: Int?)
    case malformedResponse
}

protocol WorkoutSyncAPI {
    func upload(_ request: WorkoutSyncUploadRequest, sessionToken: String) async throws -> WorkoutSyncUploadResponse
    func pull(since: Int, sessionToken: String) async throws -> WorkoutSyncPullResponse
    /// Routines (`RoutineSyncWire.swift`). Default: not supported (404).
    func uploadRoutines(_ request: RoutineSyncUploadRequest, sessionToken: String) async throws -> RoutineSyncUploadResponse
    func pullRoutines(since: Int, sessionToken: String) async throws -> RoutineSyncPullResponse
}

struct WorkoutSyncAPIClient: WorkoutSyncAPI {
    private let baseURL: URL?
    private let transport: any AccountHTTPTransport

    init(configuration: PulseCueAPIConfiguration, transport: any AccountHTTPTransport = URLSessionAccountTransport()) {
        self.baseURL = configuration.baseURL
        self.transport = transport
    }

    #if DEBUG
    /// For the local-Worker integration test only: `PulseCueAPIConfiguration`
    /// accepts HTTPS alone, and a local Worker serves plain HTTP.
    init(unvalidatedBaseURL: URL, transport: any AccountHTTPTransport = URLSessionAccountTransport()) {
        self.baseURL = unvalidatedBaseURL
        self.transport = transport
    }
    #endif

    func upload(_ request: WorkoutSyncUploadRequest, sessionToken: String) async throws -> WorkoutSyncUploadResponse {
        let body: Data
        do { body = try JSONEncoder().encode(request) } catch { throw WorkoutSyncAPIError.malformedResponse }
        let (data, response) = try await send(path: "v1/sync/workouts", method: "POST", body: body, token: sessionToken)
        try classify(response, data)
        return try decode(WorkoutSyncUploadResponse.self, data)
    }

    func pull(since: Int, sessionToken: String) async throws -> WorkoutSyncPullResponse {
        let (data, response) = try await send(path: "v1/sync/workouts?since=\(since)", method: "GET", body: nil, token: sessionToken)
        try classify(response, data)
        return try decode(WorkoutSyncPullResponse.self, data)
    }

    func uploadRoutines(_ request: RoutineSyncUploadRequest, sessionToken: String) async throws -> RoutineSyncUploadResponse {
        let body: Data
        do { body = try JSONEncoder().encode(request) } catch { throw WorkoutSyncAPIError.malformedResponse }
        let (data, response) = try await send(path: "v1/sync/routines", method: "POST", body: body, token: sessionToken)
        try classify(response, data)
        return try decode(RoutineSyncUploadResponse.self, data)
    }

    func pullRoutines(since: Int, sessionToken: String) async throws -> RoutineSyncPullResponse {
        let (data, response) = try await send(path: "v1/sync/routines?since=\(since)", method: "GET", body: nil, token: sessionToken)
        try classify(response, data)
        return try decode(RoutineSyncPullResponse.self, data)
    }

    private func send(path: String, method: String, body: Data?, token: String) async throws -> (Data, HTTPURLResponse) {
        guard let baseURL, let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw WorkoutSyncAPIError.notConfigured
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        do {
            return try await transport.send(request)
        } catch {
            throw WorkoutSyncAPIError.unavailable
        }
    }

    private func classify(_ response: HTTPURLResponse, _ data: Data) throws {
        switch response.statusCode {
        case 200..<300: return
        case 401, 403: throw WorkoutSyncAPIError.unauthorized
        case 429:
            let header = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces)
            throw WorkoutSyncAPIError.rateLimited(retryAfterSeconds: header.flatMap { Int($0) }.map { max(0, $0) })
        // 404: an endpoint this server does not have (routines on a server
        // from before 0008). Not retried as if the network were down.
        case 400, 404, 409, 413:
            struct Body: Decodable { struct E: Decodable { var code: String? }; var error: E? }
            let code = (try? JSONDecoder().decode(Body.self, from: data))?.error?.code
            throw WorkoutSyncAPIError.rejected(status: response.statusCode, code: code)
        case 503:
            struct Body: Decodable { struct E: Decodable { var code: String? }; var error: E? }
            guard (try? JSONDecoder().decode(Body.self, from: data))?.error?.code == "sync_paused" else {
                throw WorkoutSyncAPIError.unavailable
            }
            let header = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces)
            throw WorkoutSyncAPIError.paused(retryAfterSeconds: header.flatMap { Int($0) }.map { max(0, $0) })
        default: throw WorkoutSyncAPIError.unavailable
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw WorkoutSyncAPIError.malformedResponse }
    }
}
