import AVFoundation
import Foundation
import WristCore

struct Stats {
    var frames: Int64 = 0
    var saved = 0, ms = 0, gap = 0, count = 0, marks = 0
    var firstMS = 0
    var issue: String?
}

// Only this queue owns the slicer. No network or model call runs on it.
final class Pipe: @unchecked Sendable {
    let queue = DispatchQueue(label:"voice.capture",qos:.userInitiated)
    let capacity = DispatchSemaphore(value:16)
    let slicer: Slicer
    let pressed: Double
    private var expected: Double?
    private var activeInput: UUID?
    private var interrupted = false
    private var waitingForFrame = false
    private var first = 0, lastUpdate = -1000
    private var failed = false
    private var batch: BatchPolicy
    var output: ((Stats,Bool) -> Void)?
    static var now: Double { AVAudioTime.seconds(forHostTime:mach_absolute_time()) }

    init(store: Archive, source: UUID, pressed: Double, interval: Double) throws {
        self.pressed = pressed
        slicer = try Slicer(store:store,session:Session(source:source))
        batch = BatchPolicy(start:Date(),interval:interval)
    }
    // A tap that was removed during an interruption can still deliver a late buffer.
    func openInput() -> UUID {
        let id = UUID()
        queue.async { [self] in activeInput = id; waitingForFrame = true }
        return id
    }
    private func recordGap(until timestamp: Double) throws {
        if let expected, timestamp - expected > 0.025 {
            try slicer.gap(Int(((timestamp-expected)*1000).rounded()),
                           reason:interrupted ? "系统音频中断" : "暂停、中断或采集缺口")
        }
        interrupted = false
    }
    func tap(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime, input: UUID) {
        let n = Int(buffer.frameLength)
        guard n > 0, n <= 16384, let ptr = buffer.floatChannelData?[0],
              capacity.wait(timeout:.now()) == .success else { return }
        let hz = Int(buffer.format.sampleRate)
        let timestamp = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime:time.hostTime) : Self.now - Double(n)/Double(hz)
        let block = Array(UnsafeBufferPointer(start:ptr,count:n))
        queue.async { [self] in
            defer { capacity.signal() }
            guard activeInput == input, !failed, !slicer.session.stopped else { return }
            do {
                let initial = slicer.frames == 0
                if initial { first = max(1,Int((Self.now-pressed)*1000)) }
                try recordGap(until:timestamp)
                expected = timestamp + Double(n)/Double(hz)
                try block.withUnsafeBufferPointer { try slicer.ingest($0,rate:hz) }
                let due = batch.due(Date())
                if due { try slicer.seal() }
                if waitingForFrame || due || slicer.position - lastUpdate >= 1000 {
                    waitingForFrame = false
                    if let space = try? slicer.store.root.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity, space < 24*1024*1024 {
                        try slicer.seal(); throw Failure.noSpace
                    }
                    report(due)
                }
            } catch { fail(error) }
        }
    }
    func report(_ flush: Bool,_ issue:String? = nil) {
        lastUpdate = slicer.position
        output?(Stats(frames:slicer.frames,saved:slicer.savedMS,ms:slicer.position,gap:slicer.maxGap,
                      count:slicer.count,marks:slicer.session.marks.count,firstMS:first,issue:issue),flush)
    }
    func fail(_ error:Error) {
        failed = true
        report(false,(error as? Failure) == .noSpace ? "空间不足，已暂停" : "保存失败，已暂停。请检查可用空间")
    }
    func mark() { queue.async { [self] in
        do { try slicer.mark(); report(false) } catch { fail(error) }
    } }
    func close(final:Bool, interruption:Bool = false, completion:@escaping (Bool) -> Void) {
        let closedAt = Self.now
        queue.async { [self] in
            activeInput = nil
            do {
                if interruption {
                    interrupted = true
                    if expected == nil { expected = closedAt }
                }
                if final && interrupted { try recordGap(until:closedAt) }
                if final { try slicer.finish() } else { try slicer.seal() }
                failed = false; report(true)
            } catch { fail(error) }
            let success = !failed
            DispatchQueue.main.async { completion(success) }
        }
    }
}
