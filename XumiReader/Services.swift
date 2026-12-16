import Foundation
import Network
import AVFoundation
import SwiftUI

// MARK: - Wi-Fi 檔案上傳伺服器

final class WiFiServer: ObservableObject {

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var urlString: String? = nil
    @Published private(set) var lastMessage: String? = nil

    /// (檔案資料, 檔名)，於 main queue 呼叫
    var onUpload: ((Data, String) -> Void)?

    private let queue = DispatchQueue(label: "com.app.wifiserver")
    private var listener: NWListener?
    private let preferredPort: UInt16 = 8080
    private let maxBodySize = 100 * 1024 * 1024   // 100MB
    private let maxHeaderSize = 64 * 1024
    private var didFallbackPort = false

    // MARK: 公開介面

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopListening()
            self.didFallbackPort = false
            self.startListening(preferFixedPort: true)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopListening()
            self.updateState { server in
                server.isRunning = false
                server.urlString = nil
                server.lastMessage = "伺服器已停止"
            }
        }
    }

    // MARK: Listener

    private func startListening(preferFixedPort: Bool) {
        guard listener == nil else { return }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        if preferFixedPort, let port = NWEndpoint.Port(rawValue: preferredPort) {
            do {
                let listener = try NWListener(using: parameters, on: port)
                configure(listener)
                return
            } catch {
                DiagLog.log("WiFiServer: port \(preferredPort) 無法使用（\(error.localizedDescription)），改用系統任意 port")
            }
        }

        do {
            // NWListener(using:) 不指定 port，由系統決定
            let listener = try NWListener(using: parameters)
            configure(listener)
        } catch {
            DiagLog.log("WiFiServer: 建立 NWListener 失敗：\(error.localizedDescription)")
            updateState { server in
                server.isRunning = false
                server.urlString = nil
                server.lastMessage = "無法啟動伺服器：\(error.localizedDescription)"
            }
        }
    }

    private func configure(_ newListener: NWListener) {
        newListener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let port = newListener.port?.rawValue ?? 0
                DiagLog.log("WiFiServer: 開始監聽，port = \(port)")
                if let ip = WiFiServer.wifiIPv4Address() {
                    self.updateState { server in
                        server.isRunning = true
                        server.urlString = "http://\(ip):\(port)/"
                        server.lastMessage = nil
                    }
                } else {
                    DiagLog.log("WiFiServer: 找不到 en0 的 IPv4 位址，無法提供網址")
                    self.updateState { server in
                        server.isRunning = true
                        server.urlString = "http://<Wi-Fi IP>:\(port)/"
                        server.lastMessage = "找不到 Wi-Fi IP，請確認裝置已連上 Wi-Fi"
                    }
                }

            case .failed(let error):
                DiagLog.log("WiFiServer: listener 失敗：\(String(describing: error))")
                newListener.stateUpdateHandler = nil
                newListener.newConnectionHandler = nil
                newListener.cancel()
                if self.listener === newListener { self.listener = nil }

                if !self.didFallbackPort {
                    self.didFallbackPort = true
                    self.updateState { server in
                        server.lastMessage = "連接埠被佔用，改用系統隨機埠…"
                    }
                    self.startListening(preferFixedPort: false)
                } else {
                    self.updateState { server in
                        server.isRunning = false
                        server.urlString = nil
                        server.lastMessage = "伺服器啟動失敗：\(error.localizedDescription)"
                    }
                }

            case .cancelled:
                DiagLog.log("WiFiServer: listener 已取消")
                if self.listener === newListener { self.listener = nil }
                self.updateState { server in
                    server.isRunning = false
                }

            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        listener = newListener
        newListener.start(queue: queue)
    }

    private func stopListening() {
        guard let old = listener else { return }
        old.stateUpdateHandler = nil
        old.newConnectionHandler = nil
        old.cancel()
        listener = nil
    }

    // MARK: 連線處理

    private func handleConnection(_ connection: NWConnection) {
        let context = ConnectionContext(connection: connection)

        connection.stateUpdateHandler = { state in
            switch state {
            case .failed(let error):
                DiagLog.log("WiFiServer: 連線失敗：\(error.localizedDescription)")
                connection.cancel()
            case .cancelled:
                break
            default:
                break
            }
        }

        connection.start(queue: queue)
        receive(context)
    }

    private func receive(_ context: ConnectionContext) {
        context.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let error {
                DiagLog.log("WiFiServer: 接收資料失敗：\(error.localizedDescription)")
                context.connection.cancel()
                return
            }

            if let data, !data.isEmpty {
                context.buffer.append(data)
            }

            if context.finished { return }

            if self.process(context) { return }

            if isComplete {
                if context.buffer.isEmpty {
                    DiagLog.log("WiFiServer: 連線在收到請求前關閉")
                    context.connection.cancel()
                } else {
                    DiagLog.log("WiFiServer: 請求內容不完整，連線已結束，回 400")
                    self.respond(context,
                                 status: "400 Bad Request",
                                 html: WiFiServer.htmlDocument(title: "請求不完整",
                                                               card: "<h1>請求不完整</h1><p>連線在請求完成前被關閉，請重試。</p>"))
                }
                return
            }

            self.receive(context)
        }
    }

    /// 回傳 true 代表此連線已處理完（已回應或已關閉），不需再接收
    @discardableResult
    private func process(_ context: ConnectionContext) -> Bool {
        if context.headerText == nil {
            guard let range = WiFiServer.findRange(of: Array("\r\n\r\n".utf8), in: context.buffer, from: 0) else {
                if context.buffer.count > maxHeaderSize {
                    DiagLog.log("WiFiServer: HTTP 標頭超過 \(maxHeaderSize) 位元組，回 400")
                    respond(context,
                            status: "400 Bad Request",
                            html: WiFiServer.htmlDocument(title: "請求過大",
                                                          card: "<h1>請求過大</h1><p>HTTP 標頭超出允許長度。</p>"))
                    return true
                }
                return false
            }

            let headerData = context.buffer.subdata(in: 0..<range.lowerBound)
            guard let header = String(data: headerData, encoding: .utf8) else {
                DiagLog.log("WiFiServer: HTTP 標頭無法以 UTF-8 解析，回 400")
                respond(context,
                        status: "400 Bad Request",
                        html: WiFiServer.htmlDocument(title: "格式錯誤",
                                                      card: "<h1>格式錯誤</h1><p>無法解析 HTTP 標頭。</p>"))
                return true
            }

            context.headerText = header
            context.bodyStart = range.upperBound

            if WiFiServer.isChunked(header) {
                DiagLog.log("WiFiServer: 不支援 Transfer-Encoding: chunked，回 400")
                respond(context,
                        status: "400 Bad Request",
                        html: WiFiServer.htmlDocument(title: "格式錯誤",
                                                      card: "<h1>格式錯誤</h1><p>不支援 chunked 傳輸，請改用一般表單上傳。</p>"))
                return true
            }

            context.contentLength = WiFiServer.contentLength(in: header)

            if context.contentLength > maxBodySize {
                DiagLog.log("WiFiServer: 內容長度 \(context.contentLength) 超過 100MB 上限，回 413")
                respond(context,
                        status: "413 Payload Too Large",
                        html: WiFiServer.htmlDocument(title: "檔案過大",
                                                      card: "<h1>檔案過大</h1><p>單次上傳上限為 100MB，請分批上傳。</p><p><a href=\"/\">回到上傳頁</a></p>"))
                return true
            }
        }

        guard let header = context.headerText else { return false }

        let receivedBody = context.buffer.count - context.bodyStart
        if receivedBody > maxBodySize {
            DiagLog.log("WiFiServer: 已接收內容超過 100MB 上限，回 413")
            respond(context,
                    status: "413 Payload Too Large",
                    html: WiFiServer.htmlDocument(title: "檔案過大",
                                                  card: "<h1>檔案過大</h1><p>單次上傳上限為 100MB。</p>"))
            return true
        }

        guard receivedBody >= context.contentLength else { return false }

        let end = context.bodyStart + context.contentLength
        let body = context.buffer.subdata(in: context.bodyStart..<end)
        handleRequest(context, header: header, body: body)
        return true
    }

    // MARK: 路由

    private func handleRequest(_ context: ConnectionContext, header: String, body: Data) {
        let lines = header.components(separatedBy: "\r\n")
        let requestLine = lines.first ?? ""
        let tokens = requestLine.split(separator: " ", omittingEmptySubsequences: true)

        guard tokens.count >= 2 else {
            DiagLog.log("WiFiServer: 請求行格式錯誤：\(requestLine)，回 400")
            respond(context,
                    status: "400 Bad Request",
                    html: WiFiServer.htmlDocument(title: "格式錯誤",
                                                  card: "<h1>格式錯誤</h1><p>無法辨識的請求。</p>"))
            return
        }

        let method = String(tokens[0]).uppercased()
        var path = String(tokens[1])
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty { path = "/" }

        DiagLog.log("WiFiServer: 收到請求 \(method) \(path)")

        switch (method, path) {

        case ("GET", "/"):
            respond(context, status: "200 OK", html: uploadPageHTML())

        case ("POST", "/upload"):
            handleUpload(context, header: header, body: body)

        default:
            DiagLog.log("WiFiServer: 找不到資源 \(method) \(path)，回 404")
            respond(context,
                    status: "404 Not Found",
                    html: WiFiServer.htmlDocument(title: "找不到頁面",
                                                  card: "<h1>找不到頁面</h1><p>網址 <code>\(WiFiServer.escapeHTML(path))</code> 不存在。</p><p><a href=\"/\">回到上傳頁</a></p>"))
        }
    }

    private func handleUpload(_ context: ConnectionContext, header: String, body: Data) {
        guard let boundary = WiFiServer.boundary(from: header) else {
            DiagLog.log("WiFiServer: POST /upload 缺少 multipart boundary，回 400")
            respond(context,
                    status: "400 Bad Request",
                    html: WiFiServer.htmlDocument(title: "格式錯誤",
                                                  card: "<h1>格式錯誤</h1><p>請使用 multipart/form-data 表單上傳。</p><p><a href=\"/\">回到上傳頁</a></p>"))
            return
        }

        let files = WiFiServer.parseMultipart(body: body, boundary: boundary)
        var receivedNames: [String] = []

        for file in files {
            if file.data.isEmpty {
                DiagLog.log("WiFiServer: 略過空檔案 \(file.filename)")
                continue
            }
            let name = file.filename.isEmpty ? "未命名檔案" : file.filename
            receivedNames.append(name)
            DiagLog.log("WiFiServer: 收到檔案 \(name)（\(file.data.count) 位元組）")

            let payload = file.data
            let callback = onUpload
            DispatchQueue.main.async {
                callback?(payload, name)
            }
        }

        if receivedNames.isEmpty {
            DiagLog.log("WiFiServer: POST /upload 沒有收到任何非空檔案")
            respond(context,
                    status: "200 OK",
                    html: WiFiServer.htmlDocument(title: "沒有收到檔案",
                                                  card: "<h1>沒有收到檔案</h1><p>沒有偵測到任何非空檔案，請重新選擇後再上傳。</p><p><a class=\"button\" href=\"/\">回到上傳頁</a></p>"))
            return
        }

        var listHTML = ""
        for name in receivedNames {
            listHTML += "<li>\(WiFiServer.escapeHTML(name))</li>\n"
        }

        let card = """
        <h1>上傳完成</h1>
        <p>已收到 \(receivedNames.count) 個檔案：</p>
        <ul class="filelist">
        \(listHTML)</ul>
        <p><a class="button" href="/">繼續上傳</a></p>
        """

        DiagLog.log("WiFiServer: 上傳完成，共 \(receivedNames.count) 個檔案")
        respond(context, status: "200 OK", html: WiFiServer.htmlDocument(title: "上傳完成", card: card))
    }

    // MARK: 回應

    private func respond(_ context: ConnectionContext, status: String, html: String) {
        guard !context.finished else { return }
        context.finished = true

        let bodyData = Data(html.utf8)
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: text/html; charset=utf-8\r\n"
        head += "Content-Length: \(bodyData.count)\r\n"
        head += "Connection: close\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "\r\n"

        var output = Data(head.utf8)
        output.append(bodyData)

        context.connection.send(content: output, completion: .contentProcessed { error in
            if let error {
                DiagLog.log("WiFiServer: 回應傳送失敗：\(error.localizedDescription)")
            } else {
                DiagLog.log("WiFiServer: 已回應 \(status)，關閉連線")
            }
            context.connection.cancel()
        })
    }

    // MARK: 狀態更新

    private func updateState(_ block: @escaping (WiFiServer) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            block(self)
        }
    }

    // MARK: HTML

    private func uploadPageHTML() -> String {
        let card = """
        <h1>無線檔案上傳</h1>
        <p>從電腦或其他裝置選擇檔案，透過同一個 Wi-Fi 網路傳到這台裝置。<br>支援 <strong>.txt、.epub、.md</strong>，可一次選擇多個檔案。</p>
        <form method="post" action="/upload" enctype="multipart/form-data">
          <label class="file-picker">
            <span>選擇檔案</span>
            <input type="file" name="files" multiple accept=".txt,.epub,.md">
          </label>
          <button type="submit">開始上傳</button>
        </form>
        <p class="hint">上傳期間請保持此頁面開啟，完成後會顯示已收到的檔案清單。</p>
        """
        return WiFiServer.htmlDocument(title: "無線檔案上傳", card: card)
    }

    private static func htmlDocument(title: String, card: String) -> String {
        return """
        <!DOCTYPE html>
        <html lang="zh-Hant">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <title>\(title)</title>
        <style>
        :root{--pink:#f8b8d8;--purple:#b18ce0;--deep:#6a4a97;--ink:#3d2f57}
        *{box-sizing:border-box}
        body{margin:0;min-height:100vh;padding:24px;display:flex;align-items:center;justify-content:center;
        font-family:-apple-system,"PingFang TC","Heiti TC","Helvetica Neue",sans-serif;color:var(--ink);
        background:linear-gradient(150deg,#fde8f4 0%,#f4e4fb 45%,#e6dcff 100%)}
        .card{width:100%;max-width:540px;background:rgba(255,255,255,.86);border:1px solid #fff;
        border-radius:26px;padding:28px 24px 26px;box-shadow:0 14px 36px rgba(150,110,200,.22)}
        h1{margin:0 0 10px;font-size:24px;color:var(--deep);letter-spacing:.5px}
        p{margin:0 0 14px;line-height:1.65;color:#6a5a85}
        strong{color:var(--deep)}
        code{background:#f6ecfb;border-radius:6px;padding:2px 6px;font-size:13px;color:var(--deep)}
        .file-picker{display:block;margin:18px 0;padding:22px 16px;border:2px dashed var(--purple);
        border-radius:18px;background:linear-gradient(180deg,#fff8fc,#f6efff);text-align:center;cursor:pointer}
        .file-picker span{display:block;margin-bottom:10px;font-weight:600;color:var(--deep)}
        input[type=file]{width:100%;font-size:14px;color:#6a5a85}
        button{width:100%;padding:14px;border:0;border-radius:16px;font-size:17px;font-weight:700;color:#fff;
        background:linear-gradient(135deg,#f58fc0,#9f7ae0);box-shadow:0 8px 18px rgba(160,110,215,.35);cursor:pointer}
        button:active{transform:scale(.99)}
        .hint{font-size:13px;color:#8b7aa6;margin-top:16px}
        ul.filelist{list-style:none;margin:0 0 18px;padding:0}
        ul.filelist li{padding:11px 14px;margin-bottom:8px;border-radius:14px;background:#f8eefc;
        border-left:4px solid var(--pink);font-size:15px;word-break:break-all}
        a.button{display:inline-block;padding:12px 22px;border-radius:999px;color:#fff;text-decoration:none;
        background:linear-gradient(135deg,#f58fc0,#9f7ae0);font-weight:700}
        </style>
        </head>
        <body><div class="card">
        \(card)
        </div></body>
        </html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: "&", with: "&amp;")
        result = result.replacingOccurrences(of: "<", with: "&lt;")
        result = result.replacingOccurrences(of: ">", with: "&gt;")
        result = result.replacingOccurrences(of: "\"", with: "&quot;")
        result = result.replacingOccurrences(of: "'", with: "&#39;")
        return result
    }

    // MARK: Wi-Fi IP

    static func wifiIPv4Address() -> String? {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer else {
            DiagLog.log("WiFiServer: getifaddrs 失敗")
            return nil
        }
        defer { freeifaddrs(ifaddrPointer) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let ifa = pointer.pointee
            cursor = ifa.ifa_next

            guard let namePointer = ifa.ifa_name, let address = ifa.ifa_addr else { continue }
            guard address.pointee.sa_family == UInt8(AF_INET) else { continue }

            let name = String(cString: namePointer)
            guard name == "en0" else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(address,
                                     socklen_t(address.pointee.sa_len),
                                     &host,
                                     socklen_t(host.count),
                                     nil,
                                     0,
                                     NI_NUMERICHOST)
            guard result == 0 else {
                DiagLog.log("WiFiServer: en0 getnameinfo 失敗（code \(result)）")
                continue
            }
            let ip = String(cString: host)
            if !ip.isEmpty { return ip }
        }

        DiagLog.log("WiFiServer: 找不到 en0 的 IPv4 位址")
        return nil
    }

    // MARK: HTTP 解析工具

    private static func contentLength(in header: String) -> Int {
        for line in header.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "content-length" else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            return Int(value) ?? 0
        }
        return 0
    }

    private static func isChunked(_ header: String) -> Bool {
        for line in header.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            guard lower.hasPrefix("transfer-encoding:") else { continue }
            if lower.contains("chunked") { return true }
        }
        return false
    }

    private static func boundary(from header: String) -> String? {
        for line in header.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            guard lower.hasPrefix("content-type:") else { continue }
            guard let range = line.range(of: "boundary=", options: .caseInsensitive) else { continue }

            var value = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") {
                value.removeFirst()
                if let end = value.firstIndex(of: "\"") {
                    value = String(value[..<end])
                }
            } else if let semicolon = value.firstIndex(of: ";") {
                value = String(value[..<semicolon]).trimmingCharacters(in: .whitespaces)
            }
            return value.isEmpty ? nil : value
        }
        return nil
    }

    private static func parseMultipart(body: Data, boundary: String) -> [(filename: String, data: Data)] {
        var results: [(filename: String, data: Data)] = []

        let delimiter = Array(("--" + boundary).utf8)
        let crlf = Data("\r\n".utf8)

        var starts: [Int] = []
        var searchFrom = 0
        while let range = findRange(of: delimiter, in: body, from: searchFrom) {
            starts.append(range.lowerBound)
            searchFrom = range.upperBound
            if searchFrom >= body.count { break }
        }

        guard starts.count >= 2 else { return results }

        for index in 0..<(starts.count - 1) {
            let rawStart = starts[index] + delimiter.count
            let rawEnd = starts[index + 1]
            guard rawStart <= rawEnd, rawEnd <= body.count else { continue }

            var part = body.subdata(in: rawStart..<rawEnd)

            // 去掉分隔線後方的 CRLF 與下一個分隔線前的 CRLF
            if part.count >= 2, part.starts(with: crlf) {
                part.removeFirst(2)
            }
            if part.count >= 2, part.suffix(2) == crlf {
                part.removeLast(2)
            }

            guard let headerRange = findRange(of: Array("\r\n\r\n".utf8), in: part, from: 0) else {
                DiagLog.log("WiFiServer: multipart 區段缺少標頭分隔，略過")
                continue
            }

            let headerData = part.subdata(in: 0..<headerRange.lowerBound)
            let contentStart = headerRange.upperBound
            guard contentStart <= part.count else { continue }
            let content = part.subdata(in: contentStart..<part.count)

            guard let headerText = String(data: headerData, encoding: .utf8) else {
                DiagLog.log("WiFiServer: multipart 區段標頭不是 UTF-8，略過")
                continue
            }

            guard let filename = partFilename(from: headerText) else { continue }
            results.append((filename, content))
        }

        return results
    }

    private static func partFilename(from partHeader: String) -> String? {
        for line in partHeader.components(separatedBy: "\r\n") {
            guard line.lowercased().hasPrefix("content-disposition") else { continue }

            if let range = line.range(of: "filename*=", options: .caseInsensitive) {
                var value = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if let marker = value.range(of: "''") {
                    value = String(value[marker.upperBound...])
                }
                if let decoded = value.removingPercentEncoding { return decoded }
                return value.isEmpty ? nil : value
            }

            if let range = line.range(of: "filename=", options: .caseInsensitive) {
                var value = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if let semicolon = value.firstIndex(of: ";") {
                    value = String(value[..<semicolon]).trimmingCharacters(in: .whitespaces)
                }
                if let decoded = value.removingPercentEncoding { return decoded }
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    /// 在 Data 中尋找位元組樣式（避免依賴可能被棄用的 Data.range(of:)）
    private static func findRange(of pattern: [UInt8], in data: Data, from start: Int) -> Range<Int>? {
        let count = data.count
        let patternCount = pattern.count
        guard patternCount > 0, count >= patternCount else { return nil }

        var found: Range<Int>?
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let lastStart = count - patternCount
            var i = max(0, start)
            while i <= lastStart {
                if base[i] == pattern[0] {
                    var j = 1
                    while j < patternCount, base[i + j] == pattern[j] { j += 1 }
                    if j == patternCount {
                        found = i..<(i + patternCount)
                        return
                    }
                }
                i += 1
            }
        }
        return found
    }
}

// MARK: - 連線狀態容器

private final class ConnectionContext {
    let connection: NWConnection
    var buffer = Data()
    var headerText: String?
    var bodyStart: Int = 0
    var contentLength: Int = 0
    var finished = false

    init(connection: NWConnection) {
        self.connection = connection
    }
}

// MARK: - 語音朗讀

final class SpeechManager: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {

    @Published private(set) var isSpeaking: Bool = false
    @Published private(set) var isPaused: Bool = false

    /// 目前朗讀到的全域 Character offset
    var onProgress: ((Int) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    /// 每個 utterance 對應的起始 offset（以 UTF-16 為單位記錄）
    private var utteranceOffsets: [ObjectIdentifier: Int] = [:]
    private var currentText: String = ""

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    // MARK: 公開介面

    func speak(text: String, from offset: Int, rate: Float) {
        guard !text.isEmpty else {
            DiagLog.log("SpeechManager: 朗讀文字為空，忽略")
            return
        }

        let nsText = text as NSString
        guard nsText.length > 0 else { return }

        let startUTF16 = SpeechManager.utf16Offset(in: text, characterOffset: max(0, offset))
        guard startUTF16 < nsText.length else {
            DiagLog.log("SpeechManager: 起始位移 \(offset) 超出文字長度，忽略")
            return
        }

        configureAudioSession()

        synthesizer.stopSpeaking(at: .immediate)
        utteranceOffsets.removeAll()
        currentText = text

        let clampedRate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        let voice = SpeechManager.preferredVoice()

        var cursor = startUTF16
        while cursor < nsText.length {
            let length = SpeechManager.chunkLength(in: nsText, from: cursor, preferred: 400)
            let range = NSRange(location: cursor, length: length)
            let chunk = nsText.substring(with: range)

            if !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let utterance = AVSpeechUtterance(string: chunk)
                utterance.voice = voice
                utterance.rate = clampedRate
                utterance.volume = 1.0
                utterance.postUtteranceDelay = 0
                utteranceOffsets[ObjectIdentifier(utterance)] = cursor
                synthesizer.speak(utterance)
            }
            cursor += length
        }

        let queued = !utteranceOffsets.isEmpty
        if !queued {
            DiagLog.log("SpeechManager: 沒有可朗讀的內容")
        }
        isPaused = false
        isSpeaking = queued
    }

    func pause() {
        guard synthesizer.isSpeaking else { return }
        if synthesizer.pauseSpeaking(at: .word) {
            DiagLog.log("SpeechManager: 暫停朗讀")
        } else {
            DiagLog.log("SpeechManager: 暫停失敗")
        }
    }

    func resume() {
        guard synthesizer.isPaused else { return }
        if synthesizer.continueSpeaking() {
            DiagLog.log("SpeechManager: 繼續朗讀")
        } else {
            DiagLog.log("SpeechManager: 繼續朗讀失敗")
        }
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        utteranceOffsets.removeAll()
        currentText = ""
        isSpeaking = false
        isPaused = false
        DiagLog.log("SpeechManager: 停止朗讀並清空佇列")
    }

    // MARK: 音訊工作階段

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
        } catch {
            DiagLog.log("SpeechManager: 音訊工作階段設定失敗：\(error.localizedDescription)")
        }
    }

    // MARK: 語音與切段

    private static func preferredVoice() -> AVSpeechSynthesisVoice? {
        let languages = ["zh-TW", "zh-HK", "zh-CN"]
        for language in languages {
            if let voice = AVSpeechSynthesisVoice(language: language) {
                return voice
            }
        }
        return AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
    }

    /// 計算下一段的長度：以 preferred 為目標，往前找句號／換行等終止符號，
    /// 找不到則硬切（並避免切在 UTF-16 代理對中間）。
    private static func chunkLength(in text: NSString, from location: Int, preferred: Int) -> Int {
        let remaining = text.length - location
        guard remaining > preferred else { return max(1, remaining) }

        let window = min(preferred + 80, remaining)
        let terminators: [unichar] = [
            0x3002, // 。
            0xFF0E, // ．
            0x002E, // .
            0x003F, // ?
            0xFF1F, // ？
            0x0021, // !
            0xFF01, // ！
            0x003B, // ;
            0xFF1B, // ；
            0xFF0C, // ，
            0x000A, // 換行
            0x000D  // 換行
        ]

        var i = window - 1
        while i >= 64 {
            let character = text.character(at: location + i)
            if terminators.contains(character) {
                return i + 1
            }
            i -= 1
        }

        var length = preferred
        let lastUnit = text.character(at: location + length - 1)
        if (0xD800...0xDBFF).contains(lastUnit) {
            length -= 1
        }
        return max(1, length)
    }

    // MARK: offset 換算

    /// Character offset → UTF-16 offset
    private static func utf16Offset(in text: String, characterOffset: Int) -> Int {
        guard characterOffset > 0 else { return 0 }
        guard let index = text.index(text.startIndex, offsetBy: characterOffset, limitedBy: text.endIndex) else {
            return text.utf16.count
        }
        return text.utf16.distance(from: text.utf16.startIndex, to: index)
    }

    /// UTF-16 offset → Character offset（若落在代理對中間則往前退一個合法界線）
    private static func characterOffset(in text: String, utf16Offset: Int) -> Int {
        guard utf16Offset > 0 else { return 0 }
        let utf16 = text.utf16
        guard let index16 = utf16.index(utf16.startIndex, offsetBy: utf16Offset, limitedBy: utf16.endIndex) else {
            return text.count
        }
        if let index = String.Index(index16, within: text) {
            return text.distance(from: text.startIndex, to: index)
        }
        if let previous = utf16.index(index16, offsetBy: -1, limitedBy: utf16.startIndex),
           let index = String.Index(previous, within: text) {
            return text.distance(from: text.startIndex, to: index)
        }
        return text.count
    }

    // MARK: AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        updateOnMain { [weak self] in
            guard let self else { return }
            guard self.utteranceOffsets[ObjectIdentifier(utterance)] != nil else { return }
            self.isSpeaking = true
            self.isPaused = false
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        updateOnMain { [weak self] in
            guard let self else { return }
            guard self.utteranceOffsets.removeValue(forKey: key) != nil else { return }
            if self.utteranceOffsets.isEmpty {
                self.isSpeaking = false
                self.isPaused = false
                DiagLog.log("SpeechManager: 全部朗讀完成")
            }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        updateOnMain { [weak self] in
            guard let self else { return }
            guard self.utteranceOffsets.removeValue(forKey: key) != nil else { return }
            if self.utteranceOffsets.isEmpty {
                self.isSpeaking = false
                self.isPaused = false
            }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        updateOnMain { [weak self] in
            self?.isPaused = true
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        updateOnMain { [weak self] in
            self?.isPaused = false
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           willSpeakRangeOfSpeechString characterRange: NSRange,
                           utterance: AVSpeechUtterance) {
        guard let base = utteranceOffsets[ObjectIdentifier(utterance)] else { return }

        // 注意：AVSpeechSynthesizer 提供的 characterRange 是 NSString（UTF-16）索引，
        // 這裡記錄的起始 offset 也是 UTF-16 單位，兩者相加後再換算回 Character offset。
        // 對純中文／英文文字，UTF-16 與 Character 數量相同；emoji 或罕見字可能不同，
        // 因此以「近似換算」處理，並在代理對中間時往前退到合法界線。
        let globalUTF16 = base + characterRange.location
        let text = currentText
        let callback = onProgress

        DispatchQueue.main.async {
            let characterOffset = SpeechManager.characterOffset(in: text, utf16Offset: globalUTF16)
            callback?(characterOffset)
        }
    }

    // MARK: 狀態更新

    private func updateOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}
