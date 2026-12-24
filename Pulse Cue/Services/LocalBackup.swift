//
//  LocalBackup.swift
//  Pulse Cue
//
//  The on-disk backup format: a versioned JSON envelope around one owner's
//  records, with a SHA-256 over the header and the payload so a damaged or
//  hand-edited file is refused before anything is read into the store. It is
//  damage detection, not tamper-proofing: anyone can recompute an unkeyed
//  hash. Ownership is protected by the restore's rules, not by the file.
//
//  A backup holds exactly one owner's data — the scope it was made in — and
//  no row carries an owner of its own: on restore every row takes the owner
//  the restore decides (`LocalBackupRestore`), so a file can never smuggle
//  another account's rows in. Credentials, sync journals, the Runner's
//  in-progress state and other device bookkeeping are never written.
//
//  Dates are written as `timeIntervalSinceReferenceDate`, the value `Date`
//  stores, so a restored row is bit-for-bit the row that was backed up and a
//  second restore of the same file finds it identical.
//

import Foundation
import CryptoKit

// MARK: - Rows

struct BackupRoutine: Codable, Equatable {
    var id: UUID
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var isPinned: Bool
    var origin: String?
    var savedTrainingPlanId: UUID?
    var planDayIndex: Int?
}

struct BackupStep: Codable, Equatable {
    var id: UUID
    var routineId: UUID
    var order: Int
    var title: String
    var sets: Int
    var repsTarget: Int
    var restSeconds: Int
    var note: String
    var isWarmup: Bool
    var exerciseId: String?
    var supersetGroupId: UUID?
    /// Last edit, as routine sync sends it. Kept so a restored routine equals
    /// the server's copy instead of conflicting with it. Omitted when nil, so
    /// files without it decode (and digest) as before.
    var updatedAt: Date? = nil
}

struct BackupSession: Codable, Equatable {
    var id: UUID
    var routineId: UUID
    var dayDate: Date
    var startedAt: Date
    var endedAt: Date?
    var status: String
    var totalSeconds: Int
}

struct BackupSetResult: Codable, Equatable {
    var id: UUID
    var sessionId: UUID
    var stepId: UUID
    var setIndex: Int
    var done: Bool
    var actualReps: Int?
    var memo: String?
    var weightKg: Double?
    var plannedSetsAtExecution: Int?
    var exerciseIdAtExecution: String?
    var exerciseTitleAtExecution: String?
    var actualDurationSeconds: Int?
    var repsInReserve: Int?
    var setTypeRaw: String?
    var dropParentResultId: UUID?
    var supersetGroupIdAtExecution: UUID?
    var supersetPositionAtExecution: Int?
}

struct BackupTrainingPlan: Codable, Equatable {
    var id: UUID
    var name: String
    var goalRaw: String
    var splitRaw: String
    var daysPerWeek: Int
    var createdAt: Date
    var updatedAt: Date
}

/// The routines that have been Days of a plan (`WeeklyPlanDayMemory`), so a
/// Day deleted before the backup still counts toward the plan's past weeks
/// after a restore. Routine IDs only, like the device-side memory.
struct BackupPlanDayMemory: Codable, Equatable {
    var planId: UUID
    var routineIds: [UUID]
}

struct BackupGym: Codable, Equatable {
    var id: UUID
    var name: String
    var officialUrl: String?
    var isActive: Bool
    var createdAt: Date
    var updatedAt: Date
}

struct BackupGymMachine: Codable, Equatable {
    var id: UUID
    var gymId: UUID
    var machineId: String
    var displayName: String
    var isAvailable: Bool
    var addedAt: Date
}

struct BackupCustomMachine: Codable, Equatable {
    var id: UUID
    var gymId: UUID
    var displayName: String
    var bodyParts: [String]
    var equipmentType: String?
    var notes: String?
    var isAvailable: Bool
    var createdAt: Date
    var updatedAt: Date
}

struct BackupMeal: Codable, Equatable {
    var id: UUID
    var dayDate: Date
    var slotRaw: String
    var name: String
    var kcal: Int
    var proteinGrams: Int?
    var carbGrams: Int?
    var fatGrams: Int?
    var statusRaw: String
    var sourceRaw: String
    var note: String?
    var createdAt: Date
}

