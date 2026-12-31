import AVFoundation
import Foundation

// Owned by one serial queue. Input is mono Float32 at the physical input rate.
public final class Slicer {
    public let store: Archive
    public private(set) var session: Session
    public private(set) var saved: Int64 = 0
    public private(set) var count = 0
    public private(set) var maxGap = 0
    public var frames: Int64 { saved + Int64(samples.count) }
    public var savedMS: Int { Int((duration * 1000).rounded()) }
    public var position: Int { offset + Int(((duration + Double(samples.count)/Double(max(1,rate))) * 1000).rounded()) }
    private var duration: Double = 0
    private var samples = [Float]()
    private var rate = 0
    private var offset = 0
    private let seconds, bitrate: Int

    public init(store: Archive, session: Session = Session(), seconds: Int = 8, bitrate: Int = 32_000) throws {
        guard (1...15).contains(seconds), (24_000...48_000).contains(bitrate),
              store.session(session.id) == nil else { throw Failure.invalid }
        self.store = store; self.session = session; self.seconds = seconds; self.bitrate = bitrate
        try store.save(session)
    }
    public func ingest(_ data: UnsafeBufferPointer<Float>, rate hz: Int) throws {
        guard !session.stopped, (8000...96000).contains(hz) else { throw Failure.invalid }
        if rate != hz { try seal(); rate = hz }
        var i = 0
        while i < data.count {
            let n = min(data.count-i,seconds*rate-samples.count)
            samples.append(contentsOf:data[i..<(i+n)])
            i += n
            if samples.count == seconds*rate { try seal() }
        }
    }
    public func gap(_ ms: Int, reason: String) throws {
        try seal()
        guard ms > 0 else { return }
        session.gaps.append(Gap(fromMS:position,toMS:position+ms,reason:reason))
        maxGap = max(ms,maxGap); offset += ms; try update()
    }
    public func mark() throws { session.marks.append(position); try update() }
    func update() throws { session.revision += 1; try store.save(session) }
    public func finish() throws {
        guard !session.stopped else { return }
        try seal()
        session.lastSequence = count-1; session.totalFrames = saved; session.finishedAt = Date()
        try update()
    }
    public func seal() throws {
        guard !samples.isEmpty else { return }
        let dir = try store.stage(session.id)
        let frameCount = AVAudioFrameCount(samples.count)
        guard let format = AVAudioFormat(standardFormatWithSampleRate:Double(rate),channels:1),
              let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:frameCount) else { throw Failure.invalid }
        buffer.frameLength = frameCount
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from:$0.baseAddress!,count:samples.count) }
        func write(aac: Bool) throws -> Clip {
            let url = dir.appendingPathComponent(aac ? "audio.m4a" : "audio.caf")
            var settings: [String:Any] = [AVSampleRateKey: Double(rate), AVNumberOfChannelsKey:1,
                AVFormatIDKey:aac ? kAudioFormatMPEG4AAC : kAudioFormatLinearPCM]
            if aac { settings[AVEncoderBitRateKey] = bitrate }
            else { settings[AVLinearPCMBitDepthKey] = 16; settings[AVLinearPCMIsFloatKey] = false }
            let file = try AVAudioFile(forWriting:url,settings:settings)
            try file.write(from:buffer); file.close()
            let data = try Data(contentsOf:url)
            let start = offset + savedMS
            let c = Clip(version:1, session:session.id, source:session.source, sequence:count, startSample:saved,
                         frames:samples.count, rate:rate, startMS:start, encoding:aac ? "aac-lc" : "pcm16",
                         bitRate:aac ? bitrate : rate*16, bytes:data.count, sha256:digest(data),
                         capturedAt:session.started.addingTimeInterval(Double(start)/1000),sealedAt:Date())
            try store.verify(c,url)
            return c
        }
        let clip: Clip
        do { clip = try write(aac:true) }
        catch {
            try? FileManager.default.removeItem(at:dir.appendingPathComponent("audio.m4a"))
            clip = try write(aac:false)
        }
        try store.commit(clip,dir:dir)
        count += 1; saved += Int64(samples.count); duration += Double(samples.count)/Double(rate)
        samples.removeAll(keepingCapacity:true)
    }
}

public struct BatchPolicy {
    public var interval: TimeInterval
    public private(set) var next: Date
    public init(start: Date, interval: TimeInterval = 60) {
        self.interval = interval; next = start.addingTimeInterval(interval)
    }
    public mutating func due(_ now: Date, force: Bool = false) -> Bool {
        guard force || now >= next else { return false }
        if now >= next { next = now.addingTimeInterval(interval) }
        return true
    }
    // Newest window first, every fourth slot backfills the oldest unacknowledged clip.
    public static func order(_ input: [Clip]) -> [Clip] {
        var work = input.sorted { $0.capturedAt < $1.capturedAt }[...]
        var result = [Clip]()
        while !work.isEmpty { result.append(result.count % 4 == 3 ? work.removeFirst() : work.removeLast()) }
        return result
    }
}
