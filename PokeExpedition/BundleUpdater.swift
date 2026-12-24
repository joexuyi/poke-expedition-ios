import Foundation
import CryptoKit

/// 资源热更新 —— 安卓 m/w.java（BundleManager）的复刻（契约 §5）。
/// 与安卓的唯一有意差异：v1 不下增量 zip 包，统一走代码里本来就有的
/// 单文件内容寻址通道 objects/<sha256><ext>（安卓在无匹配增量包时走同一路径）。
final class BundleUpdater {
    weak var bridge: Bridge?

    static let channelURL = "https://poke-ex.lozumi.com/api/v1/channels/stable.json"
    static let latestURL = "https://poke-ex.lozumi.com/api/v1/latest.json"
    /// 频道验签公钥（m/w.java g，base64 SubjectPublicKeyInfo，EC P-256）
    static let channelPubKeyB64 = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEGdDVRXhKBodhOo5Nvd8cNLsEP+MQuKDk39zsD6KyhxvoS9fHlh4700c4PfkJocOI5Srpu+RHd11h31aOqd04WA=="
    static let hotupdateUA = "PokeExpedition (Android; hotupdate)"
    static let builtinCode = 188
    static let apkVersionCode = 62
    static let nativeApi = 4

    /// 内置 www 目录（App 包内，由 fetch_www.sh 注入）
    let wwwDir: URL
    /// 热更新根目录：Application Support/PokeExpedition/hotupdate
    let rootDir: URL

    private let queue = DispatchQueue(label: "pokeexpedition.bundle")
    private var state: [String: Any] = [:]

    init(wwwDir: URL) {
        self.wwwDir = wwwDir
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        rootDir = base.appendingPathComponent("PokeExpedition/hotupdate", isDirectory: true)
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        loadState()
    }

    // MARK: - 状态（对应 m/q.java 状态对象）

    private var stateURL: URL { rootDir.appendingPathComponent("state.json") }

    private func loadState() {
        if let text = try? String(contentsOf: stateURL, encoding: .utf8),
           let obj = jsonParseObject(text) {
            state = obj
        }
        if state["uuid"] == nil {
            state["uuid"] = UUID().uuidString
            persistState()
        }
    }

    private func persistState() {
        try? jsonStringify(state).write(to: stateURL, atomically: true, encoding: .utf8)
    }

    var activeCode: Int? { state["active"] as? Int }
    private var pending: [String: Any]? { state["pending"] as? [String: Any] }

    private func bundleDir(_ code: Int) -> URL {
        rootDir.appendingPathComponent("bundles/\(code)", isDirectory: true)
    }

    // MARK: - manifest

    func builtinManifest() -> [String: Any]? {
        guard let text = try? String(contentsOf: wwwDir.appendingPathComponent("bundle-manifest.json"), encoding: .utf8)
        else { return nil }
        return jsonParseObject(text)
    }

    func manifest(for code: Int) -> [String: Any]? {
        if code == BundleUpdater.builtinCode { return builtinManifest() }
        guard let text = try? String(contentsOf: bundleDir(code).appendingPathComponent("manifest.json"), encoding: .utf8)
        else { return nil }
        return jsonParseObject(text)
    }

    func activeManifest() -> [String: Any]? {
        if let code = activeCode, let m = manifest(for: code) { return m }
        return builtinManifest()
    }

