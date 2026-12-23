import Foundation

/// 存档存储 —— 安卓 m/f0.java（存储）+ m/b0.java（封签数学）的 Swift 复刻。
/// 算法出处与逐字规格见 BRIDGE_CONTRACT §2.2 / §2.3，本文件只做等价实现。
final class SaveStore {

    struct Integrity {
        var state: String = "ok"      // ok / unverified / tampered
        var since: Int64 = 0
        var reason: String = ""
        var epoch: Int = 0
    }

    enum VerifyKind: String {
        case ok, bad, nokey, missing
    }

    struct ImportResult {
        var kind: String              // verified / unverified / bad
        var snapshot: [String: Any]
        var state: String?
        var reason: String?
        var summary: String
    }

    /// 导出文件内置防伪密钥（dex m/s.java case 2 的写死常量，全体玩家共享，见契约 §2.3）
    static let exportKey: Data = {
        let hex = "285573aa3fd80d1883c75a8173806d0063b89b51f166708446586fc4209440ae"
        var data = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            data.append(UInt8(hex[idx..<next], radix: 16)!)
            idx = next
        }
        return data
    }()

    static let stateRank = ["ok": 0, "unverified": 1, "tampered": 2]

    let dir: URL                      // Application Support/PokeExpedition/saves
    let keyProvider = DeviceKeyProvider()
    private(set) var integrity = Integrity()
    /// f0.l 的等价物：刚强制恢复后置位，期间 writeSave 直接回 "ok" 不落盘，防止旧页面把恢复结果冲掉
    private var sealedFlag = false
    private let queue = DispatchQueue(label = "pokeexpedition.savestore")

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("PokeExpedition/saves", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: tamperedDir, withIntermediateDirectories: true)
        _ = keyProvider.loadKey()
        loadIntegrity()
    }

    // MARK: - 文件路径

    private var currentURL: URL { dir.appendingPathComponent("current.json") }
    private var bakURL: URL { dir.appendingPathComponent("current.json.bak") }
    private var tmpURL: URL { dir.appendingPathComponent("current.json.tmp") }
    private var integrityURL: URL { dir.appendingPathComponent("integrity.json") }
    private var backupsDir: URL { dir.appendingPathComponent("backups", isDirectory: true) }
    private var tamperedDir: URL { dir.appendingPathComponent("tampered", isDirectory: true) }

    // MARK: - 摘要与封签（b0.b / f0.r / b0.l）

    /// b0.b：键升序；逐键 frame(键)+frame(值)；frame = 十进制字节数 + ":" + 字节 + ","；SHA-256 hex。
    func digest(of data: [String: Any]) -> String {
        let keys = data.keys.sorted()
        var buf = Data()
        for k in keys {
            let v = (data[k] as? String) ?? ""
            appendFrame(&buf, utf8Data(k))
            appendFrame(&buf, utf8Data(v))
        }
        return sha256Hex(buf)
    }

    private func appendFrame(_ buf: inout Data, _ bytes: Data) {
        buf.append(Data("\(bytes.count):".utf8))
        buf.append(bytes)
        buf.append(Data(",".utf8))
    }

    /// f0.r：{v:2, digest, state, epoch, mac} 或无密钥时 {v:2, digest, nokey:1}
    func makeSeal(for data: [String: Any]) -> [String: Any] {
        let d = digest(of: data)
        guard let key = keyProvider.key else {
            return ["v": 2, "digest": d, "nokey": 1]
        }
        let msg = "seal\n\(d)\n\(integrity.state)\n\(integrity.epoch)"
        return ["v": 2, "digest": d, "state": integrity.state, "epoch": integrity.epoch,
                "mac": hmacSHA256Hex(key: key, message: utf8Data(msg))]
    }

    /// b0.l：验封。snapshot 内无 seal -> missing；结构/摘要/ mac 不符 -> bad；nokey 封签 -> nokey。
    func verify(_ snapshot: [String: Any]) -> VerifyKind {
        guard let seal = snapshot["seal"] as? [String: Any] else { return .missing }
        guard let v = seal["v"] as? Int, v == 2,
              let d = seal["digest"] as? String else { return .bad }
        let data = (snapshot["data"] as? [String: Any]) ?? [:]
        guard digest(of: data) == d else { return .bad }
        if let nokey = seal["nokey"] as? Int, nokey == 1 { return .nokey }
        guard let state = seal["state"] as? String, SaveStore.stateRank[state] != nil,
              let epoch = seal["epoch"] as? Int, epoch >= 0,
              let mac = seal["mac"] as? String,
              let key = keyProvider.key else { return .bad }
        let msg = "seal\n\(d)\n\(state)\n\(epoch)"
        let expect = hmacSHA256Hex(key: key, message: utf8Data(msg))
        return constantTimeEquals(expect, mac) ? .ok : .bad
    }

    // MARK: - 完整性记录（integrity.json）

    private func loadIntegrity() {
        integrity.since = nowMillis()
        guard let text = try? String(contentsOf: integrityURL, encoding: .utf8),
              let rec = jsonParseObject(text),
              let state = rec["state"] as? String, SaveStore.stateRank[state] != nil else { return }
        integrity.state = state
        integrity.since = (rec["since"] as? Int64) ?? integrity.since
        integrity.reason = (rec["reason"] as? String) ?? ""
        integrity.epoch = (rec["epoch"] as? Int) ?? 0
        // mac 校验（有密钥且记录带 mac 时）：对不上视为记录被动过
        if let key = keyProvider.key, let mac = rec["mac"] as? String {
            let msg = "integrity\n\(integrity.state)\n\(integrity.since)\n\(integrity.reason)\n\(integrity.epoch)"
            if !constantTimeEquals(hmacSHA256Hex(key: key, message: utf8Data(msg)), mac) {
                integrity.state = "tampered"
                integrity.reason = "完整性记录校验失败"
            }
        }
    }

    private func persistIntegrity() {
        var rec: [String: Any] = ["v": 2, "state": integrity.state, "since": integrity.since,
                                  "reason": integrity.reason, "epoch": integrity.epoch]
        if let key = keyProvider.key {
            let msg = "integrity\n\(integrity.state)\n\(integrity.since)\n\(integrity.reason)\n\(integrity.epoch)"
            rec["mac"] = hmacSHA256Hex(key: key, message: utf8Data(msg))
        }
        try? jsonStringify(rec).write(to: integrityURL, atomically: true, encoding: .utf8)
    }

    /// 状态只许变差（b0.n 的序比较）；force=true 时直接设定（显式恢复动作）。
    func setState(_ state: String, reason: String, force: Bool = false) {
        let newRank = SaveStore.stateRank[state] ?? 0
        let curRank = SaveStore.stateRank[integrity.state] ?? 0
        if force || newRank >= curRank {
            integrity.state = state
            integrity.reason = reason
            integrity.since = nowMillis()
            persistIntegrity()
        }
    }

    // MARK: - 读写主链（f0.i / writeSave）

    private func readSnapshotFile(_ url: URL) -> [String: Any]? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return jsonParseObject(text)
    }

    /// 原子写：tmp -> current，旧 current -> bak（与安卓一致）
    private func atomicWrite(_ snapshot: [String: Any]) throws {
        let text = jsonStringify(snapshot)
        try text.write(to: tmpURL, atomically: false, encoding: .utf8)
        let fm = FileManager.default
        if fm.fileExists(atPath: bakURL.path) { try? fm.removeItem(at: bakURL) }
        if fm.fileExists(atPath: currentURL.path) { try fm.moveItem(at: currentURL, to: bakURL) }
        try fm.moveItem(at: tmpURL, to: currentURL)
    }

    /// loadSave() -> f0.i()：验封读取链，坏档留档 tampered/ 并逐级回退。
    func loadSave() -> String {
        return queue.sync {
            sealedFlag = false
            let candidates: [URL] = [currentURL, bakURL, tmpURL]
            var sawBad = false
            for url in candidates {
                guard let snap = readSnapshotFile(url) else { continue }
                switch verify(snap) {
                case .ok, .nokey:
                    if url != currentURL {
                        try? atomicWrite(snap)   // 回退结果扶正为 current
                    }
                    return jsonStringify(snap)
                case .bad:
                    sawBad = true
                    archiveTampered(url)
                case .missing:
                    // 无封签的老格式：当作未验证接受（与安卓对 format 1 老档的态度一致）
                    setState("unverified", reason: "存档没有封签（旧版本存档）")
                    if url != currentURL { try? atomicWrite(snap) }
                    return jsonStringify(snap)
                }
            }
            if sawBad {
                setState("tampered", reason: "存档封签校验未通过")
                // 最后兜底：最近一份能验过的自动备份
                if let backup = newestValidBackup() {
                    try? atomicWrite(backup)
                    return jsonStringify(backup)
                }
            }
            return ""
        }
    }

    private func archiveTampered(_ url: URL) {
        let fm = FileManager.default
        let dest = tamperedDir.appendingPathComponent("tampered-\(backupTimestamp()).json")
        try? fm.moveItem(at: url, to: dest)
        prune(dir: tamperedDir, keep: 10)
    }

    /// writeSave(json)：删 force -> 封签 -> 原子写。返回 "ok" / "invalid snapshot" / "error: …"
    func writeSave(_ json: String) -> String {
        return queue.sync {
            if sealedFlag { return "ok" }
            guard var snap = jsonParseObject(json),
                  let data = snap["data"] as? [String: Any] else { return "invalid snapshot" }
            snap.removeValue(forKey: "force")
            snap["seal"] = makeSeal(for: data)
            do {
                try atomicWrite(snap)
                return "ok"
            } catch {
                return "error: \(error.localizedDescription)"
            }
        }
    }

    /// saveCheck(json)：页面数据摘要 vs 原生存储摘要。
    func saveCheck(_ json: String) -> String {
        return queue.sync {
            let pageData = (jsonParseObject(json)?["data"] as? [String: Any]) ?? [:]
            guard let stored = readSnapshotFile(currentURL),
                  let storedData = stored["data"] as? [String: Any] else {
                let match = pageData.isEmpty
                if !pageData.isEmpty {
                    setState("unverified", reason: "本机的存档文件不见了，用的是游戏页面里的存档")
                }
                return jsonStringify(["match": match, "native": "missing"])
            }
            let match = digest(of: pageData) == digest(of: storedData)
            return jsonStringify(["match": match, "native": integrity.state])
        }
    }

    /// saveIntegrity()：{state, since, reason}（不含 epoch，与安卓一致）
    func saveIntegrity() -> String {
        return queue.sync {
            jsonStringify(["state": integrity.state, "since": integrity.since, "reason": integrity.reason])
        }
    }

    /// newGame()：manual 备份 -> 删 current/tmp/bak -> epoch+1 -> 状态重置 ok。返回 "ok"
    func newGame() -> String {
        return queue.sync {
            makeBackupLocked(prefix: "manual")
            let fm = FileManager.default
            for url in [currentURL, bakURL, tmpURL] { try? fm.removeItem(at: url) }
            integrity.epoch += 1
            integrity.state = "ok"
            integrity.reason = ""
            integrity.since = nowMillis()
            persistIntegrity()
            sealedFlag = false
            return "ok"
        }
    }

    /// f0.o 强制写入：rev 取 max(旧,新)+1、置 force:1、按给定 state/reason 重封签。
    @discardableResult
    func forceRestore(_ snapshotIn: [String: Any], state: String, reason: String) -> Bool {
        return queue.sync {
            var snap = snapshotIn
            guard let data = snap["data"] as? [String: Any] else { return false }
            let oldRev = (readSnapshotFile(currentURL)?["rev"] as? Int) ?? 0
            let newRev = (snap["rev"] as? Int) ?? 0
            snap["rev"] = max(oldRev, newRev) + 1
            snap["force"] = 1
            setState(state, reason: reason, force: true)
            snap["seal"] = makeSeal(for: data)
            do {
                try atomicWrite(snap)
                sealedFlag = true
                return true
            } catch { return false }
        }
    }

    /// restoreSnapshot(json)：云恢复入口。返回 "ok" / "存档无效" / "这不是有效的宝可梦远征存档"
    func restoreSnapshot(_ json: String) -> String {
        guard let snap = jsonParseObject(json) else { return "这不是有效的宝可梦远征存档" }
        guard snap["data"] is [String: Any] else { return "存档无效" }
        let ok = forceRestore(snap, state: "unverified", reason: "从云端恢复的存档（没有服务器签名）")
        return ok ? "ok" : "存档无效"
    }

    // MARK: - 备份（backups/）

    private func makeBackupLocked(prefix: String) {
        guard let snap = readSnapshotFile(currentURL) else { return }
        let name = "\(prefix)-\(backupTimestamp()).json"
        try? jsonStringify(snap).write(to: backupsDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        pruneBackups()
    }

    func makeBackup(prefix: String) {
        queue.sync { makeBackupLocked(prefix: prefix) }
    }

    /// 切后台时调用：数据摘要变了才留一份 auto 备份（auto 保留 15 份，pruneBackups 内处理）
    func autoBackupIfChanged() {
        queue.sync {
            guard let snap = readSnapshotFile(currentURL),
                  let data = snap["data"] as? [String: Any] else { return }
            let d = digest(of: data)
            let key = "savestore.lastAutoBackupDigest"
            if UserDefaults.standard.string(forKey: key) == d { return }
            UserDefaults.standard.set(d, forKey: key)
            makeBackupLocked(prefix: "auto")
        }
    }

    private func pruneBackups() {
        let limits: [(String, Int)] = [("auto", 15), ("manual", 10), ("update-v", 5)]
        for (prefix, limit) in limits {
            let files = backupFiles().filter { $0.hasPrefix(prefix + "-") || $0.hasPrefix(prefix) }
            if files.count > limit {
                for name in files.dropFirst(limit) {
                    try? FileManager.default.removeItem(at: backupsDir.appendingPathComponent(name))
                }
            }
        }
    }

    private func prune(dir: URL, keep: Int) {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted(by: >)
        for name in files.dropFirst(keep) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// 备份文件名列表（新 -> 旧）
    func backupFiles() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: backupsDir.path)) ?? []
        return files.filter { $0.hasSuffix(".json") }.sorted(by: >)
    }

    private func newestValidBackup() -> [String: Any]? {
        for name in backupFiles() {
            if let snap = readSnapshotFile(backupsDir.appendingPathComponent(name)) {
                let kind = verify(snap)
                if kind == .ok || kind == .nokey { return snap }
            }
        }
        return nil
    }

    /// 从备份恢复（原生菜单用）：验得过的备份原样扶正；验不过拒绝。
    func restoreBackup(named name: String) -> Bool {
        return queue.sync {
            guard let snap = readSnapshotFile(backupsDir.appendingPathComponent(name)) else { return false }
            let kind = verify(snap)
            guard kind == .ok || kind == .nokey else { return false }
            if let seal = snap["seal"] as? [String: Any], let st = seal["state"] as? String {
                setState(st, reason: "从自动备份恢复", force: true)
            }
            do { try atomicWrite(snap); sealedFlag = true; return true } catch { return false }
        }
    }

    // MARK: - 导出 / 导入（b0.c / b0.j / f0.e）

    /// 导出文本（f0.f -> b0.c）。无存档返回 nil。
    func exportText() -> String? {
        return queue.sync {
            guard let snap = readSnapshotFile(currentURL),
                  let data = snap["data"] as? [String: Any] else { return nil }
            let clean: [String: Any] = [
                "format": (snap["format"] as? Int) ?? 1,
                "rev": (snap["rev"] as? Int) ?? 0,
                "savedAt": (snap["savedAt"] as? Int64) ?? 0,
                "data": data,
            ]
            var out: [String: Any] = ["format": 2, "kind": "pokeexpedition-save", "snapshot": clean]
            if integrity.state == "ok", keyProvider.key != nil {
                out["mac"] = hmacSHA256Hex(key: SaveStore.exportKey, message: utf8Data(digest(of: data)))
            } else {
                out["integrity"] = ["state": integrity.state == "ok" ? "unverified" : integrity.state,
                                    "since": integrity.since, "reason": integrity.reason]
            }
            return jsonStringify(out)
        }
    }

    /// 导入校验（b0.j）。不是存档文件返回 nil；bad 表示校验码对不上。
    func verifyImport(_ text: String) -> ImportResult? {
        guard let root = jsonParseObject(text) else { return nil }
        // format 2 导出文件
        if (root["format"] as? Int) == 2, (root["kind"] as? String) == "pokeexpedition-save",
           let snap = root["snapshot"] as? [String: Any], let data = snap["data"] as? [String: Any] {
            if let mac = root["mac"] as? String {
                let expect = hmacSHA256Hex(key: SaveStore.exportKey, message: utf8Data(digest(of: data)))
                if constantTimeEquals(expect, mac) {
                    return ImportResult(kind: "verified", snapshot: snap, state: nil, reason: nil,
                                        summary: summary(of: snap))
                }
                return ImportResult(kind: "bad", snapshot: snap, state: nil, reason: nil, summary: summary(of: snap))
            }
            let embedded = root["integrity"] as? [String: Any]
            return ImportResult(kind: "unverified", snapshot: snap,
                                state: embedded?["state"] as? String,
                                reason: embedded?["reason"] as? String,
                                summary: summary(of: snap))
        }
        // format 1 老快照：用设备密钥验封 + epoch 一致才算 verified
        if let data = root["data"] as? [String: Any], root["seal"] is [String: Any] {
            let kind = verify(root)
            let sealEpoch = (root["seal"] as? [String: Any])?["epoch"] as? Int
            if kind == .ok, sealEpoch == integrity.epoch {
                return ImportResult(kind: "verified", snapshot: root, state: nil, reason: nil, summary: summary(of: root))
            }
            if kind == .bad {
                return ImportResult(kind: "bad", snapshot: root, state: nil, reason: nil, summary: summary(of: root))
            }
            _ = data
            return ImportResult(kind: "unverified", snapshot: root,
                                state: (root["seal"] as? [String: Any])?["state"] as? String,
                                reason: nil, summary: summary(of: root))
        }
        return nil
    }

    /// f0.e 的摘要等价物：数据项数 + 档案信息（原文案含档案名/经验/徽章数，键名在游戏数据内，
    /// 这里只做不依赖具体键的通用摘要：项数与保存时间）。
    func summary(of snapshot: [String: Any]) -> String {
        let count = (snapshot["data"] as? [String: Any])?.count ?? 0
        let savedAt = (snapshot["savedAt"] as? Int64) ?? 0
        if savedAt > 0 {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "yyyy-MM-dd HH:mm"
            return "\(count) 项数据 · 保存于 \(f.string(from: Date(timeIntervalSince1970: TimeInterval(savedAt) / 1000)))"
        }
        return "\(count) 项数据"
    }
}
