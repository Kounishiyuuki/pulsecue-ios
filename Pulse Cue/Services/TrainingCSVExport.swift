//
//  TrainingCSVExport.swift
//  Pulse Cue
//
//  Spreadsheet exports of the current owner's records: one row per set, per
//  meal and per day. UTF-8 with a byte-order mark and CRLF line ends so
//  Numbers and Excel open the Japanese text correctly; RFC 4180 quoting.
//  For reading elsewhere only — restore uses the JSON backup.
//

import Foundation
import SwiftData

enum CSVTable {
    static func make(header: [String], rows: [[String]]) -> Data {
        let lines = ([header] + rows).map { $0.map(quote).joined(separator: ",") }
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data((lines.joined(separator: "\r\n") + "\r\n").utf8))
        return data
    }

    /// Quotes a field that needs it. A field starting with =, +, -, @, tab or
    /// carriage return is prefixed with an apostrophe so a spreadsheet shows
    /// it as text and never runs it (OWASP CSV injection). The app's own
    /// numbers are never negative, so no real number is affected.
    static func quote(_ field: String) -> String {
        var value = field
        if let first = value.first, "=+-@\t\r".contains(first) { value = "'" + value }
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

@MainActor
enum TrainingCSVExport {

    struct File {
        let name: String
        let data: Data
    }

    static func files(context: ModelContext, scope: WorkoutDataScope, calendar: Calendar = .current) throws -> [File] {
        guard scope != .undetermined else { throw LocalBackupError.scopeUndetermined }
        return [
            File(name: "PulseCue-トレーニング.csv", data: try workouts(context: context, scope: scope, calendar: calendar)),
            File(name: "PulseCue-食事.csv", data: try meals(context: context, scope: scope)),
            File(name: "PulseCue-体重と睡眠.csv", data: try body(context: context, scope: scope)),
        ]
    }

    static let temporaryPrefix = "PulseCueExport-"

    /// Writes the files to a fresh temporary folder and returns their URLs,
    /// for the share sheet. Earlier exports are removed first; the screen also
    /// removes this one when the share sheet closes.
    static func writeTemporary(_ files: [File]) throws -> [URL] {
        removeTemporary()
        let folder = URL.temporaryDirectory.appending(path: "\(temporaryPrefix)\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try files.map { file in
            let url = folder.appending(path: file.name)
            try file.data.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        }
    }

    /// Deletes every export folder this app left in its temporary directory.
    static func removeTemporary() {
        let items = (try? FileManager.default.contentsOfDirectory(at: URL.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.lastPathComponent.hasPrefix(temporaryPrefix) {
            try? FileManager.default.removeItem(at: item)
        }
    }

    // MARK: - Tables

    static func workouts(context: ModelContext, scope: WorkoutDataScope, calendar: Calendar = .current) throws -> Data {
        let sessions = scope.visible(try context.fetch(FetchDescriptor<Session>())).filter { $0.status != .inProgress }
        let sessionById = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let results = scope.visible(try context.fetch(FetchDescriptor<StepResult>())).filter { sessionById[$0.sessionId] != nil }
        let steps = Dictionary(try context.fetch(FetchDescriptor<Step>()).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let routineNames = Dictionary(try context.fetch(FetchDescriptor<Routine>()).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })

        struct Record: Hashable { let sessionId: UUID; let stepId: UUID }
        let byRecord = Dictionary(grouping: results) { Record(sessionId: $0.sessionId, stepId: $0.stepId) }
        let ordered = byRecord.keys.sorted { lhs, rhs in
            let l = sessionById[lhs.sessionId]!.startedAt, r = sessionById[rhs.sessionId]!.startedAt
            if l != r { return l < r }
            let lo = steps[lhs.stepId]?.order ?? .max, ro = steps[rhs.stepId]?.order ?? .max
            return lo != ro ? lo < ro : lhs.stepId.uuidString < rhs.stepId.uuidString
        }

        var rows: [[String]] = []
        for record in ordered {
            let session = sessionById[record.sessionId]!
            let recordResults = byRecord[record]!.sorted { $0.setIndex < $1.setIndex }
            let identity = HistoricalExerciseIdentity.resolve(results: recordResults, step: steps[record.stepId])
            let labels = SetTypeNumbering.labels(forResults: recordResults)
            for result in recordResults {
                rows.append([
                    date(session.startedAt, calendar: calendar),
                    time(session.startedAt, calendar: calendar),
                    routineNames[session.routineId] ?? "",
                    session.status == .completed ? "完了" : "中断",
                    identity.title ?? "",
                    identity.exerciseId ?? "",
                    labels[result.id]?.text ?? "セット \(result.setIndex + 1)",
                    kind(result.setType),
                    result.weightKg.map(SetWeight.number) ?? "",
                    result.actualReps.map(String.init) ?? "",
                    result.actualDurationSeconds.map(String.init) ?? "",
                    result.repsInReserve.map(String.init) ?? "",
                    result.done ? "実施" : "スキップ",
                    result.memo ?? "",
                ])
            }
        }
        return CSVTable.make(
            header: ["日付", "開始時刻", "ルーティン", "ワークアウト", "種目", "種目ID", "セット", "種類", "重量(kg)", "回数", "時間(秒)", "RIR", "状態", "メモ"],
            rows: rows
        )
    }

    static func meals(context: ModelContext, scope: WorkoutDataScope) throws -> Data {
        let meals = scope.visible(try context.fetch(FetchDescriptor<MealEntry>()))
            .sorted { ($0.dayDate, $0.createdAt) < ($1.dayDate, $1.createdAt) }
        let rows = meals.map { meal in
            [
                date(meal.dayDate, calendar: .current),
                MealSlot(rawValue: meal.slotRaw)?.label ?? meal.slotRaw,
                meal.name,
                String(meal.kcal),
                meal.proteinGrams.map(String.init) ?? "",
                meal.carbGrams.map(String.init) ?? "",
                meal.fatGrams.map(String.init) ?? "",
                MealStatus(rawValue: meal.statusRaw)?.label ?? meal.statusRaw,
                meal.note ?? "",
            ]
        }
        return CSVTable.make(header: ["日付", "区分", "名前", "kcal", "たんぱく質(g)", "炭水化物(g)", "脂質(g)", "状態", "メモ"], rows: rows)
    }

    static func body(context: ModelContext, scope: WorkoutDataScope) throws -> Data {
        let logs = scope.visible(try context.fetch(FetchDescriptor<DayLog>())).sorted { $0.date < $1.date }
        let rows = logs.map { log in
            [
                date(log.date, calendar: .current),
                log.weightKg.map(SetWeight.number) ?? "",
                log.sleepMinutes.map(String.init) ?? "",
                log.intakeCalories.map(String.init) ?? "",
                log.exerciseCalories.map(String.init) ?? "",
                log.note ?? "",
            ]
        }
        return CSVTable.make(header: ["日付", "体重(kg)", "睡眠(分)", "摂取kcal", "運動kcal", "メモ"], rows: rows)
    }

    // MARK: - Formatting

    private static func kind(_ type: WorkoutSetType) -> String {
        switch type {
        case .warmup: return "ウォームアップ"
        case .working: return "本番"
        case .drop: return "ドロップ"
        }
    }

    /// "2026-12-23": sortable in every spreadsheet, whatever its locale.
    static func date(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func time(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}
