import SwiftUI
import UniformTypeIdentifiers
import WebKit
import ServiceManagement

struct MacLibraryView: View {
    @ObservedObject var model: MacModel
    @State private var importing = false
    @State private var bookTitle = ""
    var body: some View {
        NavigationSplitView {
            List(selection: $model.filter) {
                Section {
                    Label("全部记录", systemImage: "tray").tag(CaptureFilter.all)
                    ForEach(CaptureKind.allCases) { kind in
                        Label(kind.title, systemImage: kind.symbol).tag(CaptureFilter.kind(kind))
                    }
                }
                Section("书架") {
                    ForEach(model.library.books) { book in
                        Label(book.title, systemImage: model.library.snapshot.currentBookID == book.id ? "book.fill" : "book.closed")
                            .tag(CaptureFilter.book(book.id))
                            .contextMenu {
                                Button("设为当前在读") { perform { try model.library.selectBook(book.id) }; Task { await model.cloud.sync() } }
                            }
                    }
                }
            }
            .pineList().navigationTitle("拾音")
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Button { model.showBookForm = true } label: { Label("添一本书", systemImage: "plus") }
                    Divider()
                    Label(model.cloud.status, systemImage: "icloud").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let date = model.cloud.lastSync { Text(date, style: .time).font(.caption2).foregroundStyle(.secondary) }
                }.padding()
            }
        } content: {
            List(selection: $model.selectedCapture) {
                ForEach(model.visibleCaptures) { capture in
                    VStack(alignment: .leading, spacing: 7) {
                        Text(capture.displayTitle).font(.headline).lineLimit(2)
                        Text(model.library.contextLabel(for: capture)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        HStack {
                            Text(capture.createdAt, format: .dateTime.month().day().hour().minute())
                            Spacer()
                            Text(stateLabel(capture))
                        }.font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 7).tag(Optional(capture.id))
                }
            }.scrollContentBackground(.hidden).background(Pine.paper).navigationTitle(model.filterTitle)
                .navigationSplitViewColumnWidth(min: 250, ideal: 310, max: 380)
                .overlay {
                    if model.visibleCaptures.isEmpty {
                        ContentUnavailableView(model.query.isEmpty ? "留住此刻的声音" : "没有找到", systemImage: "waveform",
                            description: Text(model.query.isEmpty ? "在 Mac 或手表录一段，也可以导入录音。\n文字会在这里慢慢展开。" : "试试另一个词。"))
                    }
                }
                .searchable(text: $model.query, prompt: "搜索记录")
                .frame(minWidth: 250, idealWidth: 310, maxWidth: 380)
        } detail: {
            if let capture = model.selection { CaptureDetail(model: model, capture: capture).background(Pine.canvas).id(capture.id).frame(minWidth: 390) }
            else {
                VStack(spacing: 18) {
                    Image(systemName: "waveform").font(.system(size: 44, weight: .ultraLight)).foregroundStyle(.secondary)
                    Text("还没有选中录音").font(.title2).fontDesign(.serif)
                    Text("日记、随手想法和读书笔记，连同原录音一起保存。")
                        .foregroundStyle(.secondary)
                    Button("导入录音") { importing = true }.buttonStyle(.bordered)
                }.frame(minWidth: 390, maxWidth: .infinity, maxHeight: .infinity).background(Pine.canvas)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItemGroup {
                Picker("记录类型", selection: Binding(get: { model.library.recordingKind }, set: model.selectKind)) {
                    ForEach(CaptureKind.allCases) { Text($0.title).tag($0) }
                }.disabled(model.recordingID != nil || model.isStartingRecording)
                if model.library.recordingKind == .reading {
                    Picker("录音书籍", selection: Binding(get: { model.library.snapshot.currentBookID }, set: { id in
                        perform { try model.library.selectBook(id) }
                    })) {
                        Text("稍后选书").tag(Optional<UUID>.none)
                        ForEach(model.library.books) { Text($0.title).tag(Optional($0.id)) }
                    }.disabled(model.recordingID != nil || model.isStartingRecording)
                }
                Button {
                    if model.recordingID != nil { model.stopRecording() }
                    else { Task { await model.startRecording() } }
                } label: {
                    Label(model.recordingID == nil ? "开始录音" : "保存录音", systemImage: model.recordingID == nil ? "mic" : "stop.fill")
                }.disabled(model.isStartingRecording)
                Button { importing = true } label: { Label("导入录音", systemImage: "square.and.arrow.down") }
                Button { Task { await model.tick(forceProcessing: true) } } label: { Label("同步并整理", systemImage: "arrow.triangle.2.circlepath") }.disabled(model.isWorking)
                if SiteConnection.host != nil {
                    Button { model.site.start(); model.showConnection = true } label: { Label("连接书房", systemImage: model.site.connected ? "link.circle.fill" : "link") }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.recordingID != nil {
                HStack(spacing: 12) {
                    Image(systemName: "mic.fill").foregroundStyle(Pine.coral)
                    Text("正在记录 · " + (model.recordingID.flatMap { id in model.library.captures.first { $0.id == id } }.map { model.library.contextLabel(for: $0) } ?? ""))
                    Text(Duration.seconds(model.recordingElapsed).formatted(.time(pattern: .minuteSecond))).monospacedDigit()
                    Spacer()
                    Button("保存录音") { model.stopRecording() }
                }.padding(12).background(.bar)
            } else if !model.activity.isEmpty {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text(model.activity); Spacer() }.font(.callout).padding(12).background(.bar)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            switch result { case .success(let urls): model.importAudio(urls); case .failure(let error): model.error = error.localizedDescription }
        }
        .sheet(isPresented: $model.showBookForm) {
            VStack(alignment: .leading, spacing: 18) {
                Text("添一本在读的书").font(.title2)
                TextField("书名", text: $bookTitle).textFieldStyle(.roundedBorder).onSubmit(addBook)
                HStack { Spacer(); Button("取消") { model.showBookForm = false }; Button("放上书架", action: addBook).keyboardShortcut(.defaultAction).disabled(bookTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
            }.padding(28).frame(width: 380)
        }
        .sheet(isPresented: $model.showConnection) {
            VStack(spacing: 0) {
                HStack { Text(model.site.status); Spacer(); Button("重新载入") { model.site.reload() }; Button("完成") { model.showConnection = false; Task { await model.site.check(); await model.tick() } } }.padding()
                SiteWebView(connection: model.site)
            }.frame(minWidth: 800, minHeight: 600)
        }
        .alert("有一件事需要留意", isPresented: Binding(get: { !model.error.isEmpty }, set: { if !$0 { model.error = "" } })) {
            Button("知道了") { model.error = "" }
        } message: { Text(model.error) }
        .frame(minWidth: 900, minHeight: 570)
    }
    private func perform(_ block: () throws -> Void) { do { try block() } catch { model.error = error.localizedDescription } }
    private func addBook() {
        perform { let book = try model.library.addBook(bookTitle); try model.library.selectBook(book.id); bookTitle = ""; model.showBookForm = false }
        Task { await model.cloud.sync() }
    }
    private func stateLabel(_ capture: ReadingCapture) -> String {
        if model.proofreadingID == capture.id { return "校对中" }
        switch capture.state {
        case .recording: return "录音中"
        case .captured: return "待转写"
        case .transcribing: return "转写中"
        case .failed: return "待处理"
        case .ready: return capture.siteNoteID != nil ? "已归档" : (capture.recordingKind == .reading && capture.bookID == nil) ? "待选书" : "已整理"
        }
    }
}

private struct CaptureDetail: View {
    @ObservedObject var model: MacModel
    let capture: ReadingCapture
    @State private var editing = false
    @State private var title = ""
    @State private var bodyText = ""
    @State private var bookID: UUID?
    @State private var kind: CaptureKind = .idea
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(model.library.contextLabel(for: capture)).font(.subheadline).foregroundStyle(.secondary)
                    Text(capture.displayTitle).font(.system(size: 28, weight: .medium, design: .serif)).textSelection(.enabled)
                    Text(capture.createdAt, format: .dateTime.year().month().day().hour().minute()).font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 14) {
                    Button { model.play(capture) } label: { Label(model.playingID == capture.id ? "停止回听" : "回听原录音", systemImage: model.playingID == capture.id ? "stop.fill" : "play.fill") }
                    Text(Duration.seconds(capture.duration).formatted(.time(pattern: .minuteSecond))).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Menu { Button("在 Finder 中查看原录音") { model.reveal(capture) }; Button("导出 Markdown") { model.export(capture) } } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                }
                Divider()
                if !capture.error.isEmpty { Label(capture.error, systemImage: "exclamationmark.circle").foregroundStyle(Pine.coral).textSelection(.enabled) }
                if capture.state == .recording {
                    Label("正在录音，保存后会转写", systemImage: "mic.fill").foregroundStyle(Pine.coral)
                }
                if capture.state == .captured || capture.state == .transcribing {
                    Label(capture.state == .transcribing ? "正在把声音转成文字" : "录音已保存，等待转写", systemImage: "waveform")
                        .foregroundStyle(.secondary)
                }
                if editing {
                    TextField("这条记录的标题", text: $title).textFieldStyle(.roundedBorder)
                    Picker("记录类型", selection: $kind) {
                        ForEach(CaptureKind.allCases) { Text($0.title).tag($0) }
                    }.disabled(capture.siteNoteID != nil)
                    if kind == .reading {
                        Picker("放到哪本书", selection: $bookID) {
                            Text("稍后选书").tag(Optional<UUID>.none)
                            ForEach(model.library.books) { Text($0.title).tag(Optional($0.id)) }
                        }
                    }
                    TextEditor(text: $bodyText).font(.body).frame(minHeight: 260).scrollContentBackground(.hidden)
                    HStack {
                        Spacer(); Button("取消") { editing = false }
                        Button("保存笔记") { model.saveEdit(id: capture.id, title: title, body: bodyText, bookID: bookID, kind: kind); editing = false }.buttonStyle(.borderedProminent)
                    }
                } else {
                    if !capture.body.isEmpty { Text(capture.body).font(.system(size: 17)).lineSpacing(8).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    HStack {
                        Button(capture.body.isEmpty ? "手动补充文字" : "编辑与归类") { title = capture.title; bodyText = capture.body; bookID = capture.bookID; kind = capture.recordingKind; editing = true }.disabled(capture.state == .recording || capture.state == .transcribing || model.proofreadingID == capture.id)
                        if capture.state == .failed { Button("重新转写") { Task { await model.retry(capture.id) } }.disabled(model.isWorking) }
                        Spacer()
                        if capture.siteNoteID != nil { Label("已归入书房", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                if !editing, !capture.body.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        if model.proofreadingID == capture.id {
                            Label("正在校对错字与标点", systemImage: "text.magnifyingglass").foregroundStyle(.secondary)
                        } else if let record = capture.proofreading {
                            if record.state == .completed {
                                Label("DeepSeek 已完成校对 · 可回听核对，原文在下方", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            } else if !record.error.isEmpty {
                                Text(record.error).foregroundStyle(Pine.coral)
                            } else { Text("等待文字校对").foregroundStyle(.secondary) }
                        }
                        if model.proofreadingEnabled {
                            Button(capture.proofreading?.state == .completed ? "重新校对文字" : "校对错字与标点") { Task { await model.proofread(capture.id) } }
                                .disabled(model.isWorking || capture.state != .ready)
                        }
                    }.font(.callout)
                }
                if !capture.originalTranscript.isEmpty {
                    Divider()
                    DisclosureGroup("转写原文") { Text(capture.originalTranscript).font(.body).lineSpacing(6).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 10) }.foregroundStyle(.secondary)
                }
            }.padding(32).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
        }
    }
}

struct SiteWebView: NSViewRepresentable {
    let connection: SiteConnection
    func makeNSView(context: Context) -> WKWebView { connection.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct ReadingSettings: View {
    @State private var key = ""
    @State private var token = ""
    @State private var notice = ""
    private func updateProofreading(_ value: String) {
        defer { key = "" }
        do { try model.saveProofreadingKey(value); notice = value.isEmpty ? "已移除校对密钥" : "已保存校对密钥" }
        catch { notice = error.localizedDescription }
    }
    private func updateBookshelf(_ host: String, _ value: String) {
        defer { token = "" }
        do {
            try ReadingKeychain.bookshelf(host).save(value)
            model.site.publishEnabled = false
            notice = value.isEmpty ? "已移除书房令牌" : "已保存书房令牌"
        } catch { notice = error.localizedDescription }
    }
    @ObservedObject var model: MacModel
    var body: some View {
        Form {
            Section("自动处理") {
                Toggle("接收录音后自动转写并归档", isOn: $model.autoProcess)
                if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
                Text("转写在这台 Mac 上完成。首次使用会下载中文语音模型；电脑休眠时暂停，醒来继续。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("资料") {
                LabeledContent("同步", value: model.cloud.status)
                if let host = SiteConnection.host {
                    LabeledContent(host, value: model.site.status)
                    SecureField("可选的书房访问令牌", text: $token)
                    HStack {
                        Button("保存令牌") { updateBookshelf(host, token) }.disabled(token.isEmpty)
                        Button("移除令牌") { updateBookshelf(host, "") }
                    }
                    Toggle("本次运行允许将读书笔记及原始转写同步到上述书房", isOn: Binding(
                        get: { model.site.publishEnabled }, set: { model.site.publishEnabled = $0 }))
                }
                Button("打开本地资料文件夹") { NSWorkspace.shared.open(model.library.root) }
                Text("原录音和转写原文会保留。整理后的笔记也会保存为 Markdown 文件。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("文字校对") {
                Toggle("转写后自动校对错字与标点", isOn: $model.proofreadingEnabled).disabled(!model.hasProofreadingKey)
                LabeledContent("模型", value: TranscriptPolisher.model)
                Text("开启后，会将这条转写文字发送给 DeepSeek；读书笔记另附书名。只修正明显错字、标点和断句，原录音不发送，转写原文始终保留。")
                    .font(.callout).foregroundStyle(.secondary)
                SecureField("自己的 DeepSeek API Key", text: $key)
                HStack {
                    Button("保存到本机钥匙串") { updateProofreading(key) }.disabled(key.isEmpty)
                    if model.hasProofreadingKey { Button("移除密钥") { updateProofreading("") } }
                }
            }
        }.formStyle(.grouped).frame(width: 540, height: 650)
    }
}
