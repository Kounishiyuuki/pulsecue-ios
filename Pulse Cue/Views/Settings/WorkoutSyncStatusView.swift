//
//  WorkoutSyncStatusView.swift
//  Pulse Cue
//
//  The minimum the account section says about workout sync. Shown only while
//  the feature is on and an account is in scope. It never says 同期済み unless
//  the last pass completed and nothing is pending, in conflict or unresolved.
//

import SwiftUI

private struct WorkoutSyncKey: EnvironmentKey {
    static let defaultValue: WorkoutSyncCoordinator? = nil
}

extension EnvironmentValues {
    var workoutSync: WorkoutSyncCoordinator? {
        get { self[WorkoutSyncKey.self] }
        set { self[WorkoutSyncKey.self] = newValue }
    }
}

struct WorkoutSyncStatusView: View {
    @ObservedObject var coordinator: WorkoutSyncCoordinator
    @State private var confirmResolve = false
    /// Fixed when the dialog opens, so its count is exactly what is resolved.
    @State private var shownConflicts: Set<String> = []

    var body: some View {
        let status = coordinator.status
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("トレーニング記録とルーティンの同期")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if status.phase == .syncing { ProgressView().controlSize(.small) }
            }
            Text(Self.summary(status))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let last = status.lastSyncedAt {
                Text("最終同期: \(last.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("今すぐ同期") { Task { await coordinator.syncNow() } }
                    .disabled(status.phase == .syncing)
                if status.pending.conflicts > 0 {
                    Button("競合を解決…") {
                        shownConflicts = coordinator.openConflicts()
                        confirmResolve = !shownConflicts.isEmpty
                    }
                    .disabled(status.phase == .syncing)
                }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
        }
        .confirmationDialog("競合している記録 \(shownConflicts.count)件", isPresented: $confirmResolve, titleVisibility: .visible) {
            Button("この端末の記録を残す（サーバーを上書き）", role: .destructive) {
                coordinator.resolveAllConflicts(.useLocal, shown: shownConflicts)
            }
            Button("サーバーの記録を使う（この端末を上書き）", role: .destructive) {
                coordinator.resolveAllConflicts(.useServer, shown: shownConflicts)
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("\(shownConflicts.count)件すべてに同じ選択を適用します。選ばなかった側の内容は失われます。サーバーで削除された記録は、この端末の記録を残せず、競合のまま残ります。")
        }
    }

    static func summary(_ status: WorkoutSyncCoordinator.Status) -> String {
        var parts: [String] = []
        switch status.phase {
        case .disabled: return "同期はオフです"
        case .signedOut: return "サインインすると同期します"
        case .syncing: parts.append("同期中")
        case .idle:
            if status.isFullySynced {
                guard status.pending.ownerUndetermined > 0 else { return "すべて同期済み" }
                parts.append("すべて同期済み")
            } else if status.routinesUnsupported {
                parts.append("トレーニング記録は同期済み。ルーティンはサーバーが未対応のため同期していません")
            }
        case let .failed(failure):
            switch failure {
            case .offline: parts.append("同期できませんでした（通信）。あとで再試行します")
            case .rateLimited: parts.append("リクエストが集中しています。しばらくしてから自動で再試行します")
            case .unauthorized: parts.append("サインインし直してください")
            case .serverNotSupported: parts.append("サーバーが未対応のため同期していません")
            case .rejected: parts.append("サーバーが記録を受け付けませんでした")
            case .journalUnreadable: parts.append("同期情報を読み込めないため停止しています")
            case .saveFailed: parts.append("同期結果を保存できませんでした")
            }
        }
        let p = status.pending
        if p.unsynced > 0 { parts.append("未同期 \(p.unsynced)件") }
        if p.conflicts > 0 { parts.append("競合 \(p.conflicts)件") }
        if p.unresolved + p.unsendable + p.missingLocally > 0 {
            parts.append("未解決 \(p.unresolved + p.unsendable + p.missingLocally)件")
        }
        if p.waitingForWorkout > 0 { parts.append("トレーニング終了後に反映 \(p.waitingForWorkout)件") }
        if p.ownerUndetermined > 0 { parts.append("所有者が未確定のルーティン \(p.ownerUndetermined)件は同期しません") }
        if status.phase == .idle && parts.isEmpty { parts.append("同期待ち") }
        return parts.joined(separator: " · ")
    }
}
