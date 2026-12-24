import Foundation
import UIKit

/// 桥分发 —— 对应安卓 m/j0.java 的全部 47 个 @JavascriptInterface 方法（契约 §11）。
/// 调用通道：页面垫片同步 XHR -> LocalServer /__bridge/<method> -> 本类 handle()。
/// 返回值语义与安卓一致：同步返回字符串原文（nativeApi 在垫片里转 Number）。
final class Bridge {
    weak var viewController: ViewController?

    let saveStore = SaveStore()
    let apiClient = ApiClient()
    let prefs = Prefs()
    let files = FileDownloads()
    let net = NetManager()
    let lan = LanLink()
    let updater: BundleUpdater

    init(wwwDir: URL) {
        updater = BundleUpdater(wwwDir: wwwDir)
        apiClient.bridge = self
        files.bridge = self
        net.bridge = self
        lan.bridge = self
        updater.bridge = self
    }

    // MARK: - JS 垫片（document start 注入，先于 shell.js 执行）

    static let shimJS = """
    (function(){
      if (window.PokeShell) return;
      function call(name, args){
        try {
          var xhr = new XMLHttpRequest();
          xhr.open('POST', '/__bridge/' + name, false);
          xhr.setRequestHeader('Content-Type', 'application/json');
          xhr.send(JSON.stringify({args: args}));
          return xhr.responseText || '';
        } catch (e) { return ''; }
      }
      function S(name){ return function(){ return call(name, Array.prototype.slice.call(arguments)); }; }
      function N(name){ return function(){ return Number(call(name, Array.prototype.slice.call(arguments)) || 0); }; }
      function V(name){ return function(){ call(name, Array.prototype.slice.call(arguments)); }; }
      window.PokeShell = {
        nativeApi: N('nativeApi'),
        loadSave: S('loadSave'), writeSave: S('writeSave'), saveCheck: S('saveCheck'),
        saveIntegrity: S('saveIntegrity'), hwId: S('hwId'), appIdentity: S('appIdentity'),
        appVersion: S('appVersion'), deviceLabel: S('deviceLabel'), bundleInfo: S('bundleInfo'),
        bundleApply: S('bundleApply'), restoreSnapshot: S('restoreSnapshot'),
        prefGet: S('prefGet'), prefSet: S('prefSet'), apiHasToken: S('apiHasToken'),
        crashLog: S('crashLog'), crashReport: S('crashReport'), beginFile: S('beginFile'),
        netOpen: S('netOpen'), netOpenSlot: S('netOpenSlot'), lanHost: S('lanHost'),
        newGame: S('newGame'),
        abortFile: V('abortFile'), apiLogout: V('apiLogout'), apiRequest: V('apiRequest'),
        appendFile: V('appendFile'), breadcrumb: V('breadcrumb'), bundleCheck: V('bundleCheck'),
        bundleOk: V('bundleOk'), checkUpdate: V('checkUpdate'), copyText: V('copyText'),
        endFile: V('endFile'), importSave: V('importSave'), lanClose: V('lanClose'),
        lanJoin: V('lanJoin'), lanSend: V('lanSend'), lifecycleDone: V('lifecycleDone'),
        logError: V('logError'), netClose: V('netClose'), netCloseSlot: V('netCloseSlot'),
        netSend: V('netSend'), netSendSlot: V('netSendSlot'), openQQGroup: V('openQQGroup'),
        openUpdate: V('openUpdate'), restoreBuiltin: V('restoreBuiltin'),
        showMenu: V('showMenu'), unsupported: V('unsupported')
      };
    })();
    """

    /// 禁长按菜单/文本选择的垫片（document end 注入，壳体验规矩）
    static let styleJS = """
    (function(){
      var s = document.createElement('style');
      s.textContent = '* { -webkit-touch-callout: none !important; -webkit-user-select: none !important; user-select: none !important; } input, textarea { -webkit-user-select: text !important; user-select: text !important; }';
      document.documentElement.appendChild(s);
    })();
    """

    // MARK: - 参数取值

    private func str(_ args: [Any], _ i: Int) -> String {
        guard i < args.count else { return "" }
        if let s = args[i] as? String { return s }
        if let n = args[i] as? NSNumber { return n.stringValue }
        return ""
    }

