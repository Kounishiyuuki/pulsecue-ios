//
//  WorkoutSyncStatusView.swift
//  Pulse Cue
//
//  Workout sync in the account section: the person's on/off switch for the
//  signed-in account, what sync is doing, and — only when something needs
//  them — the screens to settle a conflict or a routine with no owner.
//  It never says 同期済み unless the last pass completed and nothing is
//  pending, in conflict or unresolved. No cursor, revision or id is shown.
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

/// Shown only while an account is signed in, and follows sign-in, sign-out
/// and switching accounts as they happen.
struct WorkoutSyncAccountRow: View {
    @ObservedObject var coordinator: WorkoutSyncCoordinator

    var body: some View {
        if coordinator.isOffered, let account = coordinator.accountInScope {
            Divider().opacity(0.4)
            // A new view per account, so nothing one account chose is shown
            // while another is signed in.
            WorkoutSyncStatusView(coordinator: coordinator).id(account)
        }
    }
}

struct WorkoutSyncStatusView: View {
    @ObservedObject var coordinator: WorkoutSyncCoordinator
    /// The person's choice for the account in scope. Mirrored here because
    /// UserDefaults is not observable; refreshed whenever the status moves
    /// (which it does on every sign-in, sign-out and account switch).
    @State private var turnedOn = false
    @State private var confirmTurnOn = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var turnedOnBinding: Binding<Bool> {
        Binding(
            get: { turnedOn },
            set: { on in
                // Turning on is asked once more: it is the moment records
                // start leaving this device. Turning off is not: it only
                // stops, and deletes nothing.
                if on { confirmTurnOn = true } else { coordinator.setTurnedOn(false); turnedOn = false }
            }
        )
    }

