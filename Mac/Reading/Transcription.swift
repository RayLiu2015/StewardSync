import Foundation
import Speech
import AVFoundation

@MainActor final class LocalTranscription {
    func transcribe(_ url: URL, formatSegment: @escaping (TimeInterval, String) -> String = { _, text in text },
                    progress: @escaping (String) -> Void) async throws -> String {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh-CN")) else {
            throw LibraryError.message("这台 Mac 暂不支持本地中文转写。原录音已保留，可以稍后重试或手动填写文字。")
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        progress("准备中文语音模型")
        _ = try await AssetInventory.reserve(locale: locale)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            progress("首次使用，正在下载中文语音模型")
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let resultTask = Task { () throws -> String in
            var pieces: [String] = []
            for try await result in transcriber.results {
                pieces.append(formatSegment(result.range.start.seconds, String(result.text.characters)))
            }
            return pieces.joined()
        }
        do {
            progress("正在转写，录音留在本机")
            let audio = try AVAudioFile(forReading: url)
            try await analyzer.start(inputAudioFile: audio, finishAfterFile: true)
            let text = try await resultTask.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw LibraryError.message("没有识别到清楚的人声，请回听录音后重试或手动补充。") }
            return text
        } catch {
            resultTask.cancel(); await analyzer.cancelAndFinishNow(); throw error
        }
    }
}
