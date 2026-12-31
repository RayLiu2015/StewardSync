import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let input = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let host = UIHostingController(rootView: ShareForm(providers:input) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems:nil)
        })
        view.backgroundColor = UIColor(Pine.canvas)
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([host.view.topAnchor.constraint(equalTo:view.topAnchor),
          host.view.bottomAnchor.constraint(equalTo:view.bottomAnchor),host.view.leadingAnchor.constraint(equalTo:view.leadingAnchor),
          host.view.trailingAnchor.constraint(equalTo:view.trailingAnchor)])
        host.didMove(toParent:self)
    }
}

struct ShareForm: View {
    let providers:[NSItemProvider]
    let close: () -> Void
    @State private var shelf = Shelf.general
    @State private var localHealth = false
    @State private var memo = ""
    @State private var progress = ""
    @State private var busy = false
    @State private var done = false
    @State private var saved = Set<Int>()
    @State private var batch = UUID()
    @State private var queued = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    private var destination: String {
        if localHealth { return "仅保存健康图片、PDF 或文字。打开归集后按本机设置接收。" }
        guard StewardConfiguration.paired else { return "发送到 Mac 需要先配置 iCloud 和接收密钥。仍可将支持的资料仅存入手机健康档案。" }
        switch shelf {
        case .health: return "原件送到 Mac 的健康收件箱，并复制到待归档目录。核对后再正式入档。"
        case .finance: return "原件送到 Mac 的财务收件箱，不自动记账。"
        default: return "通过个人 iCloud 加密发送，原件保存在 Mac 的「收件箱 / \(shelf.rawValue)」。"
        }
    }

    var body:some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if done {
                        VStack(spacing: 14) {
                            PineGlyph(name: localHealth ? "heart" : (queued > 0 ? "clock" : "paperplane.fill"), size: 60)
                            Text(localHealth ? "已存入手机" : (queued > 0 ? "已加入发送队列" : "已提交 iCloud"))
                                .font(.title2.bold()).foregroundStyle(Pine.ink)
                            Text(progress).font(.body).foregroundStyle(Pine.muted)
                        }.multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity).pinePaper()
                    } else {
                        HStack(spacing: 13) {
                            Postmark(side: 44)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(localHealth ? "存入健康档案" : "发送到 Mac").font(.title3.bold()).foregroundStyle(Pine.ink)
                                Text("共 \(providers.count) 份资料").font(.subheadline).foregroundStyle(Pine.muted)
                            }
                        }
                        if !localHealth {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("选择分类").font(.headline)
                                LazyVGrid(columns: Array(repeating: GridItem(.flexible(),spacing: 8),
                                                         count: typeSize.isAccessibilitySize ? 2 : 4), spacing: 10) {
                                    ForEach(Shelf.allCases, id:\.self) { entry in
                                        Button {
                                            shelf = entry
                                        } label: {
                                            let active = entry == shelf
                                            VStack(spacing: 7) {
                                                Image(systemName: entry.icon).font(.title3)
                                                Text(entry.rawValue).font(.subheadline.weight(.semibold))
                                            }.frame(maxWidth: .infinity).padding(.vertical, 12)
                                                .foregroundStyle(active ? Pine.onAction : Pine.ink)
                                                .background(active ? Pine.action : Pine.paper,
                                                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                        }.buttonStyle(.plain).accessibilityAddTraits(entry == shelf ? .isSelected : [])
                                    }
                                }
                                TextField("补充说明（选填）", text: $memo, axis: .vertical)
                                    .lineLimit(2...5).padding(14).pinePaper(14)
                                if memo.count > 1000 { Text("说明最多 1000 个字").font(.footnote).foregroundStyle(Pine.coral) }
                            }
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            Toggle("仅存入手机健康档案", isOn: $localHealth).font(.subheadline.weight(.medium))
                            Label(destination, systemImage: localHealth ? "iphone" : "lock")
                                .font(.footnote).foregroundStyle(Pine.muted).lineSpacing(3)
                        }.padding(15).pinePaper(16)
                        if !progress.isEmpty {
                            HStack {
                                if busy { ProgressView() }
                                Text(progress).font(.callout).foregroundStyle(busy ? Pine.muted : Pine.coral)
                            }
                        }
                    }
                }
                .padding(20).frame(maxWidth: 640).frame(maxWidth: .infinity)
                .disabled(busy || !saved.isEmpty)
            }
            .background(Pine.canvas).scrollDismissesKeyboard(.interactively)
            .navigationTitle("归集").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(done ? "完成" : "关闭", action: close).disabled(busy) }
                if !done {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(saved.isEmpty ? (localHealth ? "保存" : "发送") : "重试") { Task { await save() } }
                            .disabled(busy || providers.isEmpty || (!localHealth && (!StewardConfiguration.paired || memo.count > 1000)))
                    }
                }
            }
        }.tint(Pine.accent).interactiveDismissDisabled(busy)
    }
    @MainActor func save() async {
        busy = true
        defer { busy = false }
        for (index,provider) in providers.enumerated() where !saved.contains(index) {
            progress = "正在接收第 \(index+1) 份，共 \(providers.count) 份"
            do {
                let file = try await Attachment.load(provider)
                defer { try? Storage.fm.removeItem(at:file.url) }
                let local = localHealth, batchID = batch, note = memo, label = shelf
                let waiting = try await Task.detached(priority:.userInitiated) {
                    if local {
                        let kind = UTType(file.type)
                        guard kind?.conforms(to:.image) == true || kind?.conforms(to:.pdf) == true || kind?.conforms(to:.plainText) == true,
                              (try file.url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max) <= 32*1024*1024 else { throw ParcelIssue.invalid }
                        try SharedIntake.save(Data(contentsOf:file.url,options:.mappedIfSafe))
                        return false
                    }
                    let outbox = try Outbox.phone()
                    let item = try outbox.enqueue(file.url,batch:batchID,position:index,name:file.name,type:file.type,memo:note,shelf:label)
                    do { _ = try outbox.deliver(item.id,to:Outbox.cloud()); return false }
                    catch { return true }
                }.value
                if waiting { queued += 1 }
                saved.insert(index)
            } catch {
                progress = "第 \(index+1) 份未保存。已保存 \(saved.count) 份。"+((error as? ParcelIssue)?.localizedDescription ?? "请确认原件已下载，或从文件应用分享。")
                return
            }
        }
        done = true
        progress = localHealth ? "打开归集后，可在健康档案中查看。" : queued > 0 ?
            "已保存到手机。有 \(queued) 份等待发送，打开归集后会重试。" : "Mac 收存后，可在归集首页查看回执。"
    }
}

