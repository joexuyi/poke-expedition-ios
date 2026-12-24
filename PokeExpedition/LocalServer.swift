import Foundation
import Network

/// 本地 HTTP 服务器（127.0.0.1）—— 承载 www 资源 + 同步桥端点 /__bridge/<method>。
/// 选型理由见 BRIDGE_CONTRACT §9：http://127.0.0.1 是标准安全源，
/// localStorage / fetch / 音频 / 同步 XHR 桥都走标准路径；端口存 UserDefaults 复用，
/// 保证 origin 稳定（换端口 = 换 origin = localStorage 隔离）。
/// 资源两级查找与 MIME 表照安卓 m/G.java + m/H.java（契约 §7.3）。
final class LocalServer {
    weak var bridge: Bridge?
    private let updater: BundleUpdater
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "pokeexpedition.server", attributes: .concurrent)
    private(set) var port: Int = 0

    private static let portKey = "pokeexpedition.serverPort"
    private static let preferredPort = 28741

    init(updater: BundleUpdater) {
        self.updater = updater
    }

    func start(completion: @escaping (Int) -> Void) {
        let stored = UserDefaults.standard.integer(forKey: LocalServer.portKey)
        let candidates: [Int] = {
            var list: [Int] = []
            if stored > 0 { list.append(stored) }
            for p in LocalServer.preferredPort..<(LocalServer.preferredPort + 20) where p != stored {
                list.append(p)
            }
            return list
        }()
        tryPort(candidates, index: 0, completion: completion)
    }

    private func tryPort(_ candidates: [Int], index: Int, completion: @escaping (Int) -> Void) {
        guard index < candidates.count else { completion(0); return }
        let p = candidates[index]
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(p)),
              let listener = try? NWListener(using: NWParameters.tcp, on: nwPort) else {
            tryPort(candidates, index: index + 1, completion: completion)
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.port = p
                UserDefaults.standard.set(p, forKey: LocalServer.portKey)
                completion(p)
            case .failed:
                self.tryPort(candidates, index: index + 1, completion: completion)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
    }

    // MARK: - 连接处理

    private final class ConnState {
        var buffer = Data()
        var headerEnd: Int? = nil
        var method = ""
        var rawPath = ""
        var contentLength = 0
        var rangeHeader: String? = nil
        var responded = false
    }

    private func handleConnection(_ conn: NWConnection) {
        let state = ConnState()
        conn.start(queue: queue)
        receiveMore(conn, state)
    }

    private func receiveMore(_ conn: NWConnection, _ state: ConnState) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            if let data = data { state.buffer.append(data) }
            if self.tryRespond(conn, state) { return }
            if isComplete || error != nil { conn.cancel(); return }
            self.receiveMore(conn, state)
        }
    }

    /// 请求收齐后返回 true 并已响应。
    private func tryRespond(_ conn: NWConnection, _ state: ConnState) -> Bool {
        if state.headerEnd == nil {
            guard let range = state.buffer.range(of: Data([13, 10, 13, 10])) else {
                if state.buffer.count > 65536 { conn.cancel(); return true }
                return false
            }
            state.headerEnd = range.upperBound
            let head = String(data: state.buffer.subdata(in: 0..<range.lowerBound), encoding: .utf8) ?? ""
            let lines = head.components(separatedBy: "\r\n")
            let parts = (lines.first ?? "").split(separator: " ")
            state.method = parts.count > 0 ? String(parts[0]) : "GET"
            state.rawPath = parts.count > 1 ? String(parts[1]) : "/"
            for line in lines.dropFirst() {
                let kv = line.split(separator: ":", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let name = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
                let value = kv[1].trimmingCharacters(in: .whitespaces)
                if name == "content-length" { state.contentLength = Int(value) ?? 0 }
                if name == "range" { state.rangeHeader = value }
            }
        }
        guard let headerEnd = state.headerEnd else { return false }
        let bodyAvailable = state.buffer.count - headerEnd
        if state.method == "POST", bodyAvailable < state.contentLength { return false }
        let body = state.contentLength > 0
            ? state.buffer.subdata(in: headerEnd..<min(state.buffer.count, headerEnd + state.contentLength))
            : Data()
        respond(conn, state: state, body: body)
        return true
    }

    private func respond(_ conn: NWConnection, state: ConnState, body: Data) {
        var path = state.rawPath
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        let decoded = path.removingPercentEncoding ?? path

        if decoded.hasPrefix("/__bridge/") {
            let method = String(decoded.dropFirst("/__bridge/".count))
            var args: [Any] = []
            if let obj = try? JSONSerialization.jsonObject(with: body),
               let dict = obj as? [String: Any], let arr = dict["args"] as? [Any] {
                args = arr
            }
            let result = bridge?.handle(method: method, args: args) ?? ""
            send(conn, status: 200, reason: "OK", contentType: "text/plain; charset=utf-8",
                 body: Data(result.utf8))
            return
        }

        // 静态资源：路径清洗（只拒绝真正的 "." / ".." 路径段；
        // 注意游戏里存在以 ".." 开头的合法文件名，见 BUILD_NOTES 自检补记），空路径 -> index.html
        var rel = decoded.hasPrefix("/") ? String(decoded.dropFirst()) : decoded
        if rel.isEmpty { rel = "index.html" }
        let segments = rel.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("..") || segments.contains(".") || rel.contains("\\") {
            send(conn, status: 403, reason: "Forbidden", contentType: "text/plain", body: Data())
            return
        }
        guard let fileURL = updater.resolveFile(rel),
              let data = try? Data(contentsOf: fileURL) else {
            send(conn, status: 404, reason: "Not Found", contentType: "text/plain", body: Data())
            return
        }
        let mime = LocalServer.mimeType(for: rel)
        // Range 支持（音频/视频拖动）
        if let rangeHeader = state.rangeHeader,
           let (start, end) = LocalServer.parseRange(rangeHeader, total: data.count) {
            let slice = data.subdata(in: start..<(end + 1))
            send(conn, status: 206, reason: "Partial Content", contentType: mime, body: slice,
                 extraHeaders: ["Content-Range": "bytes \(start)-\(end)/\(data.count)",
                                "Accept-Ranges": "bytes"])
            return
        }
        send(conn, status: 200, reason: "OK", contentType: mime, body: data,
             extraHeaders: ["Accept-Ranges": "bytes"])
    }

    private func send(_ conn: NWConnection, status: Int, reason: String, contentType: String,
                      body: Data, extraHeaders: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n"
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var packet = Data(head.utf8)
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func parseRange(_ header: String, total: Int) -> (Int, Int)? {
        guard header.hasPrefix("bytes=") else { return nil }
        let spec = String(header.dropFirst("bytes=".count))
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int(parts[1]), suffix > 0 else { return nil }
            let start = max(0, total - suffix)
            return (start, total - 1)
        }
        guard let start = Int(parts[0]), start >= 0, start < total else { return nil }
        if parts[1].isEmpty { return (start, total - 1) }
        guard let end = Int(parts[1]), end >= start else { return nil }
        return (start, min(end, total - 1))
    }

    /// MIME 表（m/G.java 逐字）
    static func mimeType(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "webmanifest": return "application/manifest+json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "m4a": return "audio/mp4"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "txt": return "text/plain; charset=utf-8"
        case "mp4": return "video/mp4"
        default: return "application/octet-stream"
        }
    }
}
