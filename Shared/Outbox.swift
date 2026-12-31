import Foundation

struct DispatchItem: Codable, Identifiable, Equatable {
    let card: Card
    var sent: Date?
    var confirmed: Date?
    var id: UUID { card.id }
    var state: String { confirmed != nil ? "Mac 已收存" : sent != nil ? "等待 Mac 回执" : "待发送" }
}

struct Outbox {
    let folder: URL
    let recipient: Parcel.Public

    #if os(iOS)
    static func phone() throws -> Outbox {
        guard let container = Storage.fm.containerURL(forSecurityApplicationGroupIdentifier:SharedIntake.groupID),
              let key = Parcel.recipient else { throw ParcelIssue.unavailable }
        var folder = try Storage.directory(container.appendingPathComponent("StewardOutbox"),create:true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        try Storage.fm.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:folder.path)
        return Outbox(folder:folder,recipient:key)
    }
    static func cloud() throws -> URL {
        guard let container = StewardConfiguration.documents() else {
            throw ParcelIssue.unavailable
        }
        return try Storage.directory(container.appendingPathComponent("StewardInbox"),create:true)
    }
    #endif
    func enqueue(_ file:URL, batch:UUID, position:Int, name:String, type:String, memo:String, shelf:Shelf) throws -> DispatchItem {
        let id = UUID(), work = try Storage.directory(folder.appendingPathComponent(".stage-"+id.uuidString),create:true)
        defer { try? Storage.fm.removeItem(at:work) }
        let card = try Parcel.pack(file,into:work.appendingPathComponent("sealed"),recipient:recipient,id:id,batch:batch,
                                   position:position,name:name,type:type,memo:memo,shelf:shelf)
        let item = DispatchItem(card:card)
        try Storage.write(JSONEncoder().encode(item),work.appendingPathComponent("item.json"))
        try Storage.fm.moveItem(at:work,to:folder.appendingPathComponent(id.uuidString))
        return item
    }
    func list() throws -> [DispatchItem] {
        try Storage.fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
            .filter { UUID(uuidString:$0.lastPathComponent) != nil }
            .map { url in
                let item = try Storage.read(try Storage.directory(url).appendingPathComponent("item.json"),as:DispatchItem.self)
                guard item.id.uuidString == url.lastPathComponent else { throw ParcelIssue.invalid }
                return item
            }.sorted { $0.card.created > $1.card.created }
    }
    func deliver(_ id:UUID, to cloud:URL) throws -> DispatchItem {
        let dir = try Storage.directory(folder.appendingPathComponent(id.uuidString))
        let state = dir.appendingPathComponent("item.json"), pending = dir.appendingPathComponent("sealed")
        var item = try Storage.read(state,as:DispatchItem.self)
        guard item.id == id else { throw ParcelIssue.invalid }
        if item.confirmed != nil { return item }
        let receipt = cloud.appendingPathComponent(id.uuidString+".receipt")
        let target = cloud.appendingPathComponent(id.uuidString+".parcel")
        #if os(iOS)
        try? Storage.fm.startDownloadingUbiquitousItem(at:receipt)
        #endif
        if let ack = try? Storage.read(receipt,as:Receipt.self), ack.matches(item.card) {
            item.confirmed = ack.at
            try Storage.write(JSONEncoder().encode(item),state)
            try? Storage.fm.removeItem(at:pending)
            return item
        }
        try Storage.regular(pending)
        if !Storage.fm.fileExists(atPath:target.path) || (item.sent.map { Date().timeIntervalSince($0) > 3600 } ?? false) {
            let stage = cloud.appendingPathComponent(".sending-"+UUID().uuidString)
            defer { try? Storage.fm.removeItem(at:stage) }
            try Storage.fm.copyItem(at:pending,to:stage)
            var issue:NSError?, problem:Error?
            NSFileCoordinator().coordinate(writingItemAt:target,options:.forReplacing,error:&issue) { destination in
                do {
                    if Storage.fm.fileExists(atPath:destination.path) {
                        _ = try Storage.fm.replaceItemAt(destination,withItemAt:stage)
                    } else { try Storage.fm.moveItem(at:stage,to:destination) }
                } catch { problem = error }
            }
            if let problem { throw problem }
            if let issue { throw issue }
            item.sent = Date()
            try Storage.write(JSONEncoder().encode(item),state)
        }
        return item
    }
}