    /// 资源两级查找（m/H.java case 4 的等价物）：热更新生效目录优先，缺失回退内置 www。
    func resolveFile(_ rel: String) -> URL? {
        let fm = FileManager.default
        if let code = activeCode {
            let candidate = bundleDir(code).appendingPathComponent("files/\(rel)")
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        let builtin = wwwDir.appendingPathComponent(rel)
        if fm.fileExists(atPath: builtin.path) { return builtin }
        return nil
    }

    // MARK: - 桥方法

    func bundleInfo() -> String {
        return queue.sync {
            let builtin = builtinManifest()
            let active = activeManifest()
            var info: [String: Any] = [
                "builtin": BundleUpdater.builtinCode,
                "active": activeCode ?? BundleUpdater.builtinCode,
                "nativeApi": BundleUpdater.nativeApi,
                "version": (active?["version"] as? String) ?? "3.1.0",
                "builtinVersion": (builtin?["version"] as? String) ?? "3.1.0",
            ]
            if let p = pending {
                info["pending"] = (p["code"] as? Int) ?? (NSNull() as Any)
                info["pendingVersion"] = (p["version"] as? String) ?? (NSNull() as Any)
                info["mandatory"] = (p["mandatory"] as? Bool) ?? false
            } else {
                info["pending"] = NSNull()
                info["pendingVersion"] = NSNull()
                info["mandatory"] = false
            }
            return jsonStringify(info)
        }
    }

    func bundleOk() {
        queue.sync {
            guard let code = activeCode else { return }
            var records = (state["records"] as? [String: Any]) ?? [:]
            records[String(code)] = ["tried": true, "fails": 0]
            state["records"] = records
            persistState()
        }
    }

    func bundleApply() -> String {
        return queue.sync {
            guard let p = pending, let code = p["code"] as? Int else {
                return "没有下载好的资源更新"
            }
            // 完整性校验（w.l 的等价物）：暂存目录的 manifest 与已下载文件哈希须对得上
            let dir = bundleDir(code)
            guard let manifestText = try? String(contentsOf: dir.appendingPathComponent("manifest.json"), encoding: .utf8),
                  let manifest = jsonParseObject(manifestText),
                  verifyStaged(manifest: manifest, dir: dir) else {
                return "下载的资源更新不完整"
            }
            state["active"] = code
            state.removeValue(forKey: "pending")
            var records = (state["records"] as? [String: Any]) ?? [:]
            records[String(code)] = ["tried": false, "fails": 0]
            state["records"] = records
            persistState()
            return "ok"
        }
    }

    func restoreBuiltin() {
        queue.sync {
            state.removeValue(forKey: "active")
            persistState()
        }
    }

    /// 校验暂存目录内已下载文件的哈希（未变更文件不在暂存目录里，由 resolveFile 回退内置）。
    private func verifyStaged(manifest: [String: Any], dir: URL) -> Bool {
        let filesDir = dir.appendingPathComponent("files", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: filesDir.path) else {
            return true   // 没有任何增量文件（纯版本号推进）也算完整
        }
        _ = entries
        let files = (manifest["files"] as? [String: Any]) ?? [:]
        var ok = true
        FileManager.default.enumerator(atPath: filesDir.path)?.forEach { item in
            guard let rel = item as? String else { return }
            let url = filesDir.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if isDir.boolValue { return }
            guard let meta = files[rel] as? [Any], let expect = meta.first as? String,
                  let data = try? Data(contentsOf: url) else { ok = false; return }
            if sha256Hex(data) != expect { ok = false }
        }
        return ok
    }

    // MARK: - checkUpdate（APK 版本线 + 附带推送 pending bundle 信息，对应 m/P.java case 1）

    func checkUpdate() {
        let session = URLSession.shared
        var req = URLRequest(url: URL(string: BundleUpdater.latestURL)!)
        req.timeoutInterval = 30
        session.dataTask(with: req) { [weak self] data, _, _ in
            var json = "{}"
            if let data = data, let s = String(data: data, encoding: .utf8), jsonParseObject(s) != nil {
                json = s
            }
            self?.bridge?.updateCallback(type: "check", dataJson: json)
            // 紧接着推一次 pending bundle 信息（JS 的 bundleReady 显示更新条）
            if let p = self?.pending, let code = p["code"] as? Int {
                let info: [String: Any] = ["code": code,
                                           "version": (p["version"] as? String) ?? (NSNull() as Any),
                                           "mandatory": (p["mandatory"] as? Bool) ?? false,
                                           "notes": (p["notes"] as? String) ?? ""]
                self?.bridge?.updateCallback(type: "bundle", dataJson: jsonStringify(info))
            }
        }.resume()
    }

    // MARK: - bundleCheck（资源线全流程，w.b()）

    func bundleCheck() {
        queue.async { [weak self] in
            guard let self = self else { return }
            do {
                try self.runBundleCheck()
            } catch {
                self.bridge?.updateCallback(type: "error",
                                             dataJson: jsonStringify(["reason": error.localizedDescription]))
            }
        }
    }

    private enum CheckError: Error, LocalizedError {
        case fetch(String)
        case badSignature
        case badManifest
        var errorDescription: String? {
            switch self {
            case .fetch(let m): return m
            case .badSignature: return "频道签名校验失败"
            case .badManifest: return "资源清单校验失败"
            }
        }
    }

    private func fetchData(_ urlString: String, maxBytes: Int) throws -> Data {
        var req = URLRequest(url: URL(string: urlString)!)
        req.setValue(BundleUpdater.hotupdateUA, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 30
        var result: Data?
        var failure: Error?
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, _, error in
            if let error = error { failure = error }
            result = data
            sem.signal()
        }.resume()
        sem.wait()
        if let failure = failure { throw CheckError.fetch(failure.localizedDescription) }
        guard let data = result, data.count <= maxBytes else { throw CheckError.fetch("下载内容异常") }
        return data
    }

    private func runBundleCheck() throws {
        // 1) 频道 + 签名验签（ECDSA P-256，m/p.java k()）
        let channelData = try fetchData(BundleUpdater.channelURL, maxBytes: 64 * 1024)
        let sigData = try fetchData(BundleUpdater.channelURL + ".sig", maxBytes: 16 * 1024)
        try verifyChannelSignature(channelData: channelData, sigData: sigData)
        guard let channelText = String(data: channelData, encoding: .utf8),
              let channel = jsonParseObject(channelText),
              let offer = channel["bundle"] as? [String: Any],
              let code = offer["code"] as? Int,
              let manifestPath = offer["manifest"] as? String,
              let manifestSha = offer["sha256"] as? String else {
            bridge?.updateCallback(type: "none", dataJson: "{}")
            return
        }
        // 2) 决策（m/p.java d()）：seq 防回滚 / minNative / targetApk / rollout
        let seq = (channel["seq"] as? Int) ?? 0
        if seq < ((state["seq"] as? Int) ?? 0) { bridge?.updateCallback(type: "none", dataJson: "{}"); return }
        if let minNative = offer["minNative"] as? Int, minNative > BundleUpdater.nativeApi {
            bridge?.updateCallback(type: "none", dataJson: "{}"); return
        }
        if let target = offer["targetApk"] as? [String: Any] {
            if let lo = target["min"] as? Int, BundleUpdater.apkVersionCode < lo {
                bridge?.updateCallback(type: "none", dataJson: "{}"); return
            }
            if let hi = target["max"] as? Int, BundleUpdater.apkVersionCode > hi {
                bridge?.updateCallback(type: "none", dataJson: "{}"); return
            }
        }
        if let rollout = offer["rollout"] as? Double, rollout < 1.0 {
            let uuid = (state["uuid"] as? String) ?? ""
            let bucket = Double(UInt32(sha256Hex(Data(uuid.utf8)).prefix(8), radix: 16) ?? 0) / Double(UInt32.max)
            if bucket > rollout { bridge?.updateCallback(type: "none", dataJson: "{}"); return }
        }
        if code == (activeCode ?? BundleUpdater.builtinCode), pending == nil {
            state["seq"] = seq
            persistState()
            bridge?.updateCallback(type: "none", dataJson: "{}")
            return
        }
        // 3) manifest：哈希校验 + bundle 号 + assets 指纹须与当前生效一致
        let base = (BundleUpdater.channelURL as NSString).deletingLastPathComponent + "/"
        let manifestData = try fetchData(base + manifestPath, maxBytes: 4 * 1024 * 1024)
        guard sha256Hex(manifestData) == manifestSha,
              let manifestText = String(data: manifestData, encoding: .utf8),
              let manifest = jsonParseObject(manifestText),
              (manifest["bundle"] as? Int) == code else {
            throw CheckError.badManifest
        }
        let activeAssets = (activeManifest()?["assets"] as? String) ?? ""
        guard (manifest["assets"] as? String) == activeAssets else {
            // 资源代际不同 -> 需要先更新安装包（安卓返回 none）
            bridge?.updateCallback(type: "none", dataJson: "{}")
            return
        }
        // 4) diff：与当前生效 manifest 比，收集变更文件
        let newFiles = (manifest["files"] as? [String: Any]) ?? [:]
        let oldFiles = (activeManifest()?["files"] as? [String: Any]) ?? [:]
        var todo: [(path: String, sha: String, size: Int)] = []
        var totalBytes = 0
        for (path, meta) in newFiles {
            guard let arr = meta as? [Any], let sha = arr.first as? String else { continue }
            let size = (arr.count > 1 ? arr[1] as? Int : nil) ?? 0
            let oldSha = (oldFiles[path] as? [Any])?.first as? String
            if oldSha != sha {
                todo.append((path, sha, size))
                totalBytes += size
            }
        }
        // 5) 逐文件走 objects/<sha><ext> 内容寻址下载（安卓的单文件通道），写入暂存目录
        let staging = rootDir.appendingPathComponent("bundles/\(code).tmp", isDirectory: true)
        let filesDir = staging.appendingPathComponent("files", isDirectory: true)
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        let manifestBase = ((base + manifestPath) as NSString).deletingLastPathComponent + "/"
        var doneBytes = 0
        for item in todo {
            let ext = (item.path as NSString).pathExtension.isEmpty ? "" : "." + (item.path as NSString).pathExtension
            let data = try fetchData(manifestBase + "objects/\(item.sha)\(ext)", maxBytes: 64 * 1024 * 1024)
            guard sha256Hex(data) == item.sha else {
                throw CheckError.fetch("\(item.path) 的哈希不对")
            }
            let dest = filesDir.appendingPathComponent(item.path)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest)
            doneBytes += item.size
            bridge?.updateCallback(type: "progress", dataJson: jsonStringify(
                ["code": code, "version": (offer["version"] as? String) ?? (NSNull() as Any),
                 "done": doneBytes, "total": totalBytes]))
        }
        try manifestText.write(to: staging.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        // 6) 暂存改名正式目录 + 状态落盘
        let finalDir = bundleDir(code)
        try? FileManager.default.removeItem(at: finalDir)
        try FileManager.default.createDirectory(at: finalDir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: staging, to: finalDir)
        state["seq"] = seq
        state["pending"] = ["code": code,
                            "version": (offer["version"] as? String) ?? (NSNull() as Any),
                            "mandatory": (offer["mandatory"] as? Bool) ?? false,
                            "notes": (offer["notes"] as? String) ?? ""]
        persistState()
        bridge?.updateCallback(type: "ready", dataJson: jsonStringify(
            ["code": code, "version": (offer["version"] as? String) ?? (NSNull() as Any),
             "mandatory": (offer["mandatory"] as? Bool) ?? false,
             "notes": (offer["notes"] as? String) ?? "",
             "bytes": totalBytes, "files": todo.count]))
    }

    /// ECDSA P-256 验签：公钥为 base64 SPKI，取末 65 字节未压缩点构造 CryptoKit 公钥；
    /// 签名为 base64 的 DER 编码 ECDSA 签名（与 Java SHA256withECDSA 的产物一致）。
    private func verifyChannelSignature(channelData: Data, sigData: Data) throws {
        guard let spki = Data(base64Encoded: BundleUpdater.channelPubKeyB64), spki.count > 65,
              let sigText = String(data: sigData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let sigRaw = Data(base64Encoded: sigText, options: [.ignoreUnknownCharacters]) else {
            throw CheckError.badSignature
        }
        let x963 = spki.suffix(65)
        do {
            let pub = try P256.Signing.PublicKey(x963Representation: x963)
            let sig = try P256.Signing.ECDSASignature(derRepresentation: sigRaw)
            if !pub.isValidSignature(sig, for: channelData) { throw CheckError.badSignature }
        } catch let e as CheckError {
            throw e
        } catch {
            throw CheckError.badSignature
        }
    }
}
