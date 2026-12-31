#if os(macOS)
import AVFoundation
import CoreML
import Foundation

public enum VoiceIssue: Error, LocalizedError {
    case unavailable, invalidSample, tooShort, multipleVoices, missingProfile, storage, alreadyEnrolled, stale
    public var errorDescription: String? {
        switch self {
        case .unavailable: return "这台 Mac 暂时无法载入声音模型，仍可正常转写。"
        case .invalidSample: return "原声不完整或已到期，请选另一段录音。"
        case .tooShort: return "清晰讲话不足。请选一段连续说话的录音，建议 20–30 秒。"
        case .multipleVoices: return "检测到重叠或差异较大的声音，请改选只有你说话的片段。"
        case .missingProfile: return "请先设置自己的声音。"
        case .storage: return "暂时无法读写这台 Mac 的钥匙串。请解锁后重试。"
        case .alreadyEnrolled: return "这台 Mac 已有声音样本，请在腕记中管理。"
        case .stale: return "记录已变化，请重新选择。"
        }
    }
}

/// Ephemeral, clip-local evidence. Neither channel numbers nor vectors are
/// part of Event, Journal, AgentFeed or any CloudKit record.
struct VoiceObservation: Sendable {
    let startMS, endMS, channel: Int
    let vector: [Float]?
    var window = 0
    var duration: Int { endMS - startMS }
}

enum VoiceMath {
    static func unit(_ v: [Float]) -> [Float]? {
        guard v.count == 256 else { return nil }
        let n = sqrt(v.reduce(Float(0)) { $0 + $1*$1 })
        guard n.isFinite, n > 1e-6 else { return nil }
        return v.map { $0/n }
    }
    static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        zip(a,b).reduce(Float(0)) { $0 + $1.0*$1.1 }
    }
}

/// Three pinned Community-1 Core ML conversions by Fluid Inference.
/// 16 kHz mono, 589 powerset predictions per 10 s, 256-D WeSpeaker vectors.
/// Only the Mac loads these resources, serially on VoiceMatcher.
final class VoiceModel {
    private let segmentation, fbank, embedding: MLModel
    static let size = 160_000

    init(directory: URL) throws {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        func load(_ name: String) throws -> MLModel {
            let url = directory.appendingPathComponent(name + ".mlmodelc")
            guard FileManager.default.fileExists(atPath:url.path) else { throw VoiceIssue.unavailable }
            return try MLModel(contentsOf:url,configuration:config)
        }
        do {
            segmentation = try load("Segmentation")
            fbank = try load("FBank")
            embedding = try load("Embedding")
        } catch { throw VoiceIssue.unavailable }
    }

    private func predict(_ model: MLModel, _ inputs: [String:MLMultiArray], _ name: String,
                         count: Int) throws -> MLMultiArray {
        let provider = try MLDictionaryFeatureProvider(dictionary:inputs)
        guard let result = try model.prediction(from:provider).featureValue(for:name)?.multiArrayValue,
              result.dataType == .float32, result.count == count else { throw VoiceIssue.unavailable }
        return result
    }

