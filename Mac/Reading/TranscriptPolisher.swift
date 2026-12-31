import Foundation

struct TranscriptPolisher {
    static let model = "deepseek-flash"
    static let endpoint = URL(string: "https://api.deepseek.com/chat/completions")!
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)
    private let transport: Transport
    init(transport: @escaping Transport = Self.send) { self.transport = transport }

    func correct(_ text: String, bookTitle: String, apiKey: String) async throws -> String {
        guard !apiKey.isEmpty else { throw LibraryError.message("请先在拾音设置中填写自己的 DeepSeek 密钥。") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= TranscriptProofreading.maximumCharacters else {
            throw LibraryError.message("这段文字超过单次校对范围（4000 字），已保留原文。")
        }
        let input = try JSONSerialization.data(withJSONObject: ["transcript": text, "bookTitle": bookTitle])
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"; request.timeoutInterval = 60
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": Self.model, "stream": false, "thinking": ["type": "disabled"],
            "max_tokens": 8192, "response_format": ["type": "json_object"],
            "messages": [["role": "system", "content": TranscriptProofreading.instruction],
                         ["role": "user", "content": String(decoding: input, as: UTF8.self)]]
        ])
        let data: Data, response: URLResponse
        do { (data, response) = try await transport(request) }
        catch is CancellationError { throw CancellationError() }
        catch { throw LibraryError.message("暂时连不上 DeepSeek，文字已保留，稍后可以重试校对。") }
        guard let http = response as? HTTPURLResponse else { throw LibraryError.message("校对服务没有返回有效响应。") }
        guard (200..<300).contains(http.statusCode) else {
            switch http.statusCode {
            case 401, 403: throw LibraryError.message("DeepSeek 校对密钥未通过验证，请在设置中更新。")
            case 402: throw LibraryError.message("DeepSeek 余额不足，文字已保留。")
            case 429: throw LibraryError.message("DeepSeek 暂时繁忙，稍后会重试校对。")
            default: throw LibraryError.message("DeepSeek 暂未完成校对（\(http.statusCode)），文字已保留。")
            }
        }
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let finish_reason: String
                let message: Message
            }
            let choices: [Choice]
        }
        struct Correction: Decodable { let text: String }
        guard let envelope = try? JSONDecoder().decode(Response.self, from: data),
              let choice = envelope.choices.first, choice.finish_reason == "stop",
              let content = choice.message.content,
              let correction = try? JSONDecoder().decode(Correction.self, from: Data(content.utf8)) else {
            throw LibraryError.message("校对结果不完整，已保留原来的文字。")
        }
        return try TranscriptProofreading.validate(correction.text, original: text)
    }

    private static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = 75
        let session = URLSession(configuration: configuration, delegate: ProofreadingRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await session.data(for: request)
    }
}

private final class ProofreadingRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