/// A day's body and intake record. Identified by its day, not an id.
struct BackupDayLog: Codable, Equatable {
    var date: Date
    var intakeCalories: Int?
    var exerciseCalories: Int?
    var sleepMinutes: Int?
    var weightKg: Double?
    var note: String?
}

struct BackupProfile: Codable, Equatable {
    var id: UUID
    var heightCm: Int
    var ageYears: Int
    var biologicalSexRaw: String
    var activityFactorRaw: String
    var goalWeightKg: Double
    var weeklyChangeKg: Double
    var updatedAt: Date
    var trainingGoalRaw: String?
    var experienceLevelRaw: String?
    var trainingDaysPerWeek: Int?
    var preferredSessionMinutes: Int?
    var profileOnboardingCompletedAt: Date?
}

/// Preferences worth carrying to a new phone. Each is only ever applied where
/// the destination has no value of its own (see `LocalBackupRestore`).
struct BackupSettings: Codable, Equatable {
    var appearance: String?
    var soundEnabled: Bool?
    var hapticsEnabled: Bool?
    var restNotificationsEnabled: Bool?
    /// The plate calculator's bar and plate set, as stored.
    var plateCalculator: Data?
    /// The owner's favorite meals, as stored.
    var favoriteMealTemplates: Data?
    /// The owner's intake and body targets, as stored.
    var healthTargets: Data?

    var isEmpty: Bool { self == BackupSettings() }
}

struct BackupPayload: Codable, Equatable {
    var routines: [BackupRoutine] = []
    var steps: [BackupStep] = []
    var sessions: [BackupSession] = []
    var setResults: [BackupSetResult] = []
    var trainingPlans: [BackupTrainingPlan] = []
    var gyms: [BackupGym] = []
    var gymMachines: [BackupGymMachine] = []
    var customMachines: [BackupCustomMachine] = []
    var meals: [BackupMeal] = []
    var dayLogs: [BackupDayLog] = []
    var profiles: [BackupProfile] = []
    var settings = BackupSettings()
    /// Optional and nil when empty, so it is left out of the encoding and a
    /// file written before it existed keeps the same digest.
    var planDayMemory: [BackupPlanDayMemory]?

    init() {}

    /// Lists a newer version adds are optional for this one; a list this
    /// version knows but the file lacks reads as empty.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        routines = try c.decodeIfPresent([BackupRoutine].self, forKey: .routines) ?? []
        steps = try c.decodeIfPresent([BackupStep].self, forKey: .steps) ?? []
        sessions = try c.decodeIfPresent([BackupSession].self, forKey: .sessions) ?? []
        setResults = try c.decodeIfPresent([BackupSetResult].self, forKey: .setResults) ?? []
        trainingPlans = try c.decodeIfPresent([BackupTrainingPlan].self, forKey: .trainingPlans) ?? []
        gyms = try c.decodeIfPresent([BackupGym].self, forKey: .gyms) ?? []
        gymMachines = try c.decodeIfPresent([BackupGymMachine].self, forKey: .gymMachines) ?? []
        customMachines = try c.decodeIfPresent([BackupCustomMachine].self, forKey: .customMachines) ?? []
        meals = try c.decodeIfPresent([BackupMeal].self, forKey: .meals) ?? []
        dayLogs = try c.decodeIfPresent([BackupDayLog].self, forKey: .dayLogs) ?? []
        profiles = try c.decodeIfPresent([BackupProfile].self, forKey: .profiles) ?? []
        settings = try c.decodeIfPresent(BackupSettings.self, forKey: .settings) ?? BackupSettings()
        planDayMemory = try c.decodeIfPresent([BackupPlanDayMemory].self, forKey: .planDayMemory)
    }
}

/// Whose data a backup holds.
enum BackupOwner: Codable, Equatable {
    case guest
    case account(UUID)

    init(scope: WorkoutDataScope) throws {
        switch scope {
        case .guest: self = .guest
        case let .account(id): self = .account(id)
        case .undetermined: throw LocalBackupError.scopeUndetermined
        }
    }

