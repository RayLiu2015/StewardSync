import Darwin
import Foundation

struct Archived: Identifiable {
    let card: Card
    let folder: URL
    var id: UUID { card.id }
    var original: URL { folder.appendingPathComponent(card.file) }
    var note: URL { folder.appendingPathComponent("整理.txt") }
    func save(_ text:String, previous:String) throws {
        let existing = try currentNote()
        guard previous == existing else { throw ParcelIssue.conflict }
        if text == existing { return }
        if !existing.isEmpty {
            let history = try Storage.directory(folder.appendingPathComponent("修订"),create:true)
            try Storage.write(Data(existing.utf8),history.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(UUID()).txt"))
        }
        try Storage.write(Data(text.utf8),note)
    }
    func currentNote() throws -> String {
        guard Storage.fm.fileExists(atPath:note.path) else { return "" }
        try Storage.regular(note)
        return try String(contentsOf:note,encoding:.utf8)
    }
}

// iCloud can leave the entire StewardInbox directory dataless. A login agent
// may be unable to enumerate it, so the per-parcel download path never runs.
struct InboxDownloads {
    var isDataless: (URL) throws -> Bool = { url in
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_flags & UInt32(SF_DATALESS) != 0
    }
    var request: (URL) throws -> Void = { try Storage.fm.startDownloadingUbiquitousItem(at: $0) }

    func entries(in location: URL) throws -> [URL] {
        // Keep the opt-in synchronous and thread-local. Do not change the
        // login job or enable downloads for unrelated work on this thread.
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(kind, scope)
        let changed = previous >= 0 && previous != IOPOL_MATERIALIZE_DATALESS_FILES_ON
            && setiopolicy_np(kind, scope, IOPOL_MATERIALIZE_DATALESS_FILES_ON) == 0
        defer { if changed { _ = setiopolicy_np(kind, scope, previous) } }

        var folder = location
        folder.removeAllCachedResourceValues()
        _ = try Storage.directory(folder.deletingLastPathComponent())
        do { _ = try Storage.directory(folder) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        if try isDataless(folder) {
            // Still enumerate if the provider rejects a folder download.
            try? request(folder)
        }
        return try Storage.fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    }

    func needsDownload(_ url: URL) throws -> Bool {
        try Storage.regular(url)
        if try url.pathExtension == "icloud" || isDataless(url) { return true }
        return try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            .ubiquitousItemDownloadingStatus == .notDownloaded
    }
}

struct Receiver {
    let base: URL
    let cloud: URL
    let secret: Parcel.RecipientIdentity

    static func local(_ root:URL) throws -> Receiver {
        guard StewardConfiguration.paired else { throw ParcelIssue.key }
        let key = StewardConfiguration.support.appendingPathComponent("receiver.key")
        try Storage.regular(key)
        let secret = try Parcel.RecipientIdentity(rawRepresentation:Data(contentsOf:key))
        guard secret.publicKey.rawRepresentation == Parcel.recipient?.rawRepresentation else { throw ParcelIssue.key }
        guard let container = StewardConfiguration.documents() else { throw ParcelIssue.unavailable }
        let cloud = container.appendingPathComponent("StewardInbox")
        return Receiver(base:root,cloud:cloud,secret:secret)
    }

