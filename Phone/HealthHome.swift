import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

enum VitaStyle {
    static let green = Pine.accent
    static let background = Pine.canvas
}

// These buttons only write the selection. They don't need to observe each tap
// on the system tab bar while the health page is off screen.
@MainActor @Observable final class PhoneNavigation {
    var selection = 4
}

struct HealthHome: View {
    let navigation: PhoneNavigation
    @EnvironmentObject private var model: NativeAppModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var photos = [PhotosPickerItem]()
    @State private var showPhotos = false
    @State private var pickerMounted = false
    @State private var files = false
    @State private var note = false
    @State private var camera = false

    var body: some View {
        let records = model.sortedRecords
        let pending = model.pending.count
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(spacing: 0) {
                        Button { navigation.selection = 2 } label: {
                            metric("本机档案", count: records.count, symbol: "tray.full")
                        }
                        Divider().overlay(Pine.cream.opacity(0.24)).frame(height: 53)
                        NavigationLink {
                            PendingRecords()
                        } label: {
                            metric("待核对", count: pending, symbol: "text.magnifyingglass")
                        }.accessibilityIdentifier("review-queue")
                    }
                    .buttonStyle(.plain).foregroundStyle(Pine.cream)
                    .padding(.vertical, 19)
                    .background(LinearGradient(colors: Pine.healthGradient,
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    VStack(alignment: .leading, spacing: 13) {
                        Text("添加资料").font(.title3.bold())
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8),
                                                 count: typeSize.isAccessibilitySize ? 2 : 4), spacing: 14) {
                            Button {
                                pickerMounted = true
                                showPhotos = true
                            } label: {
                                intake("照片", "photo.on.rectangle", color: Pine.accent)
                            }.accessibilityIdentifier("import-photos")
                            Button { camera = true } label: { intake("拍照", "camera", color: Pine.coral) }
                                .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
                            Button { files = true } label: { intake("文件", "doc.badge.plus", color: Pine.ochre) }
                            Button { note = true } label: { intake("写一条", "square.and.pencil", color: Pine.accent) }
                                .accessibilityIdentifier("add-note")
                        }.buttonStyle(.plain).padding(.vertical, 15).padding(.horizontal, 6).pinePaper()
                    }
                    if let notice = model.notice {
                        Label(notice, systemImage: "checkmark.circle").font(.footnote).foregroundStyle(Pine.muted)
                    }
                    HStack {
                        Text("最近记录").font(.title3.bold())
                        Spacer()
                        Button("查看全部") { navigation.selection = 2 }.font(.subheadline.weight(.medium))
                    }
                    if records.isEmpty {
                        VStack(spacing: 10) {
                            PineGlyph(name: "heart.text.square", color: Pine.coral, size: 46)
                            Text("还没有健康记录").font(.headline)
                            Text("在这里添加资料，或在连接页授权读取 Apple 健康。")
                                .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(Pine.muted)
                            Button("前往连接") { navigation.selection = 3 }.font(.subheadline.weight(.semibold))
                        }.padding(22).frame(maxWidth: .infinity).pinePaper()
                    } else {
                        VStack(spacing: 0) {
                            ForEach(records.prefix(5)) { record in
                                if record.id != records.first?.id { Divider().padding(.leading, 66) }
                                NavigationLink { RecordDetailView(id: record.id) } label: {
                                    RecordRow(record: record, card: false).padding(15).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }.pinePaper()
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .frame(maxWidth: 680).frame(maxWidth: .infinity)
            }
            .background(Pine.canvas)
            .navigationTitle("健康")
            .toolbar {
                NavigationLink { ContentView() } label: {
                    Label("健康同步", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            // Instantiating the picker also initializes PhotoKit. Do that only
            // on an explicit import, and keep the presenter mounted on dismissal.
            .background {
                if pickerMounted {
                    Color.clear.photosPicker(isPresented: $showPhotos, selection: $photos,
                                             maxSelectionCount: 20, matching: .images)
                }
            }
            .sheet(isPresented: $note) { NoteEditor() }
            .sheet(isPresented: $camera) { CameraCapture { data in Task { await model.importCamera(data) } } }
            .fileImporter(isPresented: $files, allowedContentTypes: [.image, .pdf, .plainText], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): Task { await model.importFiles(urls) }
                case .failure: model.error = "文件未能读取，请重试。"
                }
            }
            .onChange(of: photos) { _, value in
                guard !value.isEmpty else { return }
                Task { await model.importPhotos(value); photos = [] }
            }
            .disabled(model.busy)
        }
    }

    private func intake(_ text: String, _ symbol: String, color: Color) -> some View {
        VStack(spacing: 9) {
            PineGlyph(name: symbol, color: color, size: 40)
            Text(text).font(.subheadline.weight(.medium)).foregroundStyle(Pine.ink)
        }.frame(maxWidth: .infinity).contentShape(Rectangle())
    }
    private func metric(_ title: String, count: Int, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.medium))
            HStack(spacing: 5) {
                Text(count.formatted()).font(.system(.largeTitle, design: .rounded, weight: .semibold))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                Spacer(minLength: 3)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(Pine.gold)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 19).contentShape(Rectangle())
    }
}

private struct PendingRecords: View {
    @EnvironmentObject var model: NativeAppModel
    var body: some View {
        let records = model.pending
        List(records) { record in
            NavigationLink { RecordDetailView(id: record.id) } label: { RecordRow(record: record, card: false) }
        }.pineList()
            .overlay {
                if records.isEmpty { ContentUnavailableView("暂时没有待核对的资料", systemImage: "checkmark.circle") }
            }
            .navigationTitle("待核对")
    }
}