    var accountID: UUID? {
        if case let .account(id) = self { return id }
        return nil
    }

    private enum CodingKeys: String, CodingKey { case kind, accountID }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "guest": self = .guest
        case "account": self = .account(try c.decode(UUID.self, forKey: .accountID))
        default: throw LocalBackupError.corrupted("所有者の種類が不明です")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .guest: try c.encode("guest", forKey: .kind)
        case let .account(id):
            try c.encode("account", forKey: .kind)
            try c.encode(id, forKey: .accountID)
        }
    }
}

struct BackupEnvelope: Codable, Equatable {
    static let formatName = "pulsecue.backup"
    /// Bump on any change an older build could misread, and teach
    /// `LocalBackupCodec.decode` to read the old one.
    static let currentFormatVersion = 1

    var format: String
    var formatVersion: Int
    var createdAt: Date
    var appVersion: String
    var owner: BackupOwner
    var payloadSHA256: String
    var payload: BackupPayload
}

// MARK: - Errors

enum LocalBackupError: LocalizedError, Equatable {
    case notABackup
    case newerVersion(Int)
    case corrupted(String)
    case integrityMismatch
    case scopeUndetermined

    var errorDescription: String? {
        switch self {
        case .notABackup:
            return "PulseCue のバックアップファイルではありません。"
        case let .newerVersion(version):
            return "このバックアップは新しいバージョンのアプリで作成されています（形式 \(version)）。アプリを更新してから復元してください。"
        case let .corrupted(detail):
            return "バックアップファイルが壊れているため復元できません。（\(detail)）"
        case .integrityMismatch:
            return "バックアップファイルの内容が作成時から変わっているため復元できません。"
        case .scopeUndetermined:
            return "アカウントの状態を確認中です。少し待ってからもう一度お試しください。"
        }
    }
}

// MARK: - Codec

enum LocalBackupCodec {

    static func encode(_ payload: BackupPayload, owner: BackupOwner, createdAt: Date, appVersion: String) throws -> Data {
        let envelope = BackupEnvelope(
            format: BackupEnvelope.formatName,
            formatVersion: BackupEnvelope.currentFormatVersion,
            createdAt: createdAt,
            appVersion: appVersion,
            owner: owner,
            payloadSHA256: try digest(of: payload, owner: owner, createdAt: createdAt,
                                       appVersion: appVersion, formatVersion: BackupEnvelope.currentFormatVersion),
            payload: payload
        )
        let encoder = makeEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(envelope)
    }

    /// Reads and checks a file: right format, a version this build reads, an
    /// intact payload, and rows that refer to each other consistently.
    /// Throws `LocalBackupError`; never returns a half-valid envelope.
    static func decode(_ data: Data) throws -> BackupEnvelope {
        struct Header: Decodable { let format: String?; let formatVersion: Int? }
        let decoder = makeDecoder()
        guard let header = try? decoder.decode(Header.self, from: data),
              header.format == BackupEnvelope.formatName,
              let version = header.formatVersion
        else { throw LocalBackupError.notABackup }
        guard version <= BackupEnvelope.currentFormatVersion else { throw LocalBackupError.newerVersion(version) }
        guard version >= 1 else { throw LocalBackupError.corrupted("形式 \(version)") }

        let envelope: BackupEnvelope
        do {
            envelope = try decoder.decode(BackupEnvelope.self, from: data)
        } catch let error as LocalBackupError {
            throw error
        } catch {
            throw LocalBackupError.corrupted("読み取れない項目があります")
        }
        guard try digest(of: envelope.payload, owner: envelope.owner, createdAt: envelope.createdAt,
                         appVersion: envelope.appVersion, formatVersion: envelope.formatVersion) == envelope.payloadSHA256 else {
            throw LocalBackupError.integrityMismatch
        }
        try validate(envelope.payload)
        return envelope
    }

