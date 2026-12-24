import Foundation
import Network
import CryptoKit
import Security

/// 原生 WebSocket —— 安卓手写客户端 m/Z.java + m/n0.java 的复刻（契约 §7.1）。
/// 不用 URLSessionWebSocketTask：握手头、帧策略、心跳与上限都要与安卓逐字一致。
final class WSConnection {
    let connId: Int
    let slot: Int
    weak var manager: NetManager?

    private let queue: DispatchQueue
    private var conn: NWConnection?
    private var recvBuf = Data()
    private var fragBuf = Data()
    private var fragOpcode: UInt8 = 0
    private var handshaken = false
    private var finished = false          // 已发过 close/error 事件
    private var sentClose = false
    private var expectedAccept = ""
    private var wsKey = ""
    private var lastRecvAt = Date()
    private var heartbeat: DispatchSourceTimer?

    private static let maxMessage = 1024 * 1024      // 接收单条上限 1 MiB
    private static let maxSend = 65536               // 发送单条上限 64 KB

    init(connId: Int, slot: Int, queue: DispatchQueue) {
        self.connId = connId
        self.slot = slot
        self.queue = queue
    }

    // MARK: - URL 白名单 + 私服改写（n0.h 的私服版，与安卓 WsClient.resolveTarget 同一套）

    struct Target {
        var endpointHost: String    // 实际连接的地址（永远是家里私服）
        var hostHeader: String      // 握手 Host 头
        var requestTarget: String   // path + query（改写时原样保留）
    }