    private func int(_ args: [Any], _ i: Int) -> Int {
        guard i < args.count else { return 0 }
        if let n = args[i] as? NSNumber { return n.intValue }
        if let s = args[i] as? String { return Int(s) ?? 0 }
        return 0
    }

    // MARK: - 分发（返回值 = 安卓方法的同步返回值原文）

    func handle(method: String, args: [Any]) -> String {
        switch method {
        // 身份组
        case "nativeApi": return "4"
        case "appVersion": return "3.1.0"
        case "deviceLabel": return "安卓 3.1.0"
        case "appIdentity": return appIdentity()
        case "hwId": return hwId()
        case "unsupported": return ""
        case "lifecycleDone": return ""
        // 存档组
        case "loadSave": return saveStore.loadSave()
        case "writeSave": return saveStore.writeSave(str(args, 0))
        case "saveCheck": return saveStore.saveCheck(str(args, 0))
        case "saveIntegrity": return saveStore.saveIntegrity()
        case "newGame": return saveStore.newGame()
        case "restoreSnapshot":
            let r = saveStore.restoreSnapshot(str(args, 0))
            if r == "ok" { scheduleReload() }
            return r
        case "importSave":
            DispatchQueue.main.async { [weak self] in self?.viewController?.presentImportPicker() }
            return ""
        case "restoreBuiltin":
            updater.restoreBuiltin()
            scheduleReload()
            return ""
        // API 组
        case "apiRequest":
            apiClient.apiRequest(id: str(args, 0), method: str(args, 1), path: str(args, 2),
                                 headersJson: str(args, 3), bodyJson: str(args, 4))
            return ""
        case "apiHasToken": return TokenStore.shared.hasToken ? "true" : "false"
        case "apiLogout": TokenStore.shared.token = nil; return ""
        case "prefGet": return prefs.get(str(args, 0))
        case "prefSet": return prefs.set(str(args, 0), str(args, 1))
        // 文件组
        case "beginFile": return files.beginFile(name: str(args, 0), mime: str(args, 1))
        case "appendFile": files.appendFile(id: str(args, 0), base64: str(args, 1)); return ""
        case "endFile": files.endFile(id: str(args, 0)); return ""
        case "abortFile": files.abortFile(id: str(args, 0)); return ""
        // 热更新组
        case "bundleCheck": updater.bundleCheck(); return ""
        case "bundleInfo": return updater.bundleInfo()
        case "bundleApply":
            let r = updater.bundleApply()
            if r == "ok" { scheduleReload() }
            return r
        case "bundleOk": updater.bundleOk(); return ""
        case "checkUpdate": updater.checkUpdate(); return ""
        // WS 组
        case "netOpen": return net.open(slot: 0, href: str(args, 0), headersJson: str(args, 1))
        case "netOpenSlot": return net.open(slot: int(args, 0), href: str(args, 1), headersJson: str(args, 2))
        case "netSend": net.send(slot: 0, text: str(args, 0)); return ""
        case "netSendSlot": net.send(slot: int(args, 0), text: str(args, 1)); return ""
        case "netClose": net.closeSlot(0); return ""
        case "netCloseSlot": net.closeSlot(int(args, 0)); return ""
        // LAN 组
        case "lanHost": return lan.host()
        case "lanJoin": lan.join(str(args, 0)); return ""
        case "lanSend": lan.send(str(args, 0)); return ""
        case "lanClose": lan.close(); return ""
        // 杂项组
        case "copyText":
            let text = str(args, 0)
            DispatchQueue.main.async { UIPasteboard.general.string = text }
            return ""
        case "showMenu":
            DispatchQueue.main.async { [weak self] in self?.viewController?.presentMenu() }
            return ""
        case "openQQGroup": openQQGroup(str(args, 0)); return ""
        case "openUpdate": openUpdate(str(args, 0)); return ""
        case "logError": CrashLog.append(level: 4, tag: "页面脚本错误", message: String(str(args, 0).prefix(2000))); return ""
        case "breadcrumb":
            UserDefaults.standard.set(String(str(args, 0).prefix(80)), forKey: "crash-log.crumb")
            return ""
        case "crashLog": return CrashLog.readLog()
        case "crashReport": return CrashLog.readPendingAndDelete()
        default: return ""
        }
    }

