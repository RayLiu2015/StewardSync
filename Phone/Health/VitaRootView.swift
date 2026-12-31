import SwiftUI
import PhotosUI
import PDFKit
import UniformTypeIdentifiers
import EventKit

struct VitaRootView: View {
    @State private var tabs = PhoneNavigation()
    @EnvironmentObject private var model: NativeAppModel
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        TabView(selection: $tabs.selection) {
            PhoneHome().tabItem { Label("栖集", systemImage: "tray.and.arrow.down") }.tag(4)
            HealthHome(navigation: tabs).tabItem { Label("健康", systemImage: "heart") }.tag(0)
            ArchiveListView().tabItem { Label("档案", systemImage: "tray.full") }.tag(2)
            ConnectionsView(planning: model.planning).tabItem { Label("连接", systemImage: "slider.horizontal.3") }.tag(3)
        }
        .tint(VitaStyle.green)
        .overlay(alignment: .top) {
            if model.busy {
                HStack { ProgressView(); Text(model.activity).font(.footnote) }
                    .padding(12).background(.regularMaterial, in: Capsule()).padding(.top, 8)
                    .accessibilityIdentifier("archive-progress")
            }
        }
        .alert("本次操作提示", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("知道了", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .onReceive(NotificationCenter.default.publisher(for: .vitaArchiveChanged)) { _ in Task { await model.reload() } }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
            Task { await model.planningSourcesChanged() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { Task { await model.becameActive() } }
        }
    }
}

struct RecordRow: View {
    let record: ArchiveRecord
    var card = true
    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: record.category.symbol).font(.title3).foregroundStyle(VitaStyle.green)
                .frame(width: 39, height: 42).background(VitaStyle.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 5) {
                Text(record.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(2)
                Text("\(record.category.title) · \(record.channel.title)").font(.caption).foregroundStyle(.secondary)
                Text(record.displayDate).font(.caption2).foregroundStyle(.secondary)
                if record.sourceDeleted { Text("来源已删除").font(.caption2).foregroundStyle(.orange) }
            }
            Spacer(minLength: 0)
            if !record.verified && !record.isPlan { Image(systemName: "circle.dotted").foregroundStyle(.secondary).accessibilityLabel("待核对") }
        }
        .padding(card ? 16 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(card ? Pine.paper : .clear, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct RecordDetailView: View {
    @EnvironmentObject private var model: NativeAppModel
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    @State private var edit = false
    @State private var original = false
    @State private var delete = false
    @State private var exportURL: URL?
    var body: some View {
        Group {
            if let record = model.record(id) {
                List {
                    Section {
                        Text(record.title).font(.title2.bold())
                        Text(record.evidenceStatus).foregroundStyle(record.verified ? VitaStyle.green : .secondary)
                        LabeledContent("分类", value: record.categories.map(\.title).joined(separator: "、"))
                        LabeledContent("资料时间", value: record.displayDate)
                        LabeledContent("来源", value: "\(record.channel.title) · \(record.sourceName)")
                        LabeledContent("归档时间", value: record.importedAt.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("最近更新", value: record.updatedAt.formatted(date: .abbreviated, time: .shortened))
                        if record.isPlan { Text("这里保存的是安排和勾选状态，不能据此推断实际服药、睡眠或运动。").font(.caption).foregroundStyle(.secondary) }
                    }
                    if let classification = record.classification {
                        Section("提取摘要") {
                            Text(classification.summary)
                            ForEach(classification.uncertainties, id: \.self) { text in Label(text, systemImage: "questionmark.circle").foregroundStyle(.secondary) }
                        }
                    }
                    if !record.facts.isEmpty {
                        Section("提取内容") {
                            ForEach(record.facts) { fact in
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack { Text(fact.name); Spacer(); Text(fact.value + " " + (fact.unit ?? "")).bold() }
                                    if let range = fact.referenceRange { Text("报告参考范围：\(range)").font(.caption).foregroundStyle(.secondary) }
                                    Text(fact.evidence).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    Section(record.channel.isConnected ? "来源记录" : "文字内容") {
                        Text(record.text.isEmpty ? "尚未提取文字；原件仍已保存。" : record.text).font(.subheadline).textSelection(.enabled)
                    }
                    Section {
                        if record.originalBlob != nil { Button("查看原件") { original = true }.accessibilityIdentifier("view-original") }
                        Button("核对或修改") { edit = true }.accessibilityIdentifier("edit-record")
                        if record.supportsAIExtraction && model.cloudConsent && model.hasKey {
                            Button(record.classification == nil ? "识别并分类" : "重新识别") { Task { await model.classify(id) } }
                                .disabled(model.busy)
                        }
                        Button("准备导出这条记录") {
                            Task { do { exportURL = try await model.store.exportRecord(id: id) } catch { model.error = "导出未完成" } }
                        }
                        if let exportURL { ShareLink("分享记录文件", item: exportURL) }
                    } footer: { Text("导出文件含私人资料，仅在你主动分享后交给所选应用。") }
                    if let group = record.groupID {
                        let related = model.sortedRecords.filter { $0.groupID == group && $0.id != id }
                        if !related.isEmpty {
                            Section("同一报告的其他资料") {
                                ForEach(related) { item in NavigationLink(item.title) { RecordDetailView(id: item.id) } }
                            }
                        }
                    }
                    if !record.revisions.isEmpty {
                        Section("更正与整理历史") {
                            ForEach(record.revisions.reversed()) { revision in
                                NavigationLink {
                                    List {
                                        Text(revision.reason).font(.headline)
                                        Text(revision.title)
                                        Text(revision.text).textSelection(.enabled)
                                        ForEach(revision.facts) { fact in LabeledContent(fact.name, value: fact.value + " " + (fact.unit ?? "")) }
                                    }.pineList().navigationTitle("历史版本")
                                } label: {
                                    VStack(alignment: .leading) { Text(revision.reason); Text(revision.at.formatted()).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                    if let occurrences = record.intakeOccurrences, occurrences.count > 1 {
                        Section("收件记录 · 相同原件已合并") {
                            ForEach(occurrences) { entry in LabeledContent(entry.channel.title, value: entry.at.formatted()) }
                        }
                    }
                    Section { Button("删除这份档案", role: .destructive) { delete = true } }
                }
                .pineList()
                .sheet(isPresented: $edit) { RecordEditor(record: record) }
                .sheet(isPresented: $original) { OriginalView(record: record) }
                .confirmationDialog("删除这份资料及关联的历史报告？", isPresented: $delete, titleVisibility: .visible) {
                    Button("删除档案", role: .destructive) {
                        Task { await model.run("正在删除") { try await model.store.remove(id: id) }; if model.record(id) == nil { dismiss() } }
                    }
                } message: { Text("不会删除系统健康、日历或提醒事项中的原记录。删除的系统记录也不会在下次同步时自动重新导入。") }
            } else { ContentUnavailableView("资料不可用", systemImage: "doc.questionmark") }
        }
        .navigationTitle("资料详情").navigationBarTitleDisplayMode(.inline)
    }
}

struct RecordEditor: View {
    @EnvironmentObject private var model: NativeAppModel
    @Environment(\.dismiss) private var dismiss
    let record: ArchiveRecord
    @State private var title: String
    @State private var category: ArchiveCategory
    @State private var day: String
    @State private var text: String
    @State private var facts: [ArchiveFact]
    @State private var verified: Bool
    init(record: ArchiveRecord) {
        self.record = record
        _title = State(initialValue: record.title); _category = State(initialValue: record.category)
        _day = State(initialValue: record.occurredOn ?? ""); _text = State(initialValue: record.text)
        _facts = State(initialValue: record.facts); _verified = State(initialValue: record.verified)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("资料信息") {
                    TextField("标题", text: $title)
                    Picker("类型", selection: $category) { ForEach(ArchiveCategory.allCases) { Text($0.title).tag($0) } }
                    TextField("资料日期 YYYY-MM-DD，不确定可留空", text: $day).keyboardType(.numbersAndPunctuation)
                }
                Section("内容") { TextEditor(text: $text).frame(minHeight: 150) }
                Section("逐项核对数值与单位") {
                    ForEach(facts.indices, id: \.self) { index in
                        VStack(alignment: .leading) {
                            TextField("项目", text: $facts[index].name)
                            TextField("数值或内容", text: $facts[index].value)
                            TextField("单位", text: Binding(get: { facts[index].unit ?? "" }, set: { facts[index].unit = $0.isEmpty ? nil : $0 }))
                            TextField("报告参考范围", text: Binding(get: { facts[index].referenceRange ?? "" }, set: { facts[index].referenceRange = $0.isEmpty ? nil : $0 }))
                        }
                    }.onDelete { facts.remove(atOffsets: $0) }
                }
                Section {
                    if record.evidenceRole == .historicalAdvice {
                        Text("历史报告仅作存档，不代表个人事实或实际执行情况。")
                    } else {
                        Toggle("已对照原件核对关键内容", isOn: $verified)
                    }
                } footer: { Text("请对照原件核对录入内容。勾选仅表示录入准确。") }
            }
            .pineList().navigationTitle("核对资料").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task {
                            do {
                                try await model.store.edit(id: record.id, title: title, category: category, day: day.isEmpty ? nil : day,
                                                           text: text, facts: facts, verified: verified)
                                await model.reload(); dismiss()
                            } catch { model.error = error.localizedDescription }
                        }
                    }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!day.isEmpty && !ArchiveDate.isValidDay(day)))
                }
            }
        }
    }
}

struct NoteEditor: View {
    @EnvironmentObject private var model: NativeAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var text = ""
    @State private var category = ArchiveCategory.symptom
    @State private var dateKnown = false
    @State private var date = Date()
    var body: some View {
        NavigationStack {
            Form {
                TextField("给这条记录起个名字", text: $title).accessibilityIdentifier("note-title")
                Picker("类型", selection: $category) { ForEach(ArchiveCategory.allCases) { Text($0.title).tag($0) } }
                Section("实际情况") {
                    TextEditor(text: $text).frame(minHeight: 160).accessibilityIdentifier("note-text")
                }
                Section {
                    Toggle("知道发生时间", isOn: $dateKnown)
                    if dateKnown { DatePicker("发生时间", selection: $date) }
                } footer: { Text("可以记录身体感受、吃了多少、实际用药或目标。未填写的背景保持未知。") }
            }
            .pineList().navigationTitle("写一条记录").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task {
                            do {
                                try await model.store.addNote(title: title, text: text, category: category, occurredAt: dateKnown ? date : nil)
                                await model.reload(); dismiss()
                            } catch { model.error = error.localizedDescription }
                        }
                    }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("save-note")
                }
            }
        }
    }
}

struct OriginalView: View {
    @EnvironmentObject private var model: NativeAppModel
    @Environment(\.dismiss) private var dismiss
    let record: ArchiveRecord
    @State private var data: Data?
    var body: some View {
        NavigationStack {
            Group {
                if let data {
                    if record.mimeType == "application/pdf" { PDFPreview(data: data) }
                    else if let image = UIImage(data: data) {
                        ScrollView([.vertical, .horizontal]) { Image(uiImage: image).resizable().scaledToFit().frame(width: max(340, min(image.size.width, 1000))) }
                    } else { ScrollView { Text(String(decoding: data, as: UTF8.self)).padding().textSelection(.enabled) } }
                } else { ProgressView("正在读取原件") }
            }
            .navigationTitle("原始资料").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .task { if let blob = record.originalBlob { do { data = try await model.store.blob(blob) } catch { model.error = error.localizedDescription; dismiss() } } }
        }
    }
}

struct PDFPreview: UIViewRepresentable {
    let data: Data
    func makeUIView(context: Context) -> PDFView { let view = PDFView(); view.autoScales = true; view.document = PDFDocument(data: data); return view }
    func updateUIView(_ uiView: PDFView, context: Context) {}
}

struct CameraCapture: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let onCapture: (Data) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController(); picker.sourceType = .camera; picker.delegate = context.coordinator; return picker
    }
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraCapture
        init(_ parent: CameraCapture) { self.parent = parent }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.95) { parent.onCapture(data) }
            parent.dismiss()
        }
    }
}

extension View {
    func archiveCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(18)
            .background(Pine.paper, in: RoundedRectangle(cornerRadius: 22))
    }
}