    /// 私服版（build 8 起）：对战 WS 只许落家里私服 192.168.3.123:8000（明文 ws）。
    /// 放行并改写的入站形状（其余一律拒绝）：
    ///  (a) ws://192.168.3.123:8000/api/battle/v1/ws —— 私服直连（www 已打私服补丁时）；
    ///  (b) wss://poke-ex.lozumi.com 或其子域 + 同路径 —— 官方形状（热更新覆盖 www 后
    ///      JS 仍会拼这个地址）：只改写落点、保留 path+query，绝不真连官方；
    ///  (c) http(s)://192.168.3.123:8000 + 同路径 —— appIdentity.base 已改私服 http，
    ///      未打补丁的 wsUrl() 把 http 拼不成 ws: 时的兜底形状。
    /// 三种形状的实际连接目标完全一致：192.168.3.123:8000 明文 TCP。
    static func validateURL(_ href: String) -> Target? {
        guard !href.isEmpty, href.count <= 512,
              href.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value < 127 }) else { return nil }
        let pattern = "^(wss?|https?)://([^/?#]+)(/[^?#]*)(\\?[A-Za-z0-9_.~=&%-]*)?$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: href, range: NSRange(href.startIndex..., in: href)) else { return nil }
        func group(_ i: Int) -> String {
            let r = m.range(at: i)
            guard r.location != NSNotFound, let range = Range(r, in: href) else { return "" }
            return String(href[range])
        }
        let scheme = group(1)
        let host = group(2)
        let path = group(3)
        let query = group(4)
        guard path == "/api/battle/v1/ws" else { return nil }
        let server = Target(endpointHost: "192.168.3.123",
                            hostHeader: "192.168.3.123:8000",
                            requestTarget: path + query)
        // (a)/(c) 私服直连形状
        if host == "192.168.3.123:8000" || host == "192.168.3.123" {
            guard scheme == "ws" || scheme == "http" || scheme == "https" else { return nil }
            return server
        }
        // (b) 官方形状 -> 改写到私服（子域标签校验沿用原 n0.h 白名单，不放宽）
        guard scheme == "wss" else { return nil }
        let base = "poke-ex.lozumi.com"
        if host == base {
            return server
        } else if host.hasSuffix("." + base) {
            let prefix = String(host.dropLast(base.count))   // 含结尾 "."
            guard let labelRe = try? NSRegularExpression(pattern: "^([a-z0-9-]+\\.)+$"),
                  labelRe.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)) != nil
            else { return nil }
            for label in prefix.dropLast().split(separator: ".") {
                if label.hasPrefix("-") || label.hasSuffix("-") { return nil }
            }
            return server
        } else { return nil }
    }

    // MARK: - 连接与握手

    func open(target: Target, headersJson: String) {
        // 私服是局域网明文 ws：普通 TCP，不上 TLS（validateURL 只产出私服目标，端口写死 8000）。
        let params = NWParameters.tcp
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(target.endpointHost), port: 8000)
        let c = NWConnection(to: endpoint, using: params)
        conn = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.sendHandshake(target: target, headersJson: headersJson)
                self.receiveLoop()
            case .failed(let err):
                self.failBeforeOpen("连接失败：\(err.localizedDescription)")
            case .cancelled:
                break
            default:
                break
            }
        }
        c.start(queue: queue)
    }

    private func sendHandshake(target: Target, headersJson: String) {
        var keyBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes)
        wsKey = Data(keyBytes).base64EncodedString()
        let acceptSrc = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        expectedAccept = Data(Insecure.SHA1.hash(data: Data(acceptSrc.utf8))).base64EncodedString()

        var lines: [String] = []
        lines.append("GET \(target.requestTarget) HTTP/1.1")
        lines.append("Host: \(target.hostHeader)")
        lines.append("Upgrade: websocket")
        lines.append("Connection: Upgrade")
        lines.append("Sec-WebSocket-Key: \(wsKey)")
        lines.append("Sec-WebSocket-Version: 13")
        lines.append("User-Agent: PokeExpedition/3.1.0 (Android)")
        // headersJson 只放行 X-Play-Id（n0.e）
        if let obj = jsonParseObject(headersJson), let pid = obj["X-Play-Id"] as? String,
           !pid.isEmpty, pid.count <= 200,
           pid.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7F }) {
            lines.append("X-Play-Id: \(pid)")
        }
        if let token = TokenStore.shared.token {
            lines.append("Authorization: Bearer \(token)")
        }
        let request = lines.joined(separator: "\r\n") + "\r\n\r\n"
        conn?.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
    }

    // MARK: - 接收与帧解析

    private func receiveLoop() {
        conn?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.lastRecvAt = Date()
                self.recvBuf.append(data)
                if self.handshaken { self.processFrames() } else { self.processHandshake() }
            }
            if isComplete || error != nil {
                self.transportEnded()
                return
            }
            if !self.finished || self.handshaken {
                self.receiveLoop()
            }
        }
    }

    private func processHandshake() {
        let marker = Data([13, 10, 13, 10])
        guard let range = recvBuf.range(of: marker) else {
            if recvBuf.count > 16384 { failBeforeOpen("服务器的回应太长") }
            return
        }
        let headData = recvBuf.subdata(in: 0..<range.lowerBound)
        recvBuf.removeSubrange(0..<range.upperBound)
        let head = String(data: headData, encoding: .utf8) ?? ""
        let lines = head.components(separatedBy: "\r\n")
        var status = 0
        if let first = lines.first,
           let re = try? NSRegularExpression(pattern: "^HTTP/1\\.1 (\\d{3})\\b"),
           let m = re.firstMatch(in: first, range: NSRange(first.startIndex..., in: first)),
           let r = Range(m.range(at: 1), in: first) {
            status = Int(first[r]) ?? 0
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        guard status == 101 else {
            failBeforeOpen("服务器拒绝了连接（\(status)）", status: status)
            return
        }
        guard (headers["upgrade"] ?? "").lowercased() == "websocket",
              (headers["connection"] ?? "").lowercased().contains("upgrade") else {
            failBeforeOpen("服务器没有切换到 WebSocket")
            return
        }
        guard headers["sec-websocket-accept"] == expectedAccept else {
            failBeforeOpen("Sec-WebSocket-Accept 不对")
            return
        }
        handshaken = true
        manager?.emit(type: "open", data: "", connId: connId)
        startHeartbeat()
        processFrames()
    }

    private func processFrames() {
        while true {
            guard recvBuf.count >= 2 else { return }
            let b0 = recvBuf[0], b1 = recvBuf[1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var len = Int(b1 & 0x7F)
            var offset = 2
            if len == 126 {
                guard recvBuf.count >= 4 else { return }
                len = (Int(recvBuf[2]) << 8) | Int(recvBuf[3])
                offset = 4
            } else if len == 127 {
                guard recvBuf.count >= 10 else { return }
                var v = 0
                for i in 0..<8 { v = (v << 8) | Int(recvBuf[2 + i]) }
                len = v
                offset = 10
            }
            if masked { closeWithError(code: 1002, reason: "服务器帧不应带掩码"); return }
            guard recvBuf.count >= offset + len else { return }
            let payload = recvBuf.subdata(in: offset..<(offset + len))
            recvBuf.removeSubrange(0..<(offset + len))
            if !handleFrame(fin: fin, opcode: opcode, payload: payload) { return }
        }
    }

    private func handleFrame(fin: Bool, opcode: UInt8, payload: Data) -> Bool {
        switch opcode {
        case 0x9:   // ping -> pong
            sendFrame(opcode: 0xA, payload: payload)
            return true
        case 0xA:   // pong
            return true
        case 0x8:   // close
            var code = 1005
            var reason = ""
            if payload.count >= 2 {
                code = (Int(payload[0]) << 8) | Int(payload[1])
                if payload.count > 2 { reason = String(data: payload.subdata(in: 2..<payload.count), encoding: .utf8) ?? "" }
            }
            if !sentClose { sendFrame(opcode: 0x8, payload: payload) }
            emitClose(code: code, reason: reason)
            shutdown()
            return false
        case 0x1, 0x2, 0x0:
            if opcode != 0x0 {
                fragOpcode = opcode
                fragBuf = payload
            } else {
                fragBuf.append(payload)
            }
            if fragBuf.count > WSConnection.maxMessage {
                closeWithError(code: 1009, reason: "消息太大")
                return false
            }
            if fin {
                let message = fragBuf
                fragBuf = Data()
                if fragOpcode == 0x1 {
                    manager?.emit(type: "message", data: String(data: message, encoding: .utf8) ?? "", connId: connId)
                }
            }
            return true
        default:
            closeWithError(code: 1002, reason: "未知 opcode")
            return false
        }
    }

    private func sendFrame(opcode: UInt8, payload: Data) {
        var frame = Data()
        frame.append(0x80 | opcode)
        var key = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, key.count, &key)
        let len = payload.count
        if len < 126 {
            frame.append(0x80 | UInt8(len))
        } else if len <= 0xFFFF {
            frame.append(0x80 | 126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(0x80 | 127)
            for i in (0..<8).reversed() { frame.append(UInt8((len >> (8 * i)) & 0xFF)) }
        }
        frame.append(contentsOf: key)
        var masked = payload
        for i in 0..<masked.count { masked[i] ^= key[i % 4] }
        frame.append(masked)
        conn?.send(content: frame, completion: .contentProcessed { _ in })
    }

    // MARK: - 心跳与超时（15s ping / 45s 读超时，与 Z 的常量一致）

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self = self, !self.finished else { return }
            if Date().timeIntervalSince(self.lastRecvAt) > 45 {
                self.emitClose(code: 1006, reason: "连接超时")
                self.shutdown()
                return
            }
            self.sendFrame(opcode: 0x9, payload: Data())
        }
        timer.resume()
        heartbeat = timer
    }

    // MARK: - 对外操作

    func sendText(_ text: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.handshaken, !self.finished else {
                self.manager?.emit(type: "error",
                                   data: jsonStringify(["code": 0, "reason": "连接未打开"]),
                                   connId: self.connId)
                return
            }
            let data = Data(text.utf8)
            if data.count > WSConnection.maxSend {
                self.sendFrame(opcode: 0x8, payload: self.closePayload(code: 1009, reason: "消息太大（最多 64 KB）"))
                self.emitClose(code: 1009, reason: "消息太大（最多 64 KB）")
                self.shutdown()
                return
            }
            self.sendFrame(opcode: 0x1, payload: data)
        }
    }

    func close() {
        queue.async { [weak self] in
            guard let self = self, !self.finished else { return }
            if self.handshaken, !self.sentClose {
                self.sentClose = true
                self.sendFrame(opcode: 0x8, payload: self.closePayload(code: 1000, reason: ""))
            }
            self.emitClose(code: 1000, reason: "")
            self.shutdown()
        }
    }

    private func closePayload(code: Int, reason: String) -> Data {
        var d = Data([UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)])
        d.append(Data(reason.utf8))
        return d
    }

    private func closeWithError(code: Int, reason: String) {
        if handshaken, !sentClose {
            sentClose = true
            sendFrame(opcode: 0x8, payload: closePayload(code: code, reason: reason))
        }
        emitClose(code: code, reason: reason)
        shutdown()
    }

    private func failBeforeOpen(_ reason: String, status: Int? = nil) {
        guard !finished else { return }
        var obj: [String: Any] = ["code": 0, "reason": reason]
        if let status = status { obj["status"] = status }
        manager?.emit(type: "error", data: jsonStringify(obj), connId: connId)
        finished = true
        heartbeat?.cancel()
        conn?.cancel()
        manager?.connectionEnded(self)
    }

    private func emitClose(code: Int, reason: String) {
        guard !finished else { return }
        finished = true
        manager?.emit(type: "close", data: jsonStringify(["code": code, "reason": reason]), connId: connId)
    }

    private func transportEnded() {
        if handshaken, !finished {
            emitClose(code: 1006, reason: "")
        } else if !handshaken, !finished {
            failBeforeOpen("连接断开")
            return
        }
        shutdown()
    }

    private func shutdown() {
        heartbeat?.cancel()
        conn?.cancel()
        manager?.connectionEnded(self)
    }
}