    /// SHA-256 of the canonical encoding (sorted keys, no whitespace) of the
    /// header and payload. Recomputed from the decoded values on read, so a
    /// changed value anywhere — the owner included — is caught.
    static func digest(of payload: BackupPayload, owner: BackupOwner, createdAt: Date,
                       appVersion: String, formatVersion: Int) throws -> String {
        struct Signed: Encodable {
            let format: String, formatVersion: Int, createdAt: Date, appVersion: String
            let owner: BackupOwner, payload: BackupPayload
        }
        let encoder = makeEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(Signed(format: BackupEnvelope.formatName, formatVersion: formatVersion,
                                              createdAt: createdAt, appVersion: appVersion, owner: owner, payload: payload))
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Structural checks a hash cannot make: unique ids, references that
    /// resolve inside the file, values the models can hold.
    static func validate(_ payload: BackupPayload) throws {
        func unique<T>(_ items: [T], _ id: (T) -> UUID, _ name: String) throws -> Set<UUID> {
            let ids = items.map(id)
            let set = Set(ids)
            guard set.count == ids.count else { throw LocalBackupError.corrupted("\(name)のIDが重複しています") }
            return set
        }
        let routineIds = try unique(payload.routines, \.id, "ルーティン")
        _ = try unique(payload.steps, \.id, "種目")
        let sessionIds = try unique(payload.sessions, \.id, "ワークアウト")
        _ = try unique(payload.setResults, \.id, "セット")
        let planIds = try unique(payload.trainingPlans, \.id, "週間プラン")
        let gymIds = try unique(payload.gyms, \.id, "ジム")
        _ = try unique(payload.gymMachines, \.id, "マシン")
        _ = try unique(payload.customMachines, \.id, "自作マシン")
        _ = try unique(payload.meals, \.id, "食事")
        _ = try unique(payload.profiles, \.id, "プロフィール")

        let memory = payload.planDayMemory ?? []
        _ = try unique(memory, \.planId, "週間プランのDay履歴")
        guard memory.allSatisfy({ planIds.contains($0.planId) }) else {
            throw LocalBackupError.corrupted("週間プランのないDay履歴があります")
        }
        guard payload.steps.allSatisfy({ routineIds.contains($0.routineId) }) else {
            throw LocalBackupError.corrupted("ルーティンのない種目があります")
        }
        guard payload.setResults.allSatisfy({ sessionIds.contains($0.sessionId) }) else {
            throw LocalBackupError.corrupted("ワークアウトのないセットがあります")
        }
        guard payload.gymMachines.allSatisfy({ gymIds.contains($0.gymId) }),
              payload.customMachines.allSatisfy({ gymIds.contains($0.gymId) }) else {
            throw LocalBackupError.corrupted("ジムのないマシンがあります")
        }
        guard payload.sessions.allSatisfy({ SessionStatus(rawValue: $0.status) != nil && $0.status != SessionStatus.inProgress.rawValue && $0.totalSeconds >= 0 }) else {
            throw LocalBackupError.corrupted("ワークアウトの状態が不正です")
        }
        let resultIdsBySession = Dictionary(grouping: payload.setResults, by: \.sessionId).mapValues { Set($0.map(\.id)) }
        guard payload.setResults.allSatisfy({ result in
            result.dropParentResultId.map { resultIdsBySession[result.sessionId]?.contains($0) == true } ?? true
        }) else {
            throw LocalBackupError.corrupted("ドロップの親セットが見つかりません")
        }
        guard payload.setResults.allSatisfy({ ($0.actualReps ?? 0) >= 0 && ($0.weightKg.map { $0.isFinite && $0 >= 0 } ?? true) }) else {
            throw LocalBackupError.corrupted("セットの値が不正です")
        }
        guard payload.meals.allSatisfy({ MealSlot(rawValue: $0.slotRaw) != nil && MealStatus(rawValue: $0.statusRaw) != nil && $0.kcal >= 0 }) else {
            throw LocalBackupError.corrupted("食事の値が不正です")
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(date.timeIntervalSinceReferenceDate)
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(Double.self)
            guard value.isFinite else { throw LocalBackupError.corrupted("日付が不正です") }
            return Date(timeIntervalSinceReferenceDate: value)
        }
        return decoder
    }
}
