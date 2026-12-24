import Foundation

/// 账号 API 客户端 —— 安卓 m/e.java（HTTP）+ m/h.java（校验/过滤）的复刻。规格见契约 §3。
final class ApiClient: NSObject, URLSessionTaskDelegate {
    weak var bridge: Bridge?

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30     // 安卓连接/读超时 30s
        cfg.timeoutIntervalForResource = 60
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    private let allowedPrefixes = ["/api/account/v1/", "/api/cloud/v1/",
                                   "/api/account/v2/", "/api/cloud/v2/", "/api/battle/v1/"]
    // 私服版（build 8 起）：账号 API 只连家里私服，地址在原生层写死。
    // JS 只能传 path（且须过 validatePath 白名单），host 永远由这里拼接，
    // 热更新覆盖 www 也改不了流量落点；本类没有任何指向官方的路径。
    private let serverBase = "http://192.168.3.123:8000"
    private let allowedHeaderNames: Set<String> = ["if-match", "if-none-match", "x-play-id"]
    private let maxBody = 4 * 1024 * 1024

    // 不跟随重定向（安卓：3xx 直接拒绝）
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private func regex(_ pattern: String) -> NSRegularExpression? {
        return try? NSRegularExpression(pattern: pattern)
    }

    private func fullMatch(_ pattern: String, _ s: String) -> Bool {
        guard let re = regex(pattern) else { return false }
        return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// 路径校验（m/h.java）：不合规返回拒绝原因正文。
    private func validatePath(_ path: String) -> String? {
        if path.count > 512 { return "不允许的接口路径" }
        guard allowedPrefixes.contains(where: { path.hasPrefix($0) }) else { return "不允许的接口路径" }
        guard fullMatch("^[A-Za-z0-9/_.~?=&%-]+$", path) else { return "不允许的接口路径" }
        let lower = path.lowercased()
        for bad in ["..", "//", "%2e", "%2f", "%5c", "%00"] where lower.contains(bad) {
            return "不允许的接口路径"
        }
        if fullMatch("^/api/account/v2/admin(/|\\?|$)", path) { return "不允许的接口路径" }
        return nil
    }

    /// 请求头过滤（m/h.java h()）：只放行 {If-Match, If-None-Match, X-Play-Id}，可打印 ASCII，1–200 字符。
    private func filterHeaders(_ headersJson: String) -> [String: String] {
        guard let obj = jsonParseObject(headersJson) else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in obj {
            guard let value = v as? String else { continue }
            guard allowedHeaderNames.contains(k.lowercased()) else { continue }
            guard !value.isEmpty, value.count <= 200,
                  value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7F }) else { continue }
            out[k] = value
        }
        return out
    }

    func apiRequest(id: String, method: String, path: String, headersJson: String, bodyJson: String) {
        let bridge = self.bridge
        func done(_ status: Int, _ headers: String, _ body: String) {
            bridge?.apiCallback(id: id, status: status, headersJson: headers, body: body)
        }
        let m = method.uppercased()
        guard ["GET", "POST", "PUT", "DELETE"].contains(m) else {
            done(0, "{}", "不支持的请求方法：\(method)")
            return
        }
        if let reject = validatePath(path) {
            done(0, "{}", reject)
            return
        }
        var bodyData: Data? = nil
        if !bodyJson.isEmpty {
            bodyData = Data(bodyJson.utf8)
            if let b = bodyData, b.count > maxBody {
                done(0, "{}", "请求内容太大")
                return
            }
        }
        guard let url = URL(string: serverBase + path) else {
            done(0, "{}", "不允许的接口路径")
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = m
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("PokeExpedition/3.1.0 (Android)", forHTTPHeaderField: "User-Agent")
        let usedToken = TokenStore.shared.token
        if let token = usedToken {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        for (k, v) in filterHeaders(headersJson) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = bodyData

        let isAuthEndpoint = fullMatch("^/api/account/v[12]/(login|register|reset)$", path)
        let task = session.dataTask(with: req) { data, response, error in
            if let error = error {
                done(0, "{}", error.localizedDescription)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                done(0, "{}", "网络错误")
                return
            }
            if (300...399).contains(http.statusCode) {
                done(0, "{}", "服务器要求跳转（\(http.statusCode)），已拒绝")
                return
            }
            var body = ""
            if let data = data {
                if data.count > self.maxBody {
                    done(0, "{}", "响应内容太大")
                    return
                }
                body = String(data: data, encoding: .utf8) ?? ""
            }
            // 401 且所用令牌与存储一致 -> 删除存储令牌
            if http.statusCode == 401, let used = usedToken, TokenStore.shared.token == used {
                TokenStore.shared.token = nil
            }
            // 登录类接口：摘走响应里的 token 存本地，并从回给 JS 的正文里删除
            if isAuthEndpoint, m == "POST", (200...299).contains(http.statusCode),
               var obj = jsonParseObject(body), let token = obj["token"] as? String,
               self.fullMatch("^[A-Za-z0-9._~+/=-]{16,512}$", token) {
                TokenStore.shared.token = token
                obj.removeValue(forKey: "token")
                body = jsonStringify(obj)
            }
            // 回给 JS 的响应头只留 {ETag, Retry-After}
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                let name = String(describing: k)
                if name.lowercased() == "etag" || name.lowercased() == "retry-after" {
                    headers[name] = String(describing: v)
                }
            }
            done(http.statusCode, jsonStringify(headers), body)
        }
        task.resume()
    }
}

/// prefGet/prefSet —— 安卓 SharedPreferences account_prefs 的复刻（校验规则见契约 §3）。
final class Prefs {
    private let defaults = UserDefaults.standard
    private let storeKey = "account_prefs"

    private var store: [String: String] {
        get { (defaults.dictionary(forKey: storeKey) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: storeKey) }
    }

    func get(_ key: String) -> String {
        return store[key] ?? ""
    }

    func set(_ key: String, _ value: String) -> String {
        // 键校验（m/h.java f()）：account. 开头、总长 9–128、字符 >0x20 且 !=0x7F
        let keyOK = key.hasPrefix("account.")
            && key.count >= 9 && key.count <= 128
            && key.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F }
        guard keyOK else { return "键名必须以 account. 开头" }
        if Data(value.utf8).count > 4096 { return "值太长（最多 4096 字节）" }
        var s = store
        if value.isEmpty {
            s.removeValue(forKey: key)
        } else {
            if s[key] == nil, s.count >= 256 { return "键太多（最多 256 个）" }
            s[key] = value
        }
        store = s
        return "ok"
    }
}