    func archive(_ url:URL) throws -> Archived {
        let filename = url.deletingPathExtension().lastPathComponent
        guard let id = UUID(uuidString:filename), id.uuidString == filename, url.pathExtension == "parcel" else { throw ParcelIssue.invalid }
        let inbox = try Storage.directory(base.appendingPathComponent("收件箱"),create:true)
        let stage = try Storage.directory(inbox.appendingPathComponent(".接收-"+UUID().uuidString),create:true)
        defer { try? Storage.fm.removeItem(at:stage) }
        let temp = stage.appendingPathComponent("bytes")
        let card = try Parcel.unpack(url,into:temp,secret:secret,id:id)
        let category = try Storage.directory(inbox.appendingPathComponent(card.shelf.rawValue),create:true)
        let dir = category.appendingPathComponent(filename)
        let item = Archived(card:card,folder:dir)
        if !Storage.fm.fileExists(atPath:dir.path) {
            try Storage.fm.moveItem(at:temp,to:stage.appendingPathComponent(card.file))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
            try Storage.write(encoder.encode(card),stage.appendingPathComponent("manifest.json"))
            try Storage.fm.moveItem(at:stage,to:dir)
        }
        _ = try Storage.directory(dir)
        guard try Storage.read(dir.appendingPathComponent("manifest.json"),as:Card.self) == card,
              try Storage.digest(item.original) == card.sha256 else { throw ParcelIssue.conflict }
        if card.shelf == .health {
            var dest = base
            for part in ["Vita","private-data","inbox","manual"] { dest = try Storage.directory(dest.appendingPathComponent(part)) }
            let folder = try Storage.directory(dest.appendingPathComponent("归集-"+filename),create:true)
            let copy = folder.appendingPathComponent(card.file)
            if !Storage.fm.fileExists(atPath:copy.path) {
                let stage = folder.appendingPathComponent("."+UUID().uuidString)
                defer { try? Storage.fm.removeItem(at:stage) }
                try Storage.fm.copyItem(at:item.original,to:stage)
                try Storage.fm.moveItem(at:stage,to:copy)
            }
            guard try Storage.digest(copy) == card.sha256 else { throw ParcelIssue.conflict }
        }
        let ack = Receipt(id:id,challenge:card.challenge,at:Date())
        let address = cloud.appendingPathComponent(filename+".receipt")
        try Storage.write(JSONEncoder().encode(ack),address)
        guard try Storage.read(address,as:Receipt.self).matches(card) else { throw ParcelIssue.invalid }
        return item
    }
    func receive(downloads: InboxDownloads = InboxDownloads()) throws -> (received:Int,waiting:Int,failed:Int) {
        _ = try Storage.directory(base)
        let urls = try downloads.entries(in: cloud)
        var stats = (received:0,waiting:0,failed:0)
        for url in urls where url.pathExtension == "parcel" || url.lastPathComponent.hasSuffix(".parcel.icloud") {
            do {
                if try downloads.needsDownload(url) {
                    try downloads.request(url)
                    stats.waiting += 1
                    continue
                }
                var error:NSError?, problem:Error?
                NSFileCoordinator().coordinate(writingItemAt:url,options:.forDeleting,error:&error) { file in
                    do {
                        _ = try archive(file)
                        // Only remove this encrypted transport copy after rereading local bytes and the receipt.
                        try Storage.fm.removeItem(at:file)
                    } catch { problem = error }
                }
                if problem != nil || error != nil { stats.failed += 1 } else { stats.received += 1 }
            } catch { stats.failed += 1 }
        }
        return stats
    }
    static func list(_ root:URL) throws -> [Archived] {
        var items = [Archived]()
        let inbox = root.appendingPathComponent("收件箱")
        guard Storage.fm.fileExists(atPath:inbox.path) else { return [] }
        _ = try Storage.directory(inbox)
        for shelf in Shelf.allCases {
            let folder = inbox.appendingPathComponent(shelf.rawValue)
            guard Storage.fm.fileExists(atPath:folder.path) else { continue }
            let children = try Storage.fm.contentsOfDirectory(at:Storage.directory(folder),includingPropertiesForKeys:nil)
            for dir in children where UUID(uuidString:dir.lastPathComponent) != nil {
                let item = try Storage.read(try Storage.directory(dir).appendingPathComponent("manifest.json"),as:Card.self)
                guard item.id.uuidString == dir.lastPathComponent, item.shelf == shelf else { throw ParcelIssue.conflict }
                items.append(Archived(card:item,folder:dir))
            }
        }
        return items.sorted { $0.card.created > $1.card.created }
    }
}
