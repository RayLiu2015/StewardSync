#if os(macOS)
import AVFoundation
import Foundation
import XCTest
@testable import WristCore

private final class TemporaryVoiceVault: VoiceVault, @unchecked Sendable {
    // Accessed through the test matcher actor exclusively.
    private var entry: VoiceProfile?
    func load() throws -> VoiceProfile? { entry }
    func save(_ value: VoiceProfile, replacing: Bool) throws {
        if entry != nil && !replacing { throw VoiceIssue.alreadyEnrolled }
        entry = value
    }
    func remove() throws { entry = nil }
}

final class SpeakerTests: XCTestCase {
    private var base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath:base.path) { try FileManager.default.removeItem(at:base) }
    }

    private func capture(_ values: [Float], rate: Int = 16000, session: Session = Session()) throws -> (Archive,Session,[Clip]) {
        let store = try Archive(base.appendingPathComponent(UUID().uuidString))
        let capture = try Slicer(store:store,session:session)
        try values.withUnsafeBufferPointer { try capture.ingest($0,rate:rate) }
        try capture.finish()
        return (store,capture.session,store.clips(session.id))
    }

    private func observation(_ score: Float, ms: Int = 3400, channel: Int = 1, start: Int = 0) -> VoiceObservation {
        var v = [Float](repeating:0,count:256)
        v[0] = score
        v[1] = sqrt(1-score*score)
        return VoiceObservation(startMS:start,endMS:start+ms,channel:channel,vector:v)
    }

    func testUncertainShortAndOverlappingSpeechNotAssigned() throws {
        let p = try VoiceProfile([[observation(1)],[observation(1,channel:2)]])
        XCTAssertEqual(p.label(observation(0.87)),.me)
        XCTAssertEqual(p.label(observation(0.03)),.other)
        XCTAssertEqual(p.label(observation(0.4)),.unknown)
        XCTAssertEqual(p.label(observation(0.56,ms:1600)),.unknown)
        XCTAssertEqual(p.label(observation(1,ms:420)),.unknown)
        XCTAssertEqual(p.label(observation(1,channel:-1)),.unknown)
        XCTAssertEqual(p.label(observation(.nan)),.unknown)
        let conflicts = p.classify([observation(0.93),observation(0.87,channel:2,start:3500)])
        XCTAssertEqual(conflicts.map(\.label),[.unknown,.unknown])
    }

    func testReferenceConsistencyAndFutureScope() throws {
        let before = Session(started:Date().addingTimeInterval(-500))
        let p = try VoiceProfile([[observation(1)],[observation(0.92,channel:2)]])
        XCTAssertFalse(p.info.applies(to:before))
        XCTAssertTrue(p.info.applies(to:Session(started:p.info.createdAt.addingTimeInterval(1))))
        XCTAssertThrowsError(try VoiceProfile([[observation(1)]]))
        XCTAssertThrowsError(try VoiceProfile([[observation(1)],[observation(0.02)]]))
        XCTAssertThrowsError(try VoiceProfile([[observation(1),observation(1,channel:2)]]))
        XCTAssertThrowsError(try VoiceProfile([[observation(1),observation(1),observation(1,channel:-1)]]))
        XCTAssertEqual(try JSONDecoder().decode(VoiceProfile.self,from:JSONEncoder().encode(p)),p)
    }

    func testRangesPreserveAllTextAndHandlePauses() throws {
        let (_,_,clips) = try capture([Float](repeating:0.02,count:12*16000))
        let clip = clips[1]
        let text = "上午好。 好！"
        let words:[TimedTranscript.Word] = [
            .init(text:" 上午好",startMS:10,endMS:1600), .init(text:"。 ",startMS:nil,endMS:nil),
            .init(text:"好",startMS:2150,endMS:3500),.init(text:"！\n",startMS:nil,endMS:nil)]
        let spans = [VoiceSpan(0,1680,.me),VoiceSpan(1770,2100,.unknown),VoiceSpan(2110,3700,.other)]
        let turns = SpeakerAlignment.align(text,clip:clip,words:words,spans:spans)
        XCTAssertEqual(turns.map(\.speaker),[.me,.other])
        XCTAssertEqual(turns.map(\.text).joined(),text)
        XCTAssertEqual(turns.map(\.startMS),[8010,10150])
        XCTAssertEqual(SpeakerAlignment.align("手动校订",clip:clip,words:words,spans:spans).map(\.speaker),[.unknown])
        XCTAssertEqual(SpeakerAlignment.align(text,clip:clip,words:[],spans:[VoiceSpan(500,3000,.other)]).first?.speaker,.other)
        XCTAssertTrue(SpeakerAlignment.align("",clip:clip,words:words,spans:spans).isEmpty)
        XCTAssertEqual(SpeakerAlignment.align("抢话",clip:clip,words:[.init(text:"抢话",startMS:1620,endMS:2240)],
                                               spans:spans).first?.speaker,.unknown)
    }

    func testOldTranscriptAndManualCorrectionsAreStable() throws {
        let (_,_,clips) = try capture([Float](repeating:0.02,count:16000*4))
        let clip = clips[0]
        var j = Journal()
        j.ingest("你好，早。",clip:clip)
        let old = try JSONEncoder().encode(j)
        XCTAssertFalse(String(decoding:old,as:UTF8.self).contains("speakerTurns"))
        j = try JSONDecoder().decode(Journal.self,from:old)
        let first = j.lines[0]
        let turns = [SpeakerTurn(.me,startMS:0,endMS:2000,text:"你好，"),
                     SpeakerTurn(.other,startMS:2000,endMS:3900,text:"早。")]
        XCTAssertTrue(j.annotate(first,turns:turns))
        XCTAssertEqual(j.lines[0].version,2)
        XCTAssertFalse(j.annotate(j.lines[0],turns:turns))
        XCTAssertFalse(j.correctSpeaker(first,at:0,to:.other))
        XCTAssertFalse(j.correctSpeaker(j.lines[0],at:5,to:.me))
        XCTAssertTrue(j.correctSpeaker(j.lines[0],at:0,to:.unknown))
        XCTAssertEqual(j.lines[0].version,3)
        XCTAssertFalse(j.annotate(j.lines[0],turns:turns))
        j.ingest("不能覆盖",clip:clip)
        XCTAssertEqual(j.lines[0].text,first.text)
        XCTAssertEqual(j.lines[0].verifiedTurns?.map(\.speaker),[.unknown,.other])
        XCTAssertEqual(j.lines[0].verifiedTurns?.first?.manual,true)
        j.edit(j.lines[0],"校订过的整段")
        XCTAssertNil(j.lines[0].verifiedTurns)
        XCTAssertTrue(j.correctSpeaker(j.lines[0],at:0,to:.other))
        XCTAssertEqual(j.lines[0].text,"校订过的整段")
        XCTAssertTrue(j.lines[0].edited)
        XCTAssertEqual(j.lines[0].origin,"手动修改")
    }

    func testMalformedTurnsAreIgnored() throws {
        let (_,_,clips) = try capture([Float](repeating:0.02,count:16000*4))
        var event = Event(.transcript,"前后",clips[0])
        for invalid in [
            [SpeakerTurn(.me,startMS:0,endMS:4001,text:"前后")],
            [SpeakerTurn(.other,startMS:0,endMS:3900,text:"另一段")],
            [SpeakerTurn(.me,startMS:0,endMS:3000,text:"前"),SpeakerTurn(.other,startMS:2000,endMS:4000,text:"后")],
            []
        ] {
            event.speakerTurns = invalid
            XCTAssertNil(event.verifiedTurns)
        }
    }

    func testVoiceMetadataSurvivesReopenFeedAndAudioExpiry() async throws {
        let (store,session,clips) = try capture([Float](repeating:0.02,count:16000*4))
        let id = session.id, clip = clips[0]
        let feed = Feed(base:base.appendingPathComponent("export"))
        var j = Journal()
        j.ingest("第一句。第二句。",clip:clip)
        let before = try feed.write(session,journal:j,archive:store,audio:true)
        let events = feed.folder(id).appendingPathComponent("events.jsonl")
        let initial = try Data(contentsOf:events)
        j.edit(j.lines[0],"甲。乙。")
        let turns = [SpeakerTurn(.me,startMS:0,endMS:1800,text:"甲。"),
                     SpeakerTurn(.other,startMS:2000,endMS:4000,text:"乙。")]
        XCTAssertTrue(j.annotate(j.lines[0],turns:turns))
        XCTAssertTrue(j.lines[0].edited)
        let bytes = try JSONEncoder().encode(j.sourceOnly())
        let restored = try JSONDecoder().decode(Journal.self,from:bytes)
        XCTAssertEqual(restored.lines[0].verifiedTurns,turns)
        let after = try feed.write(session,journal:restored,archive:store,audio:true)
        XCTAssertEqual(after.eventCount,before.eventCount+1)
        let log = try Data(contentsOf:events)
        XCTAssertTrue(log.starts(with:initial))
        let md = feed.folder(id).appendingPathComponent("transcript.md")
        let exported = try String(contentsOf:md,encoding:.utf8)
        XCTAssertTrue(exported.contains("**我**　甲。"))
        XCTAssertTrue(exported.contains("**其他人**　乙。"))
        for key in ["vector","center","examples","embedding","speechMS","voiceProfile"] {
            XCTAssertFalse(String(decoding:bytes+log,as:UTF8.self).contains(key))
        }
        try bytes.write(to:store.folder(id).appendingPathComponent("journal.json"))
        for marker in ["lan","transcribed"] { try Data().write(to:store.folder(id).appendingPathComponent(marker)) }
        let pending = store.folder(id).appendingPathComponent("pending-speakers")
        try Data().write(to:pending)
        let postponed = try await store.retireAudio(session,feed:feed,output:true,cloud:nil,device:UUID(),
                                                    now:Date().addingTimeInterval(40*86400))
        XCTAssertFalse(postponed)
        XCTAssertFalse(store.audioExpired(id))
        try FileManager.default.removeItem(at:pending)
        let ok = try await store.retireAudio(session,feed:feed,output:true,cloud:nil,device:UUID(),
                                             now:Date().addingTimeInterval(40*86400))
        XCTAssertTrue(ok)
        XCTAssertTrue(store.audioExpired(id))
        XCTAssertEqual(try String(contentsOf:md,encoding:.utf8),exported)
        XCTAssertEqual(try Data(contentsOf:events),log)
    }

    func testResamplingSilenceAndUnavailableModel() throws {
        let (store,_,clips) = try capture([Float](repeating:0,count:48_000*3),rate:48_000)
        let pcm = try VoiceModel.decode(store.audio(clips[0]),clip:clips[0])
        XCTAssertEqual(pcm.count,48_000,accuracy:100)
        XCTAssertTrue(pcm.allSatisfy { abs($0) < 0.0001 })
        XCTAssertThrowsError(try VoiceModel(directory:base.appendingPathComponent("missing")))
    }
}
#endif
