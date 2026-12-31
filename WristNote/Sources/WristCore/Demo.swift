#if os(macOS)
import AVFoundation
import Foundation

public struct DemoBatch: Sendable {
    public let clips: [Clip]
    public let stopped: Bool
    public let received: Date
    public let ends: [Int:Date]
    public let session: Session
}
public enum Synthetic {
    static func voice(_ line:String, in dir:URL) throws -> ([Float],Int) {
        let url = dir.appendingPathComponent(UUID().uuidString+".aiff")
        let p = Process()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/say")
        p.arguments = ["-v","Tingting","-r","180","-o",url.path,line]
        try p.run(); p.waitUntilExit()
        let file = try AVAudioFile(forReading:url)
        guard let b = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length)) else { throw Failure.invalid }
        try file.read(into:b)
        return (Array(UnsafeBufferPointer(start:b.floatChannelData![0],count:Int(b.frameLength))),Int(file.processingFormat.sampleRate))
    }
    public static let lines = ["提醒我明天下午三点去取快递。","帮我起草一封邮件，感谢大家今天的帮助。","开会的时候讨论新的计划。","请把刚才的想法整理成清单。","复习第三章，周五之前交两页案例分析。"]
    public static func play(to destination:Archive, seconds:Int = 180, realtime:Bool = true,
                            transport: (@Sendable (Archive,Session) async throws -> Void)? = nil,
                            onBatch:@escaping @Sendable (DemoBatch) -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = try Archive(dir)
        defer { try? FileManager.default.removeItem(at:dir) }
        let voices = try lines.map { try voice($0,in:dir) }
        let rate = voices[0].1
        let slicer = try Slicer(store:source)
        let clock = ContinuousClock.now
        var elapsed = 0, sent = 0
        var ends = [Int:Date]()
        while elapsed < seconds {
            try Task.checkCancellation()
            let size = min(seconds-elapsed,8,60-elapsed%60)
            var block = [Float](repeating:0,count:size*rate)
            if size == 8 {
                let line = voices[min(4,elapsed%60/8)].0
                let n = min(line.count,block.count-rate/4)
                if elapsed%60 < 40 {
                    let start = min(block.count-n,rate/4 + (elapsed/60 * 1301) % rate)
                    block.replaceSubrange(start..<(start+n),with:line.prefix(n))
                    if let i = block.lastIndex(where:{ abs($0) > 0.001 }) {
                        ends[slicer.count] = slicer.session.started.addingTimeInterval(Double(elapsed)+Double(i+1)/Double(rate))
                    }
                }
            }
            elapsed += size
            if realtime { try await Task.sleep(until:clock.advanced(by:.seconds(elapsed)),clock:.continuous) }
            try block.withUnsafeBufferPointer { try slicer.ingest($0,rate:rate) }
            if elapsed == seconds { try slicer.finish() }
            if elapsed%60 == 0 || elapsed == seconds {
                try slicer.seal()
                let batch = Array(source.clips(slicer.session.id).dropFirst(sent))
                if let transport { try await transport(source,slicer.session) }
                else {
                    try destination.save(slicer.session)
                    for c in batch { try destination.receive(c,from:source.audio(c)) }
                }
                sent += batch.count
                onBatch(DemoBatch(clips:batch,stopped:slicer.session.stopped,received:Date(),ends:ends,session:slicer.session))
            }
        }
    }
}
#endif
