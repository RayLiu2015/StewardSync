import Darwin
import Foundation

func check(_ value:Bool,_ message:String) {
    guard value else { fatalError(message) }
    print("通过 · "+message)
}
func fails(_ test: () throws -> Void) -> Bool {
    do { try test(); return false } catch { return true }
}

func verifyInboxDownloads(_ base: URL) throws {
    let fm = Storage.fm
    let root = try Storage.directory(base.appendingPathComponent("download-test"), create: true)
    let folder = root.appendingPathComponent("StewardInbox")
    let secret = Parcel.RecipientIdentity()
    let receiver = Receiver(base: root, cloud: folder, secret: secret)
    let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, scope = IOPOL_SCOPE_THREAD
    let prior = getiopolicy_np(kind, scope)
    let off = IOPOL_MATERIALIZE_DATALESS_FILES_OFF
    guard prior >= 0, setiopolicy_np(kind, scope, off) == 0 else { throw ParcelIssue.unavailable }
    defer { _ = setiopolicy_np(kind, scope, prior) }

    check(try receiver.receive().received == 0 && !fm.fileExists(atPath: folder.path)
          && getiopolicy_np(kind, scope) == off, "首次分享前不创建中转目录，恢复线程策略")
    try fm.createSymbolicLink(at: folder, withDestinationURL: root)
    check(fails { _ = try Storage.directory(folder) } && fails { _ = try receiver.receive() } && getiopolicy_np(kind, scope) == off,
          "拒绝收件目录跳转，失败时恢复线程策略")
    try fm.removeItem(at: folder)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    check(try receiver.receive().received == 0, "目录恢复后重新读取属性，不沿用旧的链接状态")
    let box = Outbox(folder: try Storage.directory(root.appendingPathComponent("queue"), create: true),
                     recipient: secret.publicKey)
    let file = root.appendingPathComponent("sample.png")
    try Data(repeating: 0x27, count: Parcel.frame + 381).write(to: file)
    let item = try box.enqueue(file, batch: UUID(), position: 0, name: "sample.png", type: "public.png", memo: "", shelf: .general)
    let parcel = folder.appendingPathComponent(item.id.uuidString + ".parcel")
    let ack = folder.appendingPathComponent(item.id.uuidString + ".receipt")
    let staged = root.appendingPathComponent("staged")
    _ = try box.deliver(item.id, to: folder)
    try fm.moveItem(at: parcel, to: staged)
    var requests = [String]()
    let downloads = InboxDownloads(isDataless: { _ in true }, request: { url in
        requests.append(url.lastPathComponent)
        if url.path == folder.path {
            check(getiopolicy_np(kind, scope) == IOPOL_MATERIALIZE_DATALESS_FILES_ON,
                  "仅列举分享收件目录时允许下载占位项")
            try fm.moveItem(at: staged, to: parcel)
        }
    })
    let first = try receiver.receive(downloads: downloads)
    check(requests == [folder.lastPathComponent, parcel.lastPathComponent]
          && first.waiting == 1 && first.received == 0 && first.failed == 0 && getiopolicy_np(kind, scope) == off,
          "先请求占位目录，再请求其中的占位图片包")
    check(try !fm.fileExists(atPath: ack.path) && box.list().first?.confirmed == nil
          && Receiver.list(root).isEmpty, "下载完成前保留手机队列，不提前确认")
    let retry = try receiver.receive()
    check(try retry.received == 1 && Receiver.list(root).first?.card == item.card
          && box.deliver(item.id, to: folder).confirmed != nil && !fm.fileExists(atPath: parcel.path),
          "下载后下一轮自动收存图片，手机核对回执并清理中转")
}

