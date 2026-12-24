//
//  DataManagementView.swift
//  Pulse Cue
//
//  マイページ → データの管理: spreadsheet export, backup and restore. Works
//  offline; files go through the system's share sheet and file pickers, and
//  nothing is sent to PulseCue's server.
//

import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct DataManagementView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var dataScope: WorkoutDataScopeResolver

    @State private var shareItems: ShareItems?
    @State private var backupDocument: BackupFileDocument?
    @State private var backupFileName = ""
    @State private var isPickingBackup = false
    @State private var plan: LocalBackupRestorePlan?
    @State private var message: Message?
    @State private var isWorking = false

    struct ShareItems: Identifiable {
        let id = UUID()
        let urls: [URL]
    }

    struct Message: Identifiable {
        let id = UUID()
        let title: String
        let body: String
    }

    private var scopeReady: Bool { dataScope.scope != .undetermined }

    var body: some View {
        ZStack {
            PulseAtmosphericBackground().ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    section("書き出し", icon: "tablecells") {
                        actionRow(
                            title: "CSV を書き出す",
                            detail: "トレーニング（セットごと）、食事、体重と睡眠の3つのファイル。Numbers や Excel で開けます。",
                            icon: "square.and.arrow.up",
                            action: exportCSV
                        )
                    }
                    section("バックアップ", icon: "externaldrive") {
                        actionRow(
                            title: "バックアップを作成",
                            detail: "機種変更や再インストールのあとに復元できるファイルを作ります。",
                            icon: "doc.badge.plus",
                            action: createBackup
                        )
                        actionRow(
                            title: "バックアップから復元",
                            detail: "復元前に内容を確認できます。今ある記録は上書きも削除もしません。",
                            icon: "clock.arrow.circlepath",
                            action: { isPickingBackup = true }
                        )
                        if let latest = LocalBackupSafetyCopies.latest(for: dataScope.scope) {
                            actionRow(
                                title: "復元前の自動コピーを書き出す",
                                detail: "直前の復元の前に、この端末の記録を自動で保存したものです。",
                                icon: "lifepreserver",
                                action: { shareItems = ShareItems(urls: [latest]) }
                            )
                        }
                    }
                    contentsCard
                    privacyCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            if isWorking {
                ProgressView().controlSize(.large)
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .navigationTitle("データの管理")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(isWorking)
        .sheet(item: $shareItems, onDismiss: TrainingCSVExport.removeTemporary) { items in
            ActivityShareSheet(items: items.urls).ignoresSafeArea()
        }
        .fileExporter(
            isPresented: Binding(get: { backupDocument != nil }, set: { if !$0 { backupDocument = nil } }),
            document: backupDocument,
            contentType: .json,
            defaultFilename: backupFileName
        ) { result in
            if case let .failure(error) = result {
                message = Message(title: "保存できませんでした", body: error.localizedDescription)
            } else {
                message = Message(title: "バックアップを保存しました", body: "このファイルは、PulseCue の「バックアップから復元」で読み込めます。")
            }
        }
        .fileImporter(isPresented: $isPickingBackup, allowedContentTypes: [.json]) { result in
            switch result {
            case let .success(url): readBackup(url)
            case let .failure(error): message = Message(title: "ファイルを開けませんでした", body: error.localizedDescription)
            }
        }
        .sheet(item: Binding(get: { plan.map(PlanItem.init) }, set: { if $0 == nil { plan = nil } })) { item in
            NavigationStack {
                RestorePreviewView(plan: item.plan, onCancel: { plan = nil }, onRestore: { restore(item.plan) })
            }
        }
        .alert(item: $message) { message in
            Alert(title: Text(message.title), message: Text(message.body), dismissButton: .default(Text("OK")))
        }
    }

    private struct PlanItem: Identifiable {
        let plan: LocalBackupRestorePlan
        var id: String { plan.envelope.payloadSHA256 }
    }

    // MARK: - Actions

    private func exportCSV() {
        guard scopeReady else { return showScopeNotReady() }
        do {
            let files = try TrainingCSVExport.files(context: modelContext, scope: dataScope.scope)
            shareItems = ShareItems(urls: try TrainingCSVExport.writeTemporary(files))
        } catch {
            message = Message(title: "書き出せませんでした", body: error.localizedDescription)
        }
    }

    private func createBackup() {
        guard scopeReady else { return showScopeNotReady() }
        do {
            let data = try LocalBackupExporter.data(context: modelContext, scope: dataScope.scope)
            backupFileName = LocalBackupExporter.fileName()
            backupDocument = BackupFileDocument(data: data)
        } catch {
            message = Message(title: "バックアップを作成できませんでした", body: error.localizedDescription)
        }
    }

    /// Reading and checking the file happen off the main thread; only the
    /// comparison with the store, which needs the model context, runs here.
    private func readBackup(_ url: URL) {
        guard scopeReady else { return showScopeNotReady() }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let envelope = try await Task.detached(priority: .userInitiated) {
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    // Far beyond any real history; refuses a wrong pick before reading it.
                    guard size < 200 * 1_024 * 1_024 else { throw LocalBackupError.notABackup }
                    return try LocalBackupCodec.decode(try Data(contentsOf: url))
                }.value
                plan = try LocalBackupRestore.plan(envelope, context: modelContext, scope: dataScope.scope)
            } catch {
                message = Message(title: "復元できないファイルです", body: error.localizedDescription)
            }
        }
    }

    private func restore(_ plan: LocalBackupRestorePlan) {
        self.plan = nil
        isWorking = true
        Task {
            // Lets the progress indicator draw before the save runs.
            await Task.yield()
            defer { isWorking = false }
            performRestore(plan)
        }
    }

    private func performRestore(_ plan: LocalBackupRestorePlan) {
        do {
            let result = try LocalBackupRestore.apply(plan.envelope, expecting: plan.target,
                                                      container: modelContext.container, scope: dataScope.scope)
            let added = LocalBackupRestorePlan.Category.allCases.compactMap { category -> String? in
                guard let count = result.counts[category], count > 0 else { return nil }
                return "\(category.title) \(count)件"
            }
            var body = added.isEmpty ? "追加する記録はありませんでした。" : "追加しました: " + added.joined(separator: "、")
            if !result.settingsApplied.isEmpty { body += "\n設定: " + result.settingsApplied.joined(separator: "、") }
            body += "\n復元前の記録は、この画面の「復元前の自動コピーを書き出す」から取り出せます。"
            message = Message(title: "復元しました", body: body)
        } catch {
            message = Message(title: "復元できませんでした", body: error.localizedDescription)
        }
    }

    private func showScopeNotReady() {
        message = Message(title: "少し待ってからお試しください", body: LocalBackupError.scopeUndetermined.errorDescription ?? "")
    }

    // MARK: - Layout

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            PulseSectionHeader(title, icon: icon)
            content()
        }
    }

    private func actionRow(title: String, detail: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .pulseGlass(level: .functional, padding: 0)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }

    private var contentsCard: some View {
        infoCard(title: "バックアップに含まれるもの", icon: "checklist") {
            Text("トレーニング履歴（セット・重量・回数・メモ）、ルーティン、週間プラン、ジムとマシン（自作マシンを含む）、食事、体重・睡眠などの記録、プロフィール、よく食べる食事、目標、外観・サウンド・プレート計算機の設定。")
            Text("含まれないもの: サインイン情報、クラウド同期の状態、実行中のワークアウト。バックアップは今サインインしている人（またはゲスト）の記録だけを含みます。")
        }
    }

    private var privacyCard: some View {
        infoCard(title: "保存と共有について", icon: "lock") {
            Text("ファイルには体重や食事などの個人的な記録が含まれ、暗号化されていません。保存先は自分だけが使う場所（「ファイル」App の iCloud Drive や この iPhone 内など）を選び、他の人に送らないでください。")
            Text("復元は記録を追加するだけで、今ある記録を上書き・削除しません。別のアカウントで作成したバックアップは復元できません。")
        }
    }

    private func infoCard<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold))
            VStack(alignment: .leading, spacing: 6) { content() }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .pulseCard()
    }
}