    var body: some View {
        let status = coordinator.status
        VStack(alignment: .leading, spacing: 10) {
            if dynamicTypeSize.isAccessibilitySize {
                // A Toggle's label shares the row with the switch and was
                // squeezed to a narrow column at accessibility sizes (#318).
                // There the text takes the full width and the switch sits
                // below it — still the system switch, named 「クラウド同期」.
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("クラウド同期")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityHidden(true) // the switch below says it
                        Text("トレーニング記録とルーティンをこのアカウントに保存し、ほかの端末と同期します。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Toggle("クラウド同期", isOn: turnedOnBinding)
                        .labelsHidden()
                        .accessibilityIdentifier("settings.workoutSync.toggle")
                }
            } else {
                Toggle(isOn: turnedOnBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("クラウド同期")
                            .font(.subheadline.weight(.semibold))
                        Text("トレーニング記録とルーティンをこのアカウントに保存し、ほかの端末と同期します。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityIdentifier("settings.workoutSync.toggle")
            }

            if turnedOn || status.phase != .disabled {
                details(status)
            } else {
                Text("オフのあいだも、記録はこの端末に保存されます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { turnedOn = coordinator.isTurnedOnForCurrentAccount }
        .onReceive(coordinator.$status) { _ in turnedOn = coordinator.isTurnedOnForCurrentAccount }
        .alert("クラウド同期をオンにしますか？", isPresented: $confirmTurnOn) {
            Button("オンにする") {
                coordinator.setTurnedOn(true)
                turnedOn = coordinator.isTurnedOnForCurrentAccount
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("このアカウントのトレーニング記録（種目・回数・重量・時間）とルーティンをクラウドに保存し、ほかの端末と同期します。体重・食事・睡眠、ジムとマシン、設定は同期せず、この端末だけに保存します。あとでオフにしても、この端末の記録は消えません。")
        }
    }

    @ViewBuilder
    private func details(_ status: WorkoutSyncCoordinator.Status) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: Self.symbol(status))
                .foregroundStyle(Self.tint(status))
                .accessibilityHidden(true)
            Text(Self.summary(status))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if status.phase == .syncing { ProgressView().controlSize(.small) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.workoutSync.status")
        if let last = status.lastSyncedAt {
            Text("最終同期: \(last.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Button("今すぐ同期") { Task { await coordinator.syncNow() } }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .disabled(status.phase == .syncing || status.phase == .disabled)
            .accessibilityIdentifier("settings.workoutSync.syncNow")
        if status.pending.conflicts > 0 {
            reviewLink("競合している記録 \(status.pending.conflicts)件", detail: "どちらの内容を残すか選んでください") {
                SyncConflictListView(coordinator: coordinator)
            }
            .accessibilityIdentifier("settings.workoutSync.conflicts")
        }
        if status.pending.ownerUndetermined > 0 {
            reviewLink("所有者が未確定のルーティン \(status.pending.ownerUndetermined)件", detail: "確認するまで同期しません") {
                UndeterminedRoutinesView(coordinator: coordinator)
            }
            .accessibilityIdentifier("settings.workoutSync.undetermined")
        }
    }

    private func reviewLink<Destination: View>(_ title: String, detail: String, @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination()) {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    static func symbol(_ status: WorkoutSyncCoordinator.Status) -> String {
        switch status.phase {
        case .disabled, .signedOut: "icloud.slash"
        case .syncing: "arrow.triangle.2.circlepath"
        case .idle: status.isFullySynced && status.pending.conflicts == 0 ? "checkmark.icloud" : "icloud"
        case .failed(.serverPaused): "pause.circle"
        case .failed: "exclamationmark.icloud"
        }
    }

    static func tint(_ status: WorkoutSyncCoordinator.Status) -> Color {
        switch status.phase {
        case .idle where status.isFullySynced: .green
        case .failed(.serverPaused): .secondary
        case .failed: .orange
        default: .secondary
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
            case .serverPaused: parts.append("クラウド同期は一時停止中です。記録はこの端末に保存され、再開後に同期します")
            case .rejected: parts.append("サーバーが記録を受け付けませんでした")
            case .journalUnreadable: parts.append("同期情報を読み込めないため停止しています")
            case .saveFailed: parts.append("同期結果を保存できませんでした")
            }
        }
        let p = status.pending
        if p.unsynced > 0 { parts.append("未同期の変更 \(p.unsynced)件") }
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

// MARK: - Conflicts, one record at a time

/// Lists the open conflicts. Opening it, or a row, decides nothing.
struct SyncConflictListView: View {
    @ObservedObject var coordinator: WorkoutSyncCoordinator
    @State private var items: [SyncConflictItem] = []

    var body: some View {
        List {
            if items.isEmpty {
                Text("競合している記録はありません。")
                    .foregroundStyle(.secondary)
            } else {
                Section {
                    ForEach(items) { item in
                        NavigationLink {
                            SyncConflictDetailView(coordinator: coordinator, item: item)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).font(.subheadline.weight(.semibold))
                                Text([Self.kindLabel(item.kind), item.subtitle].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("この端末とクラウドで内容が異なる記録です。選ぶまでは、どちらも変更されず同期もされません。")
                }
            }
        }
        .navigationTitle("競合している記録")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { items = coordinator.conflictItems() }
        .onReceive(coordinator.$status) { _ in items = coordinator.conflictItems() }
    }

    static func kindLabel(_ kind: SyncConflictItem.Kind) -> String {
        switch kind {
        case .workout: "トレーニング"
        case .set: "セット"
        case .routine: "ルーティン"
        }
    }
}

struct SyncConflictDetailView: View {
    @ObservedObject var coordinator: WorkoutSyncCoordinator
    let item: SyncConflictItem
    @Environment(\.dismiss) private var dismiss
    @State private var pending: WorkoutSyncEngine.Resolution?
    @State private var message: String?
    @State private var openedFor: UUID?

    var body: some View {
        List {
            Section {
                fields(item.local, empty: "この端末にはありません")
            } header: {
                Text("この端末")
            }
            Section {
                if item.serverDeleted {
                    Text("クラウドでは削除されています").foregroundStyle(.secondary)
                } else {
                    fields(item.server, empty: "クラウドにはありません")
                }
            } header: {
                Text("クラウド")
            } footer: {
                Text("\(item.detectedAt.formatted(date: .abbreviated, time: .shortened)) に検出")
            }
            Section {
                if item.canKeepLocal {
                    choice("この端末の内容を残す", detail: "クラウドの内容をこの端末の内容で置き換えます。", resolution: .useLocal)
                }
                if item.canUseServer {
                    choice(item.serverDeleted ? "クラウドの削除に合わせる" : "クラウドの内容を使う",
                           detail: item.serverDeleted ? "この端末からも削除されます。" : "この端末の内容をクラウドの内容で置き換えます。",
                           resolution: .useServer)
                }
            } footer: {
                if item.serverDeleted {
                    Text("クラウドで削除された記録は、この端末から元に戻せません。")
                }
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        // Shown for the account it was opened under, and for no other.
        .onAppear { openedFor = coordinator.accountInScope }
        .onReceive(coordinator.$accountInScope) { account in
            if let openedFor, account != openedFor { dismiss() }
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible) {
            if let resolution = pending {
                Button(resolution == .useLocal ? "この端末の内容を残す" : (item.serverDeleted ? "削除する" : "クラウドの内容を使う"),
                       role: .destructive) { apply(resolution) }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("選ばなかった側の内容は失われます。")
        }
        .alert("解決できませんでした", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private var confirmTitle: String {
        pending == .useLocal ? "この端末の内容を残しますか？" : (item.serverDeleted ? "この端末からも削除しますか？" : "クラウドの内容を使いますか？")
    }

    @ViewBuilder
    private func fields(_ rows: [SyncReviewField]?, empty: String) -> some View {
        if let rows {
            ForEach(rows) { row in
                LabeledContent(row.label, value: row.value)
            }
        } else {
            Text(empty).foregroundStyle(.secondary)
        }
    }

    private func choice(_ title: String, detail: String, resolution: WorkoutSyncEngine.Resolution) -> some View {
        Button { pending = resolution } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(coordinator.status.phase == .syncing)
    }

    private func apply(_ resolution: WorkoutSyncEngine.Resolution) {
        switch coordinator.resolveConflict(item.id, resolution, shownFor: item.accountID) {
        case .resolved: dismiss()
        case .busy: message = "同期中です。終わってからもう一度お試しください。"
        case .refused: message = "この記録はすでに変更されたか、この選択では解決できません。一覧に戻って確認してください。"
        }
    }
}

// MARK: - Routines with no determined owner

struct UndeterminedRoutinesView: View {
    @ObservedObject var coordinator: WorkoutSyncCoordinator
    @State private var items: [UndeterminedRoutineItem] = []
    @State private var claiming: UndeterminedRoutineItem?
    @State private var failed = false

    var body: some View {
        List {
            Section {
                Text("以前この端末で、複数のアカウントやゲストが使った可能性のあるルーティンです。どのアカウントのものか決まるまで、同期しません。このアカウントのものにすると、次の同期でクラウドに保存されます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if items.isEmpty {
                Text("所有者が未確定のルーティンはありません。").foregroundStyle(.secondary)
            } else {
                Section {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.name.isEmpty ? "名称未設定" : item.name).font(.subheadline.weight(.semibold))
                            Text([
                                "\(item.stepCount)種目",
                                item.lastUsed.map { "最終使用 \($0.formatted(date: .abbreviated, time: .omitted))" },
                            ].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Button("このアカウントのルーティンにする") { claiming = item }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                                .disabled(coordinator.status.phase == .syncing)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("所有者が未確定のルーティン")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { items = coordinator.undeterminedRoutines() }
        .onReceive(coordinator.$status) { _ in items = coordinator.undeterminedRoutines() }
        .confirmationDialog("「\(claiming?.name ?? "")」をこのアカウントのルーティンにしますか？",
                            isPresented: Binding(get: { claiming != nil }, set: { if !$0 { claiming = nil } }),
                            titleVisibility: .visible) {
            if let item = claiming {
                Button("このアカウントのルーティンにする") {
                    failed = !coordinator.claimRoutine(item.id)
                    items = coordinator.undeterminedRoutines()
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("このアカウントのクラウドに保存され、ほかの端末にも表示されます。ルーティンの内容と、これまでのトレーニング履歴は変わりません。")
        }
        .alert("変更できませんでした", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("同期中か、このルーティンはすでに変更されています。しばらくしてからもう一度お試しください。")
        }
    }
}