/// 两个 WS 槽位的管理（安卓 MainActivity.g()/h() 两个 Z 实例）：
/// 槽位 0 的 connId 从 1 起，槽位 1 从 1048576 起（首个连接 1048577）。
final class NetManager {
    weak var bridge: Bridge?

    private let queue = DispatchQueue(label: "pokeexpedition.ws")
    private var counters: [Int: Int] = [0: 0, 1: 1048576]
    private var connections: [Int: WSConnection] = [:]     // connId -> conn
    private var currentBySlot: [Int: Int] = [:]            // slot -> 最近 connId

    func emit(type: String, data: String, connId: Int) {
        bridge?.netCallback(type: type, data: data, connId: connId)
    }

    func connectionEnded(_ conn: WSConnection) {
        queue.async { [weak self] in
            self?.connections.removeValue(forKey: conn.connId)
            if self?.currentBySlot[conn.slot] == conn.connId {
                self?.currentBySlot.removeValue(forKey: conn.slot)
            }
        }
    }

    /// netOpen（槽位 0）成功返回 "ok"；netOpenSlot 返回 "ok:<connId>"。失败返回错误串。
    func open(slot: Int, href: String, headersJson: String) -> String {
        guard let target = WSConnection.validateURL(href) else { return "不允许的地址" }
        var result = ""
        queue.sync {
            let next = (counters[slot] ?? 0) + 1
            counters[slot] = next
            currentBySlot[slot] = next
            // 私服版（build 8 起）：恢复真实连接（目标已由 validateURL 钉死私服）。
            let conn = WSConnection(connId: next, slot: slot, queue: queue)
            conn.manager = self
            connections[next] = conn
            conn.open(target: target, headersJson: headersJson)
            result = slot == 0 ? "ok" : "ok:\(next)"
        }
        return result
    }

    func send(slot: Int, text: String) {
        queue.sync {
            guard let id = currentBySlot[slot], let conn = connections[id] else {
                emit(type: "error", data: jsonStringify(["code": 0, "reason": "连接未打开"]),
                     connId: slot == 1 ? 1048576 : 0)
                return
            }
            conn.sendText(text)
        }
    }

    func closeSlot(_ slot: Int) {
        queue.sync {
            let targets = connections.values.filter { $0.slot == slot }
            for conn in targets { conn.close() }
        }
    }
}
