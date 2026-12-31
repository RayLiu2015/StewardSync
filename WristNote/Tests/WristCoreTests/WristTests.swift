import CryptoKit
import XCTest
import AVFoundation
@testable import WristCore

final class WristTests: XCTestCase {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at:dir) }

    func build(_ n:Int = 17611,sec:Int = 1) throws -> (Archive,Slicer,[Clip]) {
        let store = try Archive(dir.appendingPathComponent(UUID().uuidString))
        let slicer = try Slicer(store:store,seconds:sec)
        let samples = (0..<n).map { Float(sin(Double($0)*0.055)*0.1) }
        try samples.withUnsafeBufferPointer { try slicer.ingest($0,rate:16000) }
        try slicer.finish(); try slicer.finish()
        return (store,slicer,store.clips(slicer.session.id))
    }
    func testSampleBoundaryAndTail() throws {
        let (a,s,c) = try build(16000*16+187,sec:8)
        XCTAssertEqual(c.map(\.frames),[128000,128000,187])
        XCTAssertEqual(c.map(\.startSample),[0,128000,256000])
        XCTAssertTrue(s.session.complete(c))
        for part in c { try a.verify(part,a.audio(part)) }
        XCTAssertThrowsError(try [0.0 as Float].withUnsafeBufferPointer { try s.ingest($0,rate:16000) })
    }
    func testInterruptionAndMark() throws {
        let a = try Archive(dir)
        let s = try Slicer(store:a)
        let block = [Float](repeating:0.2,count:8000)
        try block.withUnsafeBufferPointer { try s.ingest($0,rate:16000) }
        try s.gap(4100,reason:"暂停"); try s.mark()
        try block.withUnsafeBufferPointer { try s.ingest($0,rate:16000) }
        try s.finish()
        XCTAssertEqual(s.session.marks,[4600]); XCTAssertEqual(s.maxGap,4100)
        XCTAssertEqual(a.clips(s.session.id).map(\.startMS),[0,4600]); XCTAssertEqual(s.frames,16000)
    }
    func testOutOfOrderDuplicatesAndDeletion() throws {
        let (a,s,c) = try build()
        let b = try Archive(dir.appendingPathComponent("b"))
        try b.save(s.session)
        try b.receive(c[1],from:a.audio(c[1])); try b.receive(c[1],from:a.audio(c[1]))
        XCTAssertEqual(s.session.missing(b.clips(s.session.id)),[0])
        XCTAssertFalse(s.session.complete(b.clips(s.session.id)))
        try b.receive(c[0],from:a.audio(c[0]))
        XCTAssertTrue(s.session.complete(b.clips(s.session.id)))
        try b.remove(s.session.id)
        XCTAssertThrowsError(try b.receive(c[0],from:a.audio(c[0])))
        XCTAssertThrowsError(try b.save(s.session))
        XCTAssertNil(b.session(s.session.id))
    }
    func testCorruptionAndCrashRecovery() throws {
        let (a,s,c) = try build()
        let orphan = a.folder(s.session.id).appendingPathComponent(".writing-orphan")
        try FileManager.default.moveItem(at:a.target(c[0]),to:orphan)
        XCTAssertEqual(a.recover(),0)
        XCTAssertEqual(a.clips(s.session.id),c)
        try Data([0]).write(to:a.audio(c[1]))
        XCTAssertEqual(a.recover(),1); XCTAssertEqual(s.session.missing(a.clips(s.session.id)),[1])
    }
    func testQuarantine() throws {
        let (a,s,c) = try build()
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(c[1])) as? [String:Any])
        fields["sequence"] = 0
        let wrong = try JSONDecoder().decode(Clip.self,from:JSONSerialization.data(withJSONObject:fields))
        XCTAssertThrowsError(try a.receive(wrong,from:a.audio(c[1]))) { XCTAssertEqual($0 as? Failure,.conflict) }
        XCTAssertEqual(a.clips(s.session.id),c)
        XCTAssertTrue(a.files(a.folder(s.session.id)).contains { $0.lastPathComponent.hasPrefix("conflict-") })
    }
    func testMinuteGateAndBackfill() throws {
        let time = Date()
        var gate = BatchPolicy(start:time)
        XCTAssertFalse(gate.due(time.addingTimeInterval(59)))
        XCTAssertTrue(gate.due(time.addingTimeInterval(60)))
        XCTAssertFalse(gate.due(time.addingTimeInterval(61)))
        XCTAssertTrue(gate.due(time.addingTimeInterval(62),force:true))
        let (_,_,c) = try build(16000*9)
        XCTAssertEqual(BatchPolicy.order(c).prefix(4).map(\.sequence),[8,7,6,0])
    }
    func testEditAndFeedRevision() throws {
        let (a,s,c) = try build()
        let f = Feed(base:dir.appendingPathComponent("export"))
        var j = Journal()
        j.ingest("提醒我去取快递",clip:c[0])
        try f.write(s.session,journal:j,archive:a,audio:false)
        XCTAssertEqual(j.entries.map(\.type),[.transcript])
        let task = try XCTUnwrap(j.entries.first)
        j.edit(task,"手动保留")
        j.ingest("提醒我去取快递",clip:c[0])
        XCTAssertEqual(j.entries.last?.text,"手动保留")
        for _ in 0..<2 { try f.write(s.session,journal:j,archive:a,audio:true) }
        let folder = f.folder(s.session.id)
        XCTAssertEqual(try Data(contentsOf:folder.appendingPathComponent("events.jsonl")).split(separator:10).count,2)
        XCTAssertTrue(FileManager.default.fileExists(atPath:folder.appendingPathComponent("audio.json").path))
        try f.remove(s.session.id)
    }
    func testRejectUntrustedPairingHost() throws {
        XCTAssertThrowsError(try Pair(code:"8.8.8.8/"+String(repeating:"0",count:32)+"/"+String(repeating:"a",count:32)))
    }
    func testOwnershipABA() throws {
        let old = Lease(device:UUID(),epoch:1)
        let other = old.handoff(UUID())
        let back = other.handoff(old.device)
        XCTAssertThrowsError(try other.require(old)); XCTAssertThrowsError(try back.require(old))
        try back.require(back)
    }
    func testEnrollmentSealedToOneWatch() throws {
        let original = Enrollment(code:"synthetic", received:["demo":["one","two"]])
        let watch = Curve25519.KeyAgreement.PrivateKey()
        let data = try original.seal(to:watch.publicKey.rawRepresentation)
        let restored = try Enrollment.open(data, using:watch)
        XCTAssertEqual(restored.code, original.code)
        XCTAssertEqual(restored.received, original.received)
        XCTAssertThrowsError(try Enrollment.open(data, using:Curve25519.KeyAgreement.PrivateKey()))
        var corrupt = data
        corrupt[corrupt.count - 1] ^= 1
        XCTAssertThrowsError(try Enrollment.open(corrupt, using:watch))
    }

    func testEnrollmentOnlyAcknowledgesVerifiedLocalClips() throws {
        let (archive, slicer, clips) = try build()
        let pair = try Pair(code:"127.0.0.1/"+String(repeating:"a",count:32)+"/"+String(repeating:"b",count:32))
        let id = slicer.session.id
        let route = archive.folder(id).appendingPathComponent("route")
        for other in ["cloud", "direct-another-mac"] {
            try other.write(to:route,atomically:true,encoding:.utf8)
            try pair.adoptLocalSessions(in:archive,received:[id.uuidString:clips.map(\.sha256)])
            XCTAssertEqual(try String(contentsOf:route,encoding:.utf8), other)
            XCTAssertFalse(archive.has(clips[0],"direct"))
        }
        try "local".write(to:route,atomically:true,encoding:.utf8)
        let receipts = [id.uuidString:[clips[0].sha256,"wrong-hash"]]
        for _ in 0..<2 { try pair.adoptLocalSessions(in:archive,received:receipts) }
        XCTAssertEqual(try String(contentsOf:route,encoding:.utf8), pair.route)
        XCTAssertTrue(archive.has(clips[0],"direct"))
        XCTAssertFalse(archive.has(clips[1],"direct"))
        XCTAssertTrue(slicer.session.complete(archive.clips(id)))
    }

    func testLoopbackHTTPS() async throws {
        let (a,s,c) = try build()
        let dest = try Archive(dir.appendingPathComponent("dest"))
        let service = dir.appendingPathComponent("receiver")
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
        let script = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/receiver.py")
        p.arguments = [script.path,"--test",service.path,"--listen","127.0.0.1"]
        p.standardOutput = pipe
        try p.run()
        defer { if p.isRunning { p.terminate() }; p.waitUntilExit() }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self).split(whereSeparator:\.isWhitespace)
        guard line.count == 2,let port = Int(line[1]) else { XCTFail("receiver failed"); return }
        let pair = try Pair(code:String(line[0]))
        try pair.route.write(to:a.folder(s.session.id).appendingPathComponent("route"),atomically:true,encoding:.utf8)
        let sender = Direct(store:a,pair:pair,port:port)
        let count = try await sender.upload()
        XCTAssertEqual(count,0)
        let inbox = service.appendingPathComponent("inbox")
        XCTAssertEqual(try InboxFiles.ingest(into:dest,from:inbox),3)
        XCTAssertTrue(s.session.complete(dest.clips(s.session.id)))
        try FileManager.default.removeItem(at:a.target(c[0]).appendingPathComponent("direct"))
        _ = try await sender.upload()
        XCTAssertEqual(try InboxFiles.ingest(into:dest,from:inbox),1)
        XCTAssertEqual(dest.clips(s.session.id),c)
        let bad = try Pair(code:"127.0.0.1/"+String(repeating:"f",count:32)+"/"+String(repeating:"e",count:32))
        try bad.route.write(to:a.folder(s.session.id).appendingPathComponent("route"),atomically:true,encoding:.utf8)
        try FileManager.default.removeItem(at:a.target(c[0]).appendingPathComponent("direct"))
        do { _ = try await Direct(store:a,pair:bad,port:port).upload(); XCTFail("untrusted certificate accepted") } catch {}
        XCTAssertFalse(a.has(c[0],"direct"))
    }

    func testFiveMinuteGapBackfillsWhileNewestArrivesFirst() throws {
        let source = try Archive(dir.appendingPathComponent("sender"))
        let dest = try Archive(dir.appendingPathComponent("receiver"))
        let s = try Slicer(store:source)
        let block = [Float](repeating:0.01,count:16000*8)
        for _ in 0..<39 { try block.withUnsafeBufferPointer { try s.ingest($0,rate:16000) } }
        let live = s.session
        let pending = BatchPolicy.order(source.clips(live.id))
        XCTAssertEqual(pending.first?.sequence,38)
        XCTAssertEqual(pending[3].sequence,0)
        for c in pending.prefix(4) { try dest.receive(c,from:source.audio(c)) }
        try dest.save(live)
        XCTAssertEqual(live.missing(dest.clips(live.id)).count,35)
        try s.finish(); try dest.save(s.session)
        XCTAssertFalse(s.session.complete(dest.clips(live.id)))
        for c in pending.dropFirst(4) { try dest.receive(c,from:source.audio(c)) }
        XCTAssertTrue(s.session.complete(dest.clips(live.id)))
    }
    func testSilenceIsNotText() async throws {
        let a = try Archive(dir)
        let s = try Slicer(store:a)
        try [Float](repeating:0,count:16000).withUnsafeBufferPointer { try s.ingest($0,rate:16000) }
        try s.finish()
        let c = try XCTUnwrap(a.clips(s.session.id).first)
        let text = try await Mandarin().transcribe(a.audio(c))
        XCTAssertEqual(text,"")
    }
    func testAgentReceivesSourceOnlyEvenWithOldNotes() throws {
        let (a,s,c) = try build()
        let f = Feed(base:dir.appendingPathComponent("feed"))
        var j = Journal()
        j.ingest("请帮我安排明天的会议",clip:c[0])
        j.put(Event(.task,"旧任务",c[0]))
        j.put(Event(.answer,"旧回答",c[0]))
        j.put(Event(.draft,"旧草稿",c[0]))
        j.put(Event(.mark,"手动标记",c[0]))
        let m = try f.write(s.session,journal:j,archive:a,audio:false)
        XCTAssertEqual(m.eventCount,2)
        XCTAssertEqual(m.pendingTranscription,[1])
        XCTAssertTrue(m.complete)
        XCTAssertTrue(m.stopped)
        XCTAssertFalse(m.synthetic)
        XCTAssertFalse(m.includesAudio)
        let folder = f.folder(s.session.id)
        for file in ["events.jsonl","notes.md","transcript.md"] {
            let text = try String(contentsOf:folder.appendingPathComponent(file),encoding:.utf8)
            XCTAssertFalse(text.contains("旧"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath:folder.appendingPathComponent("audio").path))
        XCTAssertEqual(f.manifest(s.session.id)?.eventCount,2)
    }

    func testDemoCannotContaminateRealFeed() throws {
        let (a,s,_) = try build()
        let f = Feed(base:dir.appendingPathComponent("real"))
        let demo = Feed(base:dir.appendingPathComponent("demo"),synthetic:true)
        XCTAssertThrowsError(try demo.write(s.session,journal:Journal(),archive:a,audio:true))
        try Data().write(to:a.folder(s.session.id).appendingPathComponent("synthetic"))
        XCTAssertThrowsError(try f.write(s.session,journal:Journal(),archive:a,audio:false))
        _ = try demo.write(s.session,journal:Journal(),archive:a,audio:true)
        XCTAssertTrue(demo.manifest(s.session.id)?.synthetic == true)
        XCTAssertNil(f.manifest(s.session.id))
    }

    func testAgentCanReadBeforeStopAndBackfill() throws {
        let (a,s,c) = try build()
        let dest = try Archive(dir.appendingPathComponent("dest"))
        let f = Feed(base:dir.appendingPathComponent("feed"))
        var j = Journal()
        let live = Session(id:s.session.id,source:s.session.source,started:s.session.started)
        try dest.save(live)
        try dest.receive(c[1],from:a.audio(c[1]))
        let incoming = try f.write(live,journal:j,archive:dest,audio:true)
        XCTAssertFalse(incoming.stopped)
        XCTAssertEqual(incoming.pendingTranscription,[1])
        XCTAssertEqual(incoming.missing,[0])
        XCTAssertTrue(incoming.includesAudio)
        j.ingest("第二段",clip:c[1])
        let partial = try f.write(s.session,journal:j,archive:dest,audio:true)
        XCTAssertTrue(partial.stopped)
        XCTAssertFalse(partial.complete)
        let file = f.folder(live.id).appendingPathComponent("events.jsonl")
        let prefix = try Data(contentsOf:file)
        try dest.receive(c[0],from:a.audio(c[0]))
        j.ingest("补回第一段",clip:c[0])
        let complete = try f.write(s.session,journal:j,archive:dest,audio:false)
        XCTAssertEqual(complete.eventCount,2)
        XCTAssertTrue(complete.complete)
        XCTAssertTrue(complete.pendingTranscription.isEmpty)
        XCTAssertTrue(try Data(contentsOf:file).starts(with:prefix))
        XCTAssertFalse(FileManager.default.fileExists(atPath:f.folder(live.id).appendingPathComponent("audio.json").path))
    }

    func testWorkspaceFeedAndIndependentReader() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(Feed().base.path,home.appendingPathComponent("Library/Application Support/StewardSyncOpen/Workspace/AgentFeed").path)
        XCTAssertEqual(Feed(synthetic:true).base.path,Archive.base.appendingPathComponent("DemoFeed").path)

        // Exercise the production route with an isolated HOME. Nothing enters the live feed.
        let archive = try Archive(dir.appendingPathComponent("input"))
        let slicer = try Slicer(store:archive)
        let samples = (0..<16000).map { Float(sin(Double($0)*0.025) * 0.2) }
        try samples.withUnsafeBufferPointer { try slicer.ingest($0,rate:16000) }
        try slicer.mark()
        try slicer.finish()
        let s = slicer.session
        let clip = try XCTUnwrap(archive.clips(s.id).first)
        let feed = Feed(base:Feed.workspaceBase(home:dir))
        var journal = Journal()
        journal.ingest("同步测试",clip:clip)
        journal.put(Event(.mark,"重点",clip,origin:"手表标记",suffix:"-1000"))
        try feed.write(s,journal:journal,archive:archive,audio:true)

        let folder = dir.appendingPathComponent("Library/Application Support/StewardSyncOpen/Workspace/AgentFeed/sessions/").appendingPathComponent(s.id.uuidString)
        let index = try JSONDecoder().decode([[String:String]].self,from:Data(contentsOf:folder.appendingPathComponent("audio.json")))
        let item = try XCTUnwrap(index.first)
        let bytes = try Data(contentsOf:folder.appendingPathComponent(try XCTUnwrap(item["path"])))
        XCTAssertEqual(digest(bytes),clip.sha256)
        XCTAssertEqual(item["startMS"],"0")
        XCTAssertEqual(item["endMS"],"1000")
        XCTAssertTrue(try String(contentsOf:folder.appendingPathComponent("transcript.md"),encoding:.utf8).contains("同步测试"))
        XCTAssertTrue(try String(contentsOf:folder.appendingPathComponent("notes.md"),encoding:.utf8).contains("00:01"))

        let tool = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/agent_feed.py")
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
        process.arguments = [tool.path,"read",s.id.uuidString,"--offset","0"]
        process.environment = ["HOME":dir.path, "PATH":"/usr/bin:/bin"]
        process.currentDirectoryURL = dir
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus,0)
        struct Page:Decodable { let manifest:FeedManifest; let events:[Event]; let nextOffset:Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let page = try decoder.decode(Page.self,from:data)
        XCTAssertEqual(page.manifest.marksMS,[1000])
        XCTAssertEqual(page.events.map(\.type),[.transcript,.mark])
        XCTAssertEqual(page.events.first?.text,"同步测试")
        XCTAssertEqual(page.nextOffset,2)
    }
}
