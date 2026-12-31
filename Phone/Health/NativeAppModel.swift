import Foundation
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

@MainActor
final class NativeAppModel: ObservableObject {
    static let shared = NativeAppModel()
    @Published private(set) var archive = PhoneArchive.empty
    private let reader = PhoneArchiveReader()
    let recent = RecentPages()
    var state: ArchiveState { archive.state }
    @Published var busy = false
    @Published var activity = ""
    @Published var notice: String?
    @Published var error: String?
    @Published var hasKey = false
    @Published var cloudConsent = UserDefaults.standard.bool(forKey: "vita.cloudConsent.v1")
    @Published var autoClassify = UserDefaults.standard.bool(forKey: "vita.autoClassify")
    let store: ArchiveStore
    let planning = PlanningImporter()
    private let client = DeepSeekClient()
    private var foregroundRunning = false
    private var planningRefreshPending = false
    init(store: ArchiveStore = .shared) {
        self.store = store
        hasKey = (try? DeepSeekKeychain.read()) != nil
        Task { await reload(); try? await store.clearExports() }
    }

    var sortedRecords: [ArchiveRecord] { archive.index.sorted }
    var pending: [ArchiveRecord] { archive.index.pending }

    func reload() async {
        do {
            guard let next = try await reader.read(store, after: archive.generation),
                  next.generation > archive.generation else { return }
            if archive.index.version != next.index.version { recent.invalidate() }
            archive = next
        } catch { self.error = message(error) }
    }