@main struct Verification {
    static func main() throws {
        let fm = Storage.fm
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:base,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:base) }
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        defer { prefs.removePersistentDomain(forName:suite) }
        let support = try Storage.directory(base.appendingPathComponent("support"),create:true)
        let fresh = try StewardConfiguration.prepareWorkspace(in: support)
        let marker = fresh.appendingPathComponent("收件箱/marker")
        try Storage.write(Data("synthetic".utf8), marker)
        let reopened = try StewardConfiguration.prepareWorkspace(in: support)
        check(try reopened == fresh && Data(contentsOf: marker) == Data("synthetic".utf8), "首次启动和再次打开保留本地资料")
        check(!StewardConfiguration.paired && Parcel.recipient == nil, "未配置时无内置接收身份")
        let unsafe = try Storage.directory(base.appendingPathComponent("untrusted"),create:true)
        try fm.createSymbolicLink(at: unsafe.appendingPathComponent("Workspace"), withDestinationURL: fresh)
        check(fails { _ = try StewardConfiguration.prepareWorkspace(in: unsafe) }, "拒绝沿工作目录链接写入其他资料库")
        let packet = base.appendingPathComponent("transfer.plist")
        let index = Data("synthetic-index".utf8)
        let sample = Data("source".utf8)
        let digest = Transfer.digest(sample)
        let settings:[String:Any] = ["archive.test":["index"],"bridge.test":Data([1,2]),"bridge.last":Date(),"vita.option":true]
        func writePacket(_ blob:Data,_ meta:Data) throws {
            let dict:[String:Any] = ["files":[digest:blob],"index":meta,"preferences":settings,"sha256":Transfer.digest(meta)]
            try PropertyListSerialization.data(fromPropertyList:dict,format:.binary,options:0).write(to:packet)
        }
        func apply() throws -> Transfer.Check {
            try Transfer.apply(packet:packet,support:support,defaults:prefs,validate:{ _ in })
        }
        try writePacket(Data([1]),index)
        check(fails { _ = try apply() } && !fm.fileExists(atPath:support.appendingPathComponent("VitaArchive").path),"迁移核验失败时不创建空档案")
        try writePacket(sample,index)
        let verification = try apply()
        check(verification.originals==1 && verification.preferences==4 && !prefs.bool(forKey:"bridge.permissionRequested"),"迁移原件和偏好，授权独立请求")
        try writePacket(sample,Data([8]))
        check(fails { _ = try apply() } && fm.fileExists(atPath:packet.path),"已有不同档案时保留双方")
        let cloud = try Storage.directory(base.appendingPathComponent("cloud"),create:true)
        let folder = try Storage.directory(base.appendingPathComponent("phone"),create:true)
        let key = Parcel.RecipientIdentity()
        let box = Outbox(folder:folder,recipient:key.publicKey)
        let mac = Receiver(base:base,cloud:cloud,secret:key)
        let file = base.appendingPathComponent("sample")
        let data = Data(repeating:0x4a,count:Parcel.frame*3+971)
        try data.write(to:file)
        let item = try box.enqueue(file,batch:UUID(),position:0,name:"../../原件.app",type:"public.data",memo:"仅供测试",shelf:.general)
        check(try box.list().first?.state == "待发送","离线保存")
        let sent = try box.deliver(item.id,to:cloud)
        check(sent.state == "等待 Mac 回执","手机已发送，尚未确认")
        let url = cloud.appendingPathComponent(item.id.uuidString+".parcel")
        let receipt = cloud.appendingPathComponent(item.id.uuidString+".receipt")
        let raw = try Data(contentsOf:url)
        check(raw.range(of:Data("仅供测试".utf8)) == nil && raw.range(of:data.prefix(1024)) == nil,"传输包不含可读原文")
        try raw.dropLast(10).write(to:url)
        check(fails { _ = try mac.archive(url) } && !fm.fileExists(atPath:receipt.path),"截断不回执")
        var changed = raw
        changed[88] ^= 0x42
        try changed.write(to:url)
        check(fails { _ = try mac.archive(url) } && !fm.fileExists(atPath:receipt.path),"篡改不回执")
        try raw.write(to:url)
        check(fails { _ = try Receiver(base:base,cloud:cloud,secret:Parcel.RecipientIdentity()).archive(url) },"错误密钥拒收")
        try JSONEncoder().encode(Receipt(id:item.id,challenge:UUID(),at:Date())).write(to:receipt)
        check(try box.deliver(item.id,to:cloud).confirmed == nil,"错误回执不清理手机副本")
        let archive = try mac.archive(url)
        check(try archive.original.lastPathComponent == "原件.bin" && Data(contentsOf:archive.original) == data,"路径隔离、跨块加密和原件核验")
        try archive.save("编辑一",previous:"")
        try archive.save("编辑二",previous:"编辑一")
        check(fails { try archive.save("并发",previous:"编辑一") },"编辑冲突保留版本")
        check(try mac.receive().received == 1 && Receiver.list(base).count == 1 && archive.currentNote() == "编辑二","重复投递幂等，不覆盖整理笔记")
        check(try box.deliver(item.id,to:cloud).state == "Mac 已收存" && !fm.fileExists(atPath:url.path),"回执确认及加密中转清理")
        try raw.write(to:url)
        try Data("冲突".utf8).write(to:archive.original)
        check(fails { _ = try mac.archive(url) },"本地原件不同拒绝覆盖")
        try fm.removeItem(at:url)
        let manual = base.appendingPathComponent("Vita/private-data/inbox/manual")
        try fm.createDirectory(at:manual,withIntermediateDirectories:true)
        try Data("合成附件".utf8).write(to:file)
        let health = try box.enqueue(file,batch:UUID(),position:0,name:"示例.txt",type:"public.text",memo:"",shelf:.health)
        _ = try box.deliver(health.id,to:cloud)
        check(try mac.receive().received == 1 && Storage.digest(manual.appendingPathComponent("归集-"+health.id.uuidString+"/原件.txt")) == health.card.sha256,"健康资料进入待归档且字节一致")
        let linked = base.appendingPathComponent("收件箱/财务")
        try fm.createSymbolicLink(at:linked,withDestinationURL:manual)
        let finance = try box.enqueue(file,batch:UUID(),position:1,name:"测试.txt",type:"public.text",memo:"",shelf:.finance)
        _ = try box.deliver(finance.id,to:cloud)
        check(try mac.receive().failed == 1 && box.deliver(finance.id,to:cloud).confirmed == nil,"阻止符号链接改投")
        let library = base.appendingPathComponent("library")
        let audio = library.appendingPathComponent("Audio")
        try fm.createDirectory(at:audio,withIntermediateDirectories:true)
        try fm.createDirectory(at:base.appendingPathComponent("Archive/recordings"),withIntermediateDirectories:true)
        var snapshot = LibrarySnapshot()
        var capture = ReadingCapture(audioFile:"test.m4a",source:"合成",kind:.idea)
        try data.write(to:audio.appendingPathComponent("test.m4a"))
        capture.originalTranscript = "合成原文"
        snapshot.captures = [capture]
        _ = try ReadingArchive.copy(snapshot,from:library,to:base)
        snapshot.captures[0].body = "合成修订"
        _ = try ReadingArchive.copy(snapshot,from:library,to:base)
        _ = try ReadingArchive.copy(snapshot,from:library,to:base)
        let names = try fm.contentsOfDirectory(atPath:base.appendingPathComponent("Archive/recordings/拾音/"+capture.id.uuidString).path)
        check(names.filter { $0.hasSuffix(".md") }.count == 2 && names.filter { $0.hasSuffix(".m4a") }.count == 1,"拾音保留修订和原声，重复检查不扩增")
        check(Origin.all(base).allSatisfy { $0.issues },"缺少来源回执不会误报成功")
        try verifyInboxDownloads(base)
        try verifyAreas(base)
    }
}
