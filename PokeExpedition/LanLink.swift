import Foundation
import Network

/// 局域网联机 —— 安卓 m/E.java + m/D.java（房主）+ m/C.java（加入/发送）的复刻（契约 §7.2）。
/// 协议逐字：裸 TCP、端口 47615、换行分帧、UTF-8；房主只 accept 一个连接；
/// 事件经 __lanNative(type, data)：open 时 data = side（"0" 房主 / "1" 加入方）。
final class LanLink {
    weak var bridge: Bridge?

    private let queue = DispatchQueue(label = "pokeexpedition.lan")
    private var listener: NWListener?
    private var connection: NWConnection?
    private var generation = 0
    private var lineBuf = Data()

    private func emit(_ type: String, _ data: String) {
        bridge?.lanCallback(type: type, data: data)
    }

    /// lanHost()：起监听并同步返回 {"ip":..., "port":47615}
    func host() -> String {
        var result = ""
        queue.sync {
            generation += 1
            let gen = generation
            teardownLocked()
            let params = NWParameters.tcp
            guard let listener = try? NWListener(using: params, on: 47615) else {
                result = jsonStringify(["ip": LanLink.localSiteIPv4(), "port": 47615])
                return
            }
            self.listener = listener
            listener.newConnectionHandler = { [weak self] conn in
                guard let self = self, self.generation == gen else { conn.cancel(); return }
                // 只 accept 一个连接，随后关监听（m/D.java）
                self.listener?.cancel()
                self.listener = nil
                self.setup(conn, side: 0, gen: gen)
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let err) = state, self?.generation == gen {
                    self?.emit("error", err.localizedDescription)
                }
            }
            listener.start(queue: queue)
            result = jsonStringify(["ip": LanLink.localSiteIPv4(), "port": 47615])
        }
        return result
    }

    /// lanJoin(ip)：异步连接，超时由 NWConnection 默认行为控制（安卓为 5000ms）
    func join(_ ip: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.generation += 1
            let gen = self.generation
            self.teardownLocked()
            let conn = NWConnection(to: NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: 47615),
                                    using: NWParameters.tcp)
            conn.stateUpdateHandler = { [weak self] state in
                guard let self = self, self.generation == gen else { return }
                switch state {
                case .ready:
                    self.setup(conn, side: 1, gen: gen)
                case .failed(let err):
                    self.emit("error", err.localizedDescription)
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
            self.connection = conn
        }
    }

    private func setup(_ conn: NWConnection, side: Int, gen: Int) {
        connection = conn
        lineBuf = Data()
        if conn.state != .ready {
            conn.stateUpdateHandler = { [weak self] state in
                guard let self = self, self.generation == gen else { return }
                if case .failed(let err) = state {
                    self.emit("error", err.localizedDescription)
                }
            }
            conn.start(queue: queue)
        }
        emit("open", String(side))
        receiveLoop(conn, gen: gen)
    }

    private func receiveLoop(_ conn: NWConnection, gen: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self, self.generation == gen else { return }
            if let data = data, !data.isEmpty {
                self.lineBuf.append(data)
                self.drainLines()
            }
            if isComplete || error != nil {
                self.emit("close", "")
                return
            }
            self.receiveLoop(conn, gen: gen)
        }
    }

    /// readLine 语义：按 \n 切行，行尾 \r 去掉
    private func drainLines() {
        while let idx = lineBuf.firstIndex(of: 0x0A) {
            var line = lineBuf.subdata(in: 0..<idx)
            lineBuf.removeSubrange(0...idx)
            if line.last == 0x0D { line.removeLast() }
            emit("msg", String(data: line, encoding: .utf8) ?? "")
        }
    }

    /// lanSend(text)：文本内 \n 替换为空格，追加 \n 发出（m/C.java case 1）
    func send(_ text: String) {
        queue.async { [weak self] in
            guard let self = self, let conn = self.connection else { return }
            let line = text.replacingOccurrences(of: "\n", with: " ") + "\n"
            conn.send(content: Data(line.utf8), completion: .contentProcessed { _ in })
        }
    }

    /// lanClose()：代际 +1 并全关（E.b()）
    func close() {
        queue.sync {
            generation += 1
            teardownLocked()
        }
    }

    private func teardownLocked() {
        listener?.cancel()
        listener = nil
        connection?.cancel()
        connection = nil
        lineBuf = Data()
    }

    /// 本机首个 site-local IPv4（扫 up、非 loopback 网卡，与安卓 j0.lanHost 取址规则一致）
    static func localSiteIPv4() -> String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return "" }
        defer { freeifaddrs(head) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = cur.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                        nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            if isSiteLocal(ip) { return ip }
        }
        return ""
    }

    private static func isSiteLocal(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192, parts[1] == 168 { return true }
        if parts[0] == 172, (16...31).contains(parts[1]) { return true }
        return false
    }
}