    // AVAudioConverter applies anti-alias filtering at the watch's hardware
    // rate. Only mono, hash-verified clips in the app archive enter this path.
    static func decode(_ url: URL, clip: Clip) throws -> [Float] {
        guard clip.valid, try RetentionFiles.exists(url) else { throw VoiceIssue.invalidSample }
        try RetentionFiles.check(url,clip:clip,allowMissing:false)
        let file = try AVAudioFile(forReading:url)
        let format = file.processingFormat
        guard format.channelCount == 1, format.sampleRate == Double(clip.rate),
              let buffer = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(clip.frames))
        else { throw VoiceIssue.invalidSample }
        try file.read(into:buffer,frameCount:AVAudioFrameCount(clip.frames))
        guard buffer.frameLength == clip.frames else { throw VoiceIssue.invalidSample }
        let mono: AVAudioPCMBuffer
        if clip.rate == 16_000 {
            mono = buffer
        } else {
            guard let output = AVAudioFormat(standardFormatWithSampleRate:16_000,channels:1),
                  let converter = AVAudioConverter(from:format,to:output),
                  let dest = AVAudioPCMBuffer(pcmFormat:output,
                     frameCapacity:AVAudioFrameCount(ceil(Double(clip.frames)*16_000/format.sampleRate)+512))
            else { throw VoiceIssue.invalidSample }
            var sent = false
            var problem: NSError?
            let status = converter.convert(to:dest,error:&problem) { _, state in
                if sent { state.pointee = .endOfStream; return nil }
                sent = true
                state.pointee = .haveData
                return buffer
            }
            guard status != .error, problem == nil else { throw VoiceIssue.invalidSample }
            mono = dest
        }
        guard let channel = mono.floatChannelData?[0], mono.frameLength > 0 else { throw VoiceIssue.invalidSample }
        let samples = Array(UnsafeBufferPointer(start:channel,count:Int(mono.frameLength)))
        guard samples.allSatisfy(\.isFinite) else { throw VoiceIssue.invalidSample }
        return samples
    }

    private func input(_ samples: ArraySlice<Float>, repeatSignal: Bool) throws -> MLMultiArray {
        guard !samples.isEmpty, samples.count <= Self.size else { throw VoiceIssue.invalidSample }
        let array = try MLMultiArray(shape:[1,1,160000],dataType:.float32)
        let data = array.dataPointer.assumingMemoryBound(to:Float.self)
        samples.withUnsafeBufferPointer { v in
            guard let base = v.baseAddress else { return }
            var offset = 0
            repeat {
                let amount = min(v.count,Self.size-offset)
                data.advanced(by:offset).update(from:base,count:amount)
                offset += amount
            } while repeatSignal && offset < Self.size
            if offset < Self.size { data.advanced(by:offset).initialize(repeating:0,count:Self.size-offset) }
        }
        return array
    }

    private func vector(_ clean: ArraySlice<Float>) throws -> [Float]? {
        guard clean.count >= 19_200 else { return nil }
        let power = clean.reduce(Float(0)) { $0 + $1*$1 } / Float(clean.count)
        guard power.isFinite, power > 1e-7 else { return nil }
        // FBANK subtracts the 10-second feature mean. Long zero padding would
        // bias distinct short voices towards each other. Tile one clean turn,
        // never two speakers or a region of detected overlap.
        let audio = try input(clean,repeatSignal:true)
        let features = try predict(fbank,["audio":audio],"fbank_features",count:80*998)
        let weights = try MLMultiArray(shape:[1,589],dataType:.float32)
        weights.dataPointer.assumingMemoryBound(to:Float.self).initialize(repeating:1,count:589)
        let v = try predict(embedding,["fbank_features":features,"weights":weights],"embedding",count:256)
        return VoiceMath.unit((0..<256).map { v[$0].floatValue })
    }

    private func channels(_ samples: ArraySlice<Float>) throws -> [Int] {
        let input = try input(samples,repeatSignal:false)
        let scores = try predict(segmentation,["audio":input],"log_probs",count:589*7)
        var classes = [Int]()
        for frame in 0..<589 {
            // Powerset order is silence, three singletons, then three pairs.
            let p = (0..<7).map { exp(scores[frame*7+$0].floatValue) }
            guard p.allSatisfy(\.isFinite), let best = p.indices.max(by: { p[$0] < p[$1] }) else {
                throw VoiceIssue.unavailable
            }
            if best >= 4 || p[4]+p[5]+p[6] >= 0.36 { classes.append(-1) }
            else if best == 0 { classes.append(0) }
            else { classes.append(p[best] >= 0.50 ? best : -2) }
        }
        // Only bridge short pauses between identical channels, never overlap.
        var start = 0
        while start < classes.count {
            let code = classes[start]
            var end = start+1
            while end < classes.count && classes[end] == code { end += 1 }
            if (code == 0 && end-start <= 17 || code == -2 && end-start <= 4),
               start > 0, end < classes.count, classes[start-1] > 0, classes[start-1] == classes[end] {
                for i in start..<end { classes[i] = classes[start-1] }
            }
            start = end
        }
        return classes
    }

    func observations(_ samples: [Float]) throws -> [VoiceObservation] {
        guard !samples.isEmpty, samples.count <= 16_000*16 else { throw VoiceIssue.invalidSample }
        var result = [VoiceObservation]()
        // Normal capture is <=8 s. Older recordings can be up to 15 s.
        let windows = samples.count > Self.size ? 2 : 1
        for w in 0..<windows {
            let offset = w*samples.count/windows, limit = (w+1)*samples.count/windows
            let codes = try channels(samples[offset..<limit])
            // The segmentation network uses a 270-sample step and a
            // 991-sample receptive field. Use midpoints between adjacent frames.
            func edge(_ i: Int) -> Int {
                if i == 0 { return offset }
                if i == codes.count { return limit }
                return min(limit,offset + 360 + i*270)
            }
            var i = 0
            while i < codes.count && edge(i) < limit {
                let code = codes[i]
                var j = i+1
                while j < codes.count && codes[j] == code { j += 1 }
                let begin = edge(i), end = edge(j)
                i = j
                if code == 0 || end-begin < 16 { continue }
                // Independent sub-windows avoid letting a long turn from one
                // speaker decide the identity of an entire mixed clip.
                let pieces = code > 0 && end-begin >= 80_000 ? 2 : 1
                for part in 0..<pieces {
                    let a = begin + (end-begin)*part/pieces, b = begin + (end-begin)*(part+1)/pieces
                    let embedding = code > 0 ? try vector(samples[a..<b]) : nil
                    result.append(VoiceObservation(startMS:a/16,endMS:b/16,channel:code,vector:embedding,window:w))
                }
            }
        }
        return result
    }
}
#endif
