#if os(macOS)
import Speech
import AVFoundation
import Foundation

public protocol Transcribing {
    func transcribe(_ url: URL) async throws -> String
}

public struct TimedTranscript: Sendable {
    struct Word: Sendable {
        let text: String
        let startMS, endMS: Int?
    }
    public let text: String
    let words: [Word]
    init(_ text: String, words: [Word] = []) {
        self.text = text
        self.words = words
    }
}

public struct Mandarin: Transcribing {
    public init() {}
    public func transcribe(_ url: URL) async throws -> String {
        try await analyze(url,timed:false).text
    }
    public func analyze(_ url: URL, timed: Bool = true) async throws -> TimedTranscript {
        // Skip digital silence. A silent AAC segment can otherwise be hallucinated as “我”.
        let decoded = try AVAudioFile(forReading:url)
        if decoded.length > 0, decoded.length < 2_000_000,
           let pcm = AVAudioPCMBuffer(pcmFormat:decoded.processingFormat,frameCapacity:AVAudioFrameCount(decoded.length)) {
            try decoded.read(into:pcm)
            if let p = pcm.floatChannelData?[0],
               !UnsafeBufferPointer(start:p,count:Int(pcm.frameLength)).contains(where:{ abs($0) > 0.00001 }) {
                return TimedTranscript("")
            }
        }
        guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.installedLocales.first(where: {
            $0.identifier.replacingOccurrences(of:"-",with:"_") == "zh_CN" }) else { throw Failure.missingLanguage }
        var preset = SpeechTranscriber.Preset.transcription
        if timed { preset.attributeOptions.insert(.audioTimeRange) }
        let module = SpeechTranscriber(locale:locale,preset:preset)
        let analyzer = SpeechAnalyzer(modules:[module])
        let results = Task {
            var text = ""
            var words = [TimedTranscript.Word]()
            func position(_ time: CMTime?) -> Int? {
                guard let seconds = time?.seconds, seconds.isFinite, (0...60).contains(seconds) else { return nil }
                return Int((seconds * 1000).rounded())
            }
            for try await item in module.results where item.isFinal {
                text += String(item.text.characters)
                if timed {
                    for run in item.text.runs {
                        words.append(.init(text:String(item.text[run.range].characters),
                                           startMS:position(run.audioTimeRange?.start),
                                           endMS:position(run.audioTimeRange?.end)))
                    }
                }
            }
            return TimedTranscript(text.trimmingCharacters(in:.whitespacesAndNewlines),words:words)
        }
        do {
            let file = try AVAudioFile(forReading:url)
            try await analyzer.start(inputAudioFile:file,finishAfterFile:true)
            return try await results.value
        } catch { results.cancel(); await analyzer.cancelAndFinishNow(); throw error }
    }
}
#endif
