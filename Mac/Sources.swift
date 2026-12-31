import Foundation
import CryptoKit

struct Origin: Identifiable {
    let title: String
    let icon: String
    let folder: String
    let summary: String
    let checked: Date?
    let issues: Bool
    let args: [String]
    var id: String { folder }
    var project: String { folder.hasPrefix("Vita/") ? "Vita" : "Archive" }
    static func all(_ root:URL) -> [Origin] {
        let rows = [
            ("Apple 健康","heart","Vita/健康档案","Vita/private-data/apple-health-sync-state.json",["health/sync.mjs"]),
            ("备忘录","note.text","Archive/journals/备忘录","Archive/journals/备忘录/last-run.json",["notes_sync/sync_apple_notes.py","--all-folders"]),
            ("日历","calendar","Archive/calendars","Archive/calendars/last-run.json",["calendar_sync/sync_calendar.py"]),
            ("短信与信息","message","Archive/messages","Archive/messages/last-run.json",["messages_sync/sync_messages.py"]),
            ("微信导出","bubble.left.and.bubble.right","Archive/messages/wechat","Archive/messages/wechat/last-run.json",["wechat_sync/sync_wechat.py"])
        ]
        return rows.map { title,icon,folder,file,args in
            let url = root.appendingPathComponent(file)
            var detail = "尚未手动同步", issue = true
            let date = try? url.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
            if let bytes = try? Data(contentsOf:url,options:.mappedIfSafe),let info = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any] {
                func count(_ key:String)->Int { info[key] as? Int ?? (info[key] as? [Any])?.count ?? 0 }
                switch title {
                case "Apple 健康" where info["status"] != nil:
                    issue = count("pending_file_count")+count("failed_file_count") > 0 || ["syncing","attention"].contains(info["status"] as? String ?? "")
                    detail = "累计入档 \(count("imported_event_count")) 条 · 待处理 \(count("pending_file_count")) 份 · 失败 \(count("failed_file_count")) 份"
                    if info["status"] as? String == "syncing" { detail += " · 上次记录为处理中" }
                case "微信导出" where info["backup"] != nil:
                    let readable = info["readable"] as? [String:Any]
                    issue = count("issues") > 0 || (readable?["incomplete"] as? Int ?? 0) > 0
                    detail = "可读资料新增 \(readable?["added"] as? Int ?? 0) 条 · 备份与可读导出分别核对"
                case _ where info["found"] != nil:
                    let waiting = count("pending")+count("locked")+count("pending_attachments")+count("errors")+count("conflicts")
                    issue = waiting > 0
                    detail = "发现 \(count("found")) 条 · 新增或更新 \(count("updated")+count("created")) 条 · 待核 \(waiting) 项"
                default: break
                }
            }
            return Origin(title:title,icon:icon,folder:folder,summary:detail,checked:date,issues:issue,args:args)
        }
    }
    func run(_ root: URL) throws {
        // Executable code only comes from this application bundle. The writable
        // archive may contain arbitrary shared files and is never a script path.
        guard let first = args.first,
              let tools = Bundle.main.url(forResource: "SourceTools", withExtension: nil) else {
            throw ParcelIssue.unavailable
        }
        let script = tools.appendingPathComponent(first)
        guard script.resolvingSymlinksInPath().path.hasPrefix(tools.resolvingSymlinksInPath().path + "/")
        else { throw ParcelIssue.invalid }
        try Storage.regular(script)
        let projectURL = try Storage.directory(root.appendingPathComponent(project))
        let p = Process()
        if project == "Vita" {
            guard let cloud = StewardConfiguration.documents() else { throw ParcelIssue.unavailable }
            let commands = ["/opt/homebrew/bin/node", "/usr/local/bin/node",
                Storage.fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/node").path]
            guard let node = commands.first(where: { Storage.fm.isExecutableFile(atPath: $0) }) else {
                throw ParcelIssue.unavailable
            }
            p.executableURL = URL(fileURLWithPath: node)
            p.arguments = [script.path, projectURL.path, cloud.appendingPathComponent("VitaHealthInbox").path]
        } else {
            p.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
            p.arguments = ["-I", "-B", script.path] + Array(args.dropFirst())
        }
        p.environment = ["HOME": Storage.fm.homeDirectoryForCurrentUser.path, "PATH": "/usr/bin:/bin",
                         "TMPDIR": Storage.fm.temporaryDirectory.path, "LANG": "en_US.UTF-8"]
        p.currentDirectoryURL = tools
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 { throw ParcelIssue.unavailable }
    }
}

enum ReadingArchive {
    struct Revision: Codable {
        let recording: ReadingCapture
        let book: ReadingBook?
        let sha256: String
        let audio: String
    }
    static func copy(_ data:LibrarySnapshot, from library:URL, to root:URL) throws -> Int {
        var folder = root
        for part in ["Archive","recordings"] { folder = try Storage.directory(folder.appendingPathComponent(part)) }
        let audioDir = try Storage.directory(library.appendingPathComponent("Audio"))
        var count = 0
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        for capture in data.captures where capture.state != .recording && capture.state != .transcribing {
            guard !capture.audioFile.contains("/"), !capture.audioFile.hasPrefix("."), !capture.audioFile.isEmpty else { throw ParcelIssue.invalid }
            let original = audioDir.appendingPathComponent(capture.audioFile)
            let hash = try Storage.digest(original)
            guard (try original.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0) > 0 else { throw ParcelIssue.invalid }
            let shelf = try Storage.directory(folder.appendingPathComponent("拾音"),create:true)
            let dir = try Storage.directory(shelf.appendingPathComponent(capture.id.uuidString),create:true)
            let file = hash + "." + original.pathExtension
            let target = dir.appendingPathComponent(file)
            if !Storage.fm.fileExists(atPath:target.path) {
                let temp = dir.appendingPathComponent("."+UUID().uuidString)
                defer { try? Storage.fm.removeItem(at:temp) }
                try Storage.fm.copyItem(at:original,to:temp)
                try Storage.fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:temp.path)
                guard try Storage.digest(temp) == hash else { throw ParcelIssue.conflict }
                try Storage.fm.moveItem(at:temp,to:target)
            }
            guard try Storage.digest(target) == hash else { throw ParcelIssue.conflict }
            let book = data.books.first { $0.id == capture.bookID }
            let json = try encoder.encode(Revision(recording:capture,book:book,sha256:hash,audio:file))
            let version = Storage.hex(SHA256.hash(data:json))
            var exported = capture
            exported.audioFile = file
            let note = Data(NoteFormatter.markdown(capture:exported,book:book).utf8)
            for (ext,bytes) in [("json",json),("md",note)] {
                let path = dir.appendingPathComponent(version+"."+ext)
                if !Storage.fm.fileExists(atPath:path.path) { try Storage.write(bytes,path) }
                try Storage.regular(path)
                guard try Data(contentsOf:path) == bytes else { throw ParcelIssue.conflict }
            }
            let pointer = dir.appendingPathComponent("当前版本.txt")
            if (try? String(contentsOf:pointer,encoding:.utf8)) != version {
                try Storage.write(Data(version.utf8),pointer)
            }
            count += 1
        }
        return count
    }
}
