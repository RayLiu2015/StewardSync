import SwiftUI
import AppKit

struct InboxList:View {
    @ObservedObject var center:Center
    @State private var query = ""
    @State private var selected:UUID?
    var visible:[Archived] {
        center.items.filter { entry in
            query.isEmpty || [entry.card.originalName,entry.card.memo,entry.card.shelf.rawValue].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }
    var body:some View {
        NavigationSplitView {
            List(visible,selection:$selected) { item in
                HStack(spacing:10) {
                    PineGlyph(name: item.card.symbol, color: item.card.shelf.color, size: 32)
                    VStack(alignment:.leading,spacing:6) {
                        Text(item.card.originalName).lineLimit(2).font(.headline)
                        HStack { Text(item.card.shelf.rawValue); Spacer(); Text(item.card.created,style:.date) }
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical,6).tag(item.id)
            }.pineList().searchable(text:$query,prompt:"文件名、分类或说明")
            .navigationSplitViewColumnWidth(min:230,ideal:285)
        } detail:{
            if let item = visible.first(where:{ $0.id == selected }) ?? visible.first {
                FileDetail(item:item).id(item.id).background(Pine.canvas)
            } else {
                VStack(spacing: 14) {
                    PineGlyph(name: query.isEmpty ? "square.and.arrow.up" : "magnifyingglass", size: 56)
                    Text(query.isEmpty ? "等待首次分享" : "没有匹配的资料").font(.title2.bold()).foregroundStyle(Pine.ink)
                    Text(query.isEmpty ? "在 iPhone 分享菜单选择「归集」，收到的原件会出现在这里。" : "试试其他文件名、分类或说明。")
                        .foregroundStyle(Pine.muted)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Pine.canvas)
            }
        }
    }
}

struct FileDetail:View {
    let item:Archived
    @State private var note = ""
    @State private var saved = ""
    @State private var message = ""
    @State private var plain = ""
    @State private var image:NSImage?
    @State private var ready = false
    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:15) {
                Label(item.card.originalName,systemImage:item.card.symbol).font(.title.bold()).foregroundStyle(Pine.ink).textSelection(.enabled)
                HStack {
                    Text(item.card.shelf.rawValue)
                    Text(item.card.created.formatted())
                    Text(ByteCountFormatter.string(fromByteCount:Int64(item.card.bytes),countStyle:.file))
                    Spacer()
                    Button("在访达显示",systemImage:"folder") { NSWorkspace.shared.activateFileViewerSelecting([item.original]) }
                }.foregroundStyle(.secondary)
                if !item.card.memo.isEmpty { Text(item.card.memo).textSelection(.enabled) }
                if item.card.shelf == .health { Text("原件已保存在待归档目录，仍需核对后正式入档。").foregroundStyle(Pine.coral) }
                if item.card.shelf == .finance { Text("已收原件，尚未记账。").foregroundStyle(Pine.coral) }
                if let image { Image(nsImage:image).resizable().scaledToFit().frame(maxHeight:340) }
                if !plain.isEmpty { Text(plain).textSelection(.enabled).padding().frame(maxWidth:.infinity,alignment:.leading).pinePaper(12) }
                Divider()
                Text("整理笔记").font(.headline)
                TextEditor(text:$note).font(.body).scrollContentBackground(.hidden).lineSpacing(4).frame(minHeight:140).padding(12).pinePaper(12)
                HStack {
                    Text(message).foregroundStyle(.secondary)
                    Spacer()
                    Button("保存修订") {
                        do { try item.save(note,previous:saved); saved = note; message = "已保存，原件未改动" }
                        catch { message = "保存失败，请检查是否有其他修改" }
                    }.disabled(!ready || saved == note).buttonStyle(.borderedProminent)
                }
            }.padding(26).pinePaper(20).padding(28).frame(maxWidth:900,alignment:.leading).frame(maxWidth:.infinity)
        }.task {
            do {
                saved = try item.currentNote()
                note = saved
                ready = true
                try Storage.regular(item.original)
                let ext = item.original.pathExtension
                if ["txt","md","csv","json"].contains(ext), item.card.bytes < 262144 {
                    plain = (try? String(contentsOf:item.original,encoding:.utf8)) ?? ""
                } else if ["jpg","jpeg","png","heif","heic","webp"].contains(ext) && item.card.bytes < 16*1024*1024 {
                    image = NSImage(contentsOf:item.original)
                }
            } catch { message = "无法读取原件或笔记" }
        }
    }
}

struct HealthCatalog:View {
    let root:URL
    @State private var files = [URL]()
    @State private var selection:URL?
    @State private var query = ""
    @State private var content = ""
    var catalog:URL { root.appendingPathComponent("Vita/健康档案") }
    var matches:[URL] { files.filter { query.isEmpty || $0.lastPathComponent.localizedCaseInsensitiveContains(query) } }
    var body:some View {
        NavigationSplitView {
            List(matches,id:\.self,selection:$selection) { path in
                Label(path.deletingPathExtension().lastPathComponent,systemImage:"doc.text").lineLimit(2).padding(.vertical,4).tag(path)
            }.pineList().navigationSplitViewColumnWidth(min:220,ideal:280)
                .searchable(text:$query,prompt:"按资料名称筛选")
        } detail:{
            VStack(alignment:.leading,spacing:12) {
                HStack {
                    Text(selection?.deletingPathExtension().lastPathComponent ?? "健康档案").font(.title2.bold()).foregroundStyle(Pine.ink)
                    Spacer()
                    Button("打开目录") { NSWorkspace.shared.open(catalog) }
                    Button("待归档") { NSWorkspace.shared.open(root.appendingPathComponent("Vita/private-data/inbox/manual")) }
                }
                Text("这里显示本机健康档案的目录快照。请按收档流程补录或更正原始记录。").font(.callout).foregroundStyle(.secondary)
                Divider()
                ScrollView {
                    Text(content).frame(maxWidth:.infinity,alignment:.leading).lineSpacing(5).textSelection(.enabled)
                }
            }.padding(24).pinePaper(18).padding(20).background(Pine.canvas)
        }.task {
            let dir = catalog
            files = await Task.detached(priority:.userInitiated) {
                guard let walker = Storage.fm.enumerator(at:dir,includingPropertiesForKeys:nil,options:.skipsHiddenFiles) else { return [] as [URL] }
                return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "md" && (try? Storage.regular($0)) != nil }
                    .sorted { $0.path < $1.path }
            }.value
            selection = files.first { $0.lastPathComponent == "开始阅读.md" } ?? files.first
        }.task(id:selection) {
            guard let selection else { content = "未选择资料"; return }
            let text = await Task.detached { try? String(contentsOf:selection,encoding:.utf8) }.value
            if !Task.isCancelled { content = text ?? "文件暂不可读" }
        }
    }
}