    func record(_ id: UUID) -> ArchiveRecord? { archive.index.record(id) }
    func configure(key: String?) {
        do {
            if let key { try DeepSeekKeychain.save(key) }
            hasKey = (try? DeepSeekKeychain.read()) != nil
            UserDefaults.standard.set(cloudConsent, forKey: "vita.cloudConsent.v1")
            UserDefaults.standard.set(autoClassify && cloudConsent, forKey: "vita.autoClassify")
            if !cloudConsent { autoClassify = false }
            notice = "连接设置已保存"
        } catch { self.error = message(error) }
    }
    func forgetKey() {
        cloudConsent = false; autoClassify = false
        configure(key: "")
    }
    func importPhotos(_ items: [PhotosPickerItem]) async {
        await run("正在保存与整理照片") {
            let batch = UUID()
            var count = 0
            for item in items {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw ArchiveError.unsupportedFile }
                try await self.importData(data, channel: .photo, batch: batch)
                count += 1
            }
            self.notice = "已处理 \(count) 张照片，相同原件不会重复归档"
        }
    }

    func importFiles(_ urls: [URL]) async {
        await run("正在保存文件") {
            let batch = UUID()
            for url in urls {
                let data = try await PhoneFiles.read(url, limit: 32 * 1_024 * 1_024)
                try await self.importData(data, channel: .file, batch: batch)
            }
            self.notice = "资料已保存，重复原件已合并"
        }
    }

    func importCamera(_ data: Data) async {
        await run("正在保存照片") { try await self.importData(data, channel: .camera, batch: UUID()) }
    }

    private func importData(_ data: Data, channel: ArchiveChannel, batch: UUID) async throws {
        let mime = try DocumentProcessor.mimeType(data: data)
        let record = try await store.importMaterial(data: data, mime: mime, channel: channel, batchID: batch)
        if record.classification != nil || record.verified { return }
        do {
            let prepared = try await DocumentProcessor.prepare(data: data, mime: mime)
            try await store.setOCR(id: record.id, text: prepared.text)
            if cloudConsent && autoClassify && hasKey {
                try await classifyPrepared(id: record.id, document: prepared)
            }
        } catch {
            // An OCR/network failure must never undo saving the original or lose the rest of an intake batch.
            self.error = "原件已保存，整理尚未完成：" + message(error)
        }
    }

    func classify(_ id: UUID) async {
        await run("正在用文字与图片联合整理") {
            guard let record = self.record(id), let blob = record.originalBlob, let mime = record.mimeType else { throw ArchiveError.missingRecord }
            guard self.cloudConsent else { throw ArchiveError.consentRequired }
            let data = try await self.store.blob(blob)
            let prepared = try await DocumentProcessor.prepare(data: data, mime: mime)
            try await self.store.setOCR(id: id, text: prepared.text)
            try await self.classifyPrepared(id: id, document: prepared)
            self.notice = "分类已归档，可核对识别内容"
        }
    }

    private func classifyPrepared(id: UUID, document: PreparedDocument) async throws {
        let snapshot = try await store.snapshot()
        guard let record = snapshot.records.first(where: { $0.id == id }) else { throw ArchiveError.missingRecord }
        let result = try await client.classify(document: document, consent: cloudConsent, key: DeepSeekKeychain.read())
        guard cloudConsent else { throw ArchiveError.consentRequired }
        try await store.classify(id: id, result: result, expectedUpdate: record.updatedAt)
    }

    func syncHealth(requestPermission: Bool = false) async {
        await run("正在归档 Apple 健康数据") {
            let settings = BridgeSettings.shared
            if requestPermission {
                try await HealthKitClient.shared.requestAuthorization(for: settings.selectedMetrics)
                settings.permissionRequested = true
                await HealthKitClient.shared.enableBackgroundDelivery(for: settings.selectedMetrics)
                BackgroundHealthMonitor.shared.restart()
            }
            try await NativeHealthImporter.shared.sync(store: self.store)
            self.notice = "已核对健康数据。没有读到的项目保持未知。"
        }
    }

    func syncPlanning(silent: Bool = false, force: Bool = false) async {
        if silent && !force && planning.selectedCalendars.isEmpty && planning.selectedLists.isEmpty
            && !(cloudConsent && hasKey) {
            planning.refresh()
            return
        }
        await run("正在筛选健康相关日程与待办") {
            try await self.planning.sync(store: self.store)
            // Publish pending records as hidden immediately, before a potentially slow model request.
            await self.reload()
            if self.cloudConsent && self.hasKey {
                try await PlanningRelevanceFilter.refresh(store: self.store, force: force,
                    canAnalyze: { self.cloudConsent && self.hasKey },
                    progress: { done, total in self.activity = "正在筛选健康相关事项（\(done)/\(total)）" },
                    classify: { inputs in
                        try await self.client.filterPlanning(inputs, consent: self.cloudConsent, key: DeepSeekKeychain.read())
                    })
            }
            if !silent {
                self.notice = self.cloudConsent && self.hasKey
                    ? "已筛选日历与待办，仅显示作息、饮食和健康管理相关内容"
                    : "已保留来源记录。开启云端分析后会筛选健康相关事项，未筛选的内容暂不显示。"
            }
        }
    }

    func planningSourcesChanged() async {
        if busy { planningRefreshPending = true; return }
        await syncPlanning(silent: true)
    }

    func becameActive() async {
        // Permission changes must reach the connection page even during an ongoing sync.
        planning.refresh()
        guard !foregroundRunning else { return }
        foregroundRunning = true
        defer {
            foregroundRunning = false
        }
        await reload()
        await consumeSharedInbox()
        guard !busy else { return }
        if BridgeSettings.shared.permissionRequested,
           Date().timeIntervalSince(state.syncDates[ArchiveChannel.health.rawValue] ?? .distantPast) > 300 {
            do { try await NativeHealthImporter.shared.sync(store: store) }
            catch { self.error = message(error) }
        }
        await syncPlanning(silent: true)
        await reload()
    }

    func consumeSharedInbox() async {
        guard !busy, let directory = SharedIntake.directory else { return }
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "vitashare" }
            guard !files.isEmpty else { return }
            await run("正在接收系统分享资料") {
                for file in files {
                    let data = try await PhoneFiles.read(file, limit: 32 * 1_024 * 1_024)
                    try await self.importData(data, channel: .share, batch: UUID())
                    try FileManager.default.removeItem(at: file)
                }
                self.notice = "系统分享的资料已归档"
            }
        } catch { self.error = message(error) }
    }

    func run(_ title: String, operation: () async throws -> Void) async {
        guard !busy else { return }
        busy = true; activity = title
        defer {
            busy = false; activity = ""
            if planningRefreshPending {
                planningRefreshPending = false
                Task { await self.syncPlanning(silent: true) }
            }
        }
        do { try await operation() }
        catch { self.error = message(error) }
        await reload()
    }

    private func message(_ error: Error) -> String {
        if let known = error as? ArchiveError { return known.localizedDescription }
        if let known = error as? BridgeSyncError { return known.localizedDescription }
        if error is URLError { return "网络请求未完成，请检查连接后重试。" }
        return "本次操作未完成，已保留原有资料，请重试。"
    }
}
