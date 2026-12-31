import Foundation
import WebKit
import Combine

@MainActor final class SiteConnection: NSObject, ObservableObject, WKNavigationDelegate {
    static let host: String? = {
        guard let host = Bundle.main.object(forInfoDictionaryKey: "ReadingHost") as? String,
              !host.isEmpty, host.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil,
              URL(string: "https://" + host)?.host == host else { return nil }
        return host
    }()
    static var origin: String { host.map { "https://" + $0 } ?? "" }
    @Published var publishEnabled = false
    let webView: WKWebView
    @Published var connected = false
    @Published var status = "尚未连接书房"
    private(set) var started = false
    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(); webView.navigationDelegate = self
    }
    func start() {
        guard !started, let host = Self.host, let url = URL(string: Self.origin) else { return }
        started = true
        if (try? ReadingKeychain.bookshelf(host).load()) != nil { Task { await check() } }
        else { webView.load(URLRequest(url: url)) }
    }
    func reload() { started = false; start() }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { await check() }
    }
    func check() async {
        do { _ = try await request("/api/books"); connected = true; status = "已连接书房" }
        catch { connected = false; status = "需要登录书房，笔记会先留在本机" }
    }
    func request(_ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        guard body == nil || publishEnabled else { throw LibraryError.message("未允许同步读书笔记。") }
        guard started, let host = Self.host, path.hasPrefix("/api/books"), !path.contains(".."), !path.contains(":") else { throw LibraryError.message("书房请求地址不正确。") }
        if let token = try? ReadingKeychain.bookshelf(host).load() {
            var request = URLRequest(url: URL(string: Self.origin + path)!)
            request.httpMethod = body == nil ? "GET" : "POST"
            request.setValue("Bearer " + token, forHTTPHeaderField: "OAI-Sites-Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
            request.timeoutInterval = 45
            let session = URLSession(configuration: .ephemeral, delegate: SiteRedirectPolicy(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw LibraryError.message("书房没有返回有效响应。") }
            guard (200..<300).contains(http.statusCode) else { throw LibraryError.message("书房连接暂时不可用（\(http.statusCode)），笔记仍留在本机。") }
            guard let data = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw LibraryError.message("书房数据不完整。") }
            return data
        }
        guard webView.url?.scheme == "https", webView.url?.host == host, (webView.url?.port ?? 443) == 443,
              path.hasPrefix("/api/books") else { throw LibraryError.message("请先连接并登录书房。") }
        let options: [String: Any] = ["method": body == nil ? "GET" : "POST", "credentials": "same-origin",
            "headers": ["Content-Type": "application/json"], "body": try body.map { String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! } as Any? ?? NSNull()]
        let args: [String: Any] = ["path": path, "options": options]
        let result = try await webView.callAsyncJavaScript("""
            if (options.body === null) delete options.body;
            const response = await fetch(path, options);
            if (!response.headers.get('content-type')?.includes('application/json')) throw new Error('请先登录书房');
            const data = await response.json();
            if (!response.ok) throw new Error(data.error || '书房暂时没有接收成功');
            return data;
            """, arguments: args, in: nil, contentWorld: .page)
        guard let data = result as? [String: Any] else { throw LibraryError.message("书房返回的数据不完整。") }
        return data
    }
    func refreshBooks(in library: ReadingLibrary) async throws {
        let data = try await request("/api/books")
        guard let rows = data["books"] as? [[String: Any]] else { throw LibraryError.message("书架暂时没读出来。") }
        try library.mutate { snapshot in
            for row in rows {
                guard let siteID = row["id"] as? Int, let title = row["title"] as? String else { continue }
                if let i = snapshot.books.firstIndex(where: { $0.siteID == siteID || ($0.siteID == nil && $0.title == title) }) {
                    snapshot.books[i].siteID = siteID; snapshot.books[i].title = title; snapshot.books[i].author = row["author"] as? String ?? ""
                } else { snapshot.books.append(ReadingBook(title: title, author: row["author"] as? String ?? "", siteID: siteID)) }
            }
            if snapshot.currentBookID == nil { snapshot.currentBookID = snapshot.books.first?.id }
        }
    }
    func publish(_ capture: ReadingCapture, library: ReadingLibrary) async throws -> Int {
        guard publishEnabled, capture.recordingKind == .reading else { throw LibraryError.message("日记和随手想法保存在本机，不会发送到书房。") }
        guard var book = library.book(for: capture) else { throw LibraryError.message("先给这段想法选一本书。") }
        if book.siteID == nil {
            let response = try await request("/api/books", body: ["title": book.title, "author": book.author, "status": "在读"])
            guard let object = response["book"] as? [String: Any], let id = object["id"] as? Int else { throw LibraryError.message("没有取得这本书的归档位置。") }
            book.siteID = id
            let updated = book
            try library.mutate { snapshot in if let i = snapshot.books.firstIndex(where: { $0.id == updated.id }) { snapshot.books[i] = updated } }
        }
        let content = NoteFormatter.html(capture.displayTitle) + NoteFormatter.html(capture.body)
            + "<h4>转写原文</h4>" + NoteFormatter.html(capture.originalTranscript)
            + NoteFormatter.html("来自 \(capture.source) · 原录音保存在拾音")
        let result = try await request("/api/books/\(book.siteID!)/notes", body: ["content": content, "noteDate": capture.day,
            "companionReply": "", "importKey": "watch-capture:\(capture.id.uuidString)", "importRevision": capture.revision])
        guard let note = result["note"] as? [String: Any], let id = note["id"] as? Int else { throw LibraryError.message("书房没有返回笔记回执。") }
        return id
    }
}