// MARK: - Restore preview

struct RestorePreviewView: View {
    let plan: LocalBackupRestorePlan
    let onCancel: () -> Void
    let onRestore: () -> Void

    @State private var confirmsAdoption = false

    private var envelope: BackupEnvelope { plan.envelope }

    var body: some View {
        List {
            Section("バックアップ") {
                LabeledContent("作成日時", value: envelope.createdAt.formatted(Date.FormatStyle(locale: Locale(identifier: "ja_JP")).year().month().day().hour().minute()))
                LabeledContent("アプリ", value: envelope.appVersion)
                LabeledContent("作成者", value: envelope.owner == .guest ? "ゲスト" : "アカウント")
            }
            ownerSection
            if plan.ownerCheck != .mismatch {
                Section {
                    ForEach(LocalBackupRestorePlan.Category.allCases) { category in
                        if let counts = plan.counts[category], counts.total > 0 {
                            countRow(category.title, counts)
                        }
                    }
                    if !plan.settingsToApply.isEmpty {
                        LabeledContent("設定（未設定のものだけ）", value: plan.settingsToApply.joined(separator: "、"))
                    }
                    if let days = plan.insert.planDayMemory, !days.isEmpty {
                        LabeledContent("週間プランの達成記録に使う過去のDay", value: "\(days.reduce(0) { $0 + $1.routineIds.count })件")
                    }
                } header: {
                    Text("復元する内容")
                } footer: {
                    Text("この端末に既にある記録と「内容が異なる」記録は追加せず、この端末の記録をそのまま残します。「削除済み」は、バックアップのあとにこのアカウントで削除した記録で、元に戻しません。")
                }
                Section {
                    Text("復元の前に、今の記録を端末内に自動で保存します。復元は一度にまとめて行い、途中で失敗した場合は何も変更しません。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("復元の確認")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("キャンセル", action: onCancel) }
            ToolbarItem(placement: .confirmationAction) {
                Button("復元", action: onRestore)
                    .disabled(!plan.canRestore || (plan.ownerCheck == .guestIntoAccount && !confirmsAdoption))
            }
        }
    }

    @ViewBuilder
    private var ownerSection: some View {
        switch plan.ownerCheck {
        case .sameOwner:
            EmptyView()
        case .guestIntoAccount:
            Section {
                Toggle("サインイン中のアカウントの記録として取り込む", isOn: $confirmsAdoption)
            } footer: {
                Text("ゲストで作成したバックアップです。取り込んだ記録はこのアカウントのものになり、今後クラウド同期をオンにすると、このアカウントに保存されます。")
            }
        case .mismatch:
            Section {
                Label("このバックアップは復元できません", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(envelope.owner == .guest
                     ? "ゲストで作成したバックアップです。サインアウトしてから復元してください。"
                     : "別のアカウント（またはサインインしていない状態）で作成したバックアップです。作成したアカウントでサインインしてから復元してください。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func countRow(_ title: String, _ counts: LocalBackupRestorePlan.Counts) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(countText(counts)).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func countText(_ counts: LocalBackupRestorePlan.Counts) -> String {
        var parts = ["追加 \(counts.added)件"]
        if counts.identical > 0 { parts.append("既にあり \(counts.identical)件") }
        if counts.conflicting > 0 { parts.append("内容が異なる \(counts.conflicting)件") }
        if counts.deleted > 0 { parts.append("削除済み \(counts.deleted)件") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Files

struct BackupFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw LocalBackupError.notABackup }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