struct Attachment: Sendable {
    let url:URL
    let name:String
    let type:String
    static func load(_ p:NSItemProvider) async throws -> Attachment {
        let ids = p.registeredTypeIdentifiers
        let tmp = Storage.fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suggested = p.suggestedName ?? ""
        let content = ids.compactMap { UTType($0) }.first {
            $0.conforms(to:.data) && !$0.conforms(to:.url) && !$0.conforms(to:.plainText)
                && !$0.identifier.hasPrefix("com.apple.private") && $0 != .data
        }
        func make(_ type:String,_ fallback:String, _ actual:String? = nil) -> Attachment {
            var name = suggested.isEmpty ? (actual ?? fallback) : suggested
            if (name as NSString).pathExtension.isEmpty, let ext = UTType(type)?.preferredFilenameExtension { name += "."+ext }
            return Attachment(url:tmp,name:name,type:type)
        }
        do {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               let raw = try? await p.loadItem(forTypeIdentifier:UTType.fileURL.identifier),
               let url = (raw as? URL) ?? (raw as? Data).flatMap({ URL(dataRepresentation:$0,relativeTo:nil) }), url.isFileURL {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                if (try? Storage.regular(url)) != nil, (try? Storage.fm.copyItem(at:url,to:tmp)) != nil {
                    return make(UTType(filenameExtension:url.pathExtension)?.identifier ?? "public.data","文件",url.lastPathComponent)
                }
            }
            if ids.contains(UTType.url.identifier), !ids.contains(UTType.fileURL.identifier),
               let value = try? await p.loadItem(forTypeIdentifier:UTType.url.identifier),
               let url = (value as? URL) ?? (value as? Data).flatMap({ URL(dataRepresentation:$0,relativeTo:nil) }), !url.isFileURL {
                try Storage.write(Data(url.absoluteString.utf8),tmp)
                return Attachment(url:tmp,name:"链接.txt",type:UTType.url.identifier)
            }
            if content == nil && p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
               let text = try? await p.loadItem(forTypeIdentifier:UTType.plainText.identifier) as? String {
                try Storage.write(Data(text.utf8),tmp)
                return make("public.utf8-plain-text","文字.txt")
            }
            guard let type = content?.identifier ?? ids.first(where:{ UTType($0)?.conforms(to:.data) == true && UTType($0)?.conforms(to:.url) != true }) else { throw ParcelIssue.invalid }
            let actual:String = try await withCheckedThrowingContinuation { callback in
                p.loadFileRepresentation(forTypeIdentifier:type) { url,error in
                    do {
                        guard let url else { throw error ?? ParcelIssue.invalid }
                        try Storage.regular(url)
                        try Storage.fm.copyItem(at:url,to:tmp)
                        callback.resume(returning:url.lastPathComponent)
                    } catch { callback.resume(throwing:error) }
                }
            }
            return make(type,"文件",actual)
        } catch { try? Storage.fm.removeItem(at:tmp); throw error }
    }
}