    // MARK: - 身份

    private func appIdentity() -> String {
        let active = updater.activeManifest()
        let identity: [String: Any] = [
            "platform": "android",   // 待实测决策（契约 §10.1）：先与安卓原样一致
            "env": "prod",
            "base": "http://192.168.3.123:8000",   // 私服版（build 8 起）：写死家里私服，与安卓版 ServerConfig.BASE 一致
            "apk": BundleUpdater.apkVersionCode,
            "version": "3.1.0",
            "signer": NSNull(),      // iOS 无安卓签名证书；JS 对 null 的路径已核（契约 §1）
            "bundle": updater.activeCode ?? BundleUpdater.builtinCode,
            "bundleVersion": (active?["version"] as? String) ?? (NSNull() as Any),
            "nativeApi": 4,
        ]
        return jsonStringify(identity)
    }

    /// hwId：SHA-256("poke-ex-hw-v1:" + 设备标识) hex 前 32 字符（契约 §1）。
    /// 源标识：安卓是 ANDROID_ID，iOS 用 identifierForVendor（平台必然差异，待实测 §10.2）。
    private func hwId() -> String {
        guard let idfv = UIDevice.current.identifierForVendor?.uuidString, !idfv.isEmpty else { return "" }
        let hex = sha256Hex(Data("poke-ex-hw-v1:\(idfv)".utf8))
        return String(hex.prefix(32))
    }

    // MARK: - 杂项动作

    private func openQQGroup(_ group: String) {
        guard !group.isEmpty, group.allSatisfy({ $0.isNumber }) else { return }
        DispatchQueue.main.async {
            let urlString = "mqqapi://card/show_pslcard?src_type=internal&version=1&uin=\(group)&card_type=group&source=qrcode"
            if let url = URL(string: urlString), UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
            }
        }
    }

    private func openUpdate(_ urlString: String) {
        guard urlString.hasPrefix("https://"), let url = URL(string: urlString) else { return }
        DispatchQueue.main.async { UIApplication.shared.open(url) }
    }

    private func scheduleReload() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.viewController?.reloadPage()
        }
    }

    // MARK: - 原生 -> JS 回调（拼串规则照 m/h.java e()：jsonQuote）

    func evaluate(_ js: String) {
        DispatchQueue.main.async { [weak self] in self?.viewController?.evaluate(js) }
    }

    func apiCallback(id: String, status: Int, headersJson: String, body: String) {
        evaluate("window.__pokeApi&&window.__pokeApi(\(jsonQuote(id)),\(status),\(jsonQuote(headersJson)),\(jsonQuote(body)))")
    }

    func netCallback(type: String, data: String, connId: Int) {
        evaluate("window.__pokeNet&&window.__pokeNet(\(jsonQuote(type)),\(jsonQuote(data)),\(connId))")
    }

    func lanCallback(type: String, data: String) {
        evaluate("window.__lanNative&&window.__lanNative(\(jsonQuote(type)),\(jsonQuote(data)))")
    }

    func updateCallback(type: String, dataJson: String) {
        evaluate("window.__pokeUpdate&&window.__pokeUpdate(\(jsonQuote(type)),\(jsonQuote(dataJson)))")
    }

    func showToast(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.viewController?.showToast(text) }
    }
}

/// 崩溃日志文件（对应安卓 files/crash-log.txt 与 crash-pending.txt，m/z.java）
enum CrashLog {
    private static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("PokeExpedition/crash", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static var logURL: URL { dir.appendingPathComponent("crash-log.txt") }
    private static var pendingURL: URL { dir.appendingPathComponent("crash-pending.txt") }

    static func append(level: Int, tag: String, message: String) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(f.string(from: Date()))] [\(level)] \(tag): \(message)\n"
        if let handle = try? FileHandle(forWritingTo: logURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }

    static func readLog() -> String {
        return (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    }

    static func readPendingAndDelete() -> String {
        let text = (try? String(contentsOf: pendingURL, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: pendingURL)
        return text
    }
}
