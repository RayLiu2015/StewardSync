import Foundation
import CryptoKit

// Local, one-time handoff between the two existing iPhone sandboxes.
// The packet is delivered only to this app's Library through a paired developer connection.
enum Transfer {
    struct Check: Codable, Equatable {
        let archive:String
        let originals:Int
        let verified:String
        let preferences:Int
    }
    static func digest(_ bytes:Data) -> String { Storage.hex(SHA256.hash(data:bytes)) }
    static func apply(packet:URL, support:URL, defaults:UserDefaults, validate:(Data)throws->Void) throws -> Check {
        try Storage.regular(packet)
        let input = try Data(contentsOf:packet,options:.mappedIfSafe)
        guard let fields = try PropertyListSerialization.propertyList(from:input,format:nil) as? [String:Any],
              let index = fields["index"] as? Data, let hashes = fields["files"] as? [String:Data],
              let prefs = fields["preferences"] as? [String:Any], let expected = fields["sha256"] as? String,
              !hashes.isEmpty, digest(index) == expected else { throw ParcelIssue.invalid }
        try validate(index)
        for key in prefs.keys {
            guard ["bridge.","archive.","vita."].contains(where:{ key.hasPrefix($0) }),
                  key != "bridge.permissionRequested" else { throw ParcelIssue.invalid }
        }
        let target = support.appendingPathComponent("VitaArchive")
        let staging = support.appendingPathComponent(".vita-"+UUID().uuidString)
        let proof = support.appendingPathComponent("StewardTransfer.json")
        let ids = hashes.keys.sorted()
        let fm = Storage.fm
        if !fm.fileExists(atPath:target.path) {
            var tmp = try Storage.directory(staging,create:true)
            defer { try? fm.removeItem(at:tmp) }
            #if os(iOS)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try tmp.setResourceValues(values)
            try fm.setAttributes([.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication],ofItemAtPath:tmp.path)
            #endif
            let originals = try Storage.directory(tmp.appendingPathComponent("originals"),create:true)
            for id in ids {
                guard let bytes = hashes[id], digest(bytes) == id else { throw ParcelIssue.invalid }
                let url = originals.appendingPathComponent(id)
                #if os(iOS)
                try bytes.write(to:url,options:[.withoutOverwriting,.completeFileProtectionUntilFirstUserAuthentication])
                #else
                try bytes.write(to:url,options:.withoutOverwriting)
                #endif
            }
            try Storage.write(index,tmp.appendingPathComponent("archive.json"))
            try fm.moveItem(at:tmp,to:target)
        }
        // Never merge into, empty or replace an independently edited destination.
        _ = try Storage.directory(target)
        let originals = try Storage.directory(target.appendingPathComponent("originals"))
        guard try Storage.digest(target.appendingPathComponent("archive.json")) == expected,
              try fm.contentsOfDirectory(atPath:originals.path).sorted() == ids else { throw ParcelIssue.conflict }
        for id in ids {
            guard id.count == 64, try Storage.digest(originals.appendingPathComponent(id)) == id else { throw ParcelIssue.conflict }
        }
        for (key,value) in prefs { defaults.set(value,forKey:key) }
        defaults.set(false,forKey:"bridge.permissionRequested")
        for (key,value) in prefs {
            guard let stored = defaults.object(forKey:key) as? NSObject,stored.isEqual(value) else { throw ParcelIssue.conflict }
        }
        let check = Check(archive:expected,originals:ids.count,verified:digest(Data(ids.joined().utf8)),preferences:prefs.count)
        try Storage.write(JSONEncoder().encode(check),proof)
        guard try Storage.read(proof,as:Check.self) == check else { throw ParcelIssue.conflict }
        try fm.removeItem(at:packet)
        return check
    }
}
