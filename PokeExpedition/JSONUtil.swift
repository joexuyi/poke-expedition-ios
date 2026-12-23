import Foundation
import CryptoKit

// 与安卓 org.json / m.h.e / m.b0 对齐的 JSON 与摘要工具（见 BRIDGE_CONTRACT §2.2、§8）。

/// 等价于 JSONObject.quote(...) 再额外转义 U+2028/U+2029（m/h.java 的 e()）。
/// 原生 -> JS 回调拼串时，所有字符串参数都必须过这道引用。
func jsonQuote(_ s: String) -> String {
    var out = "\""
    for scalar in s.unicodeScalars {
        switch scalar.value {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x08: out += "\\b"
        case 0x09: out += "\\t"
        case 0x0A: out += "\\n"
        case 0x0C: out += "\\f"
        case 0x0D: out += "\\r"
        case 0x2028: out += "\\u2028"
        case 0x2029: out += "\\u2029"
        case 0x00...0x1F:
            out += String(format: "\\u%04x", scalar.value)
        default:
            out.unicodeScalars.append(scalar)
        }
    }
    out += "\""
    return out
}

/// 解析 JSON 对象；失败返回 nil。
func jsonParseObject(_ s: String) -> [String: Any]? {
    guard let data = s.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data),
          let dict = obj as? [String: Any] else { return nil }
    return dict
}

/// 序列化为 JSON 字符串（键排序，保证输出稳定；JS 侧只 parse，顺序无语义）。
func jsonStringify(_ obj: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
          let s = String(data: data, encoding: .utf8) else { return "{}" }
    return s
}

/// b0.p 的等价编码：UTF-8，孤立代理对替换为 U+FFFD。
/// Swift String 恒为合法 Unicode（JSON 解析产物亦然），不存在孤立代理对，直接取 utf8。
func utf8Data(_ s: String) -> Data {
    return Data(s.utf8)
}

func sha256Hex(_ data: Data) -> String {
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func hmacSHA256Hex(key: Data, message: Data) -> String {
    let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
    return mac.map { String(format: "%02x", $0) }.joined()
}

/// 恒定时间比较（b0.k 的等价物）。
func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let ab = Array(a.utf8), bb = Array(b.utf8)
    var diff = ab.count ^ bb.count
    let n = max(ab.count, bb.count)
    for i in 0..<n {
        let x: UInt8 = i < ab.count ? ab[i] : 0
        let y: UInt8 = i < bb.count ? bb[i] : 0
        diff |= Int(x ^ y)
    }
    return diff == 0
}

/// 当前毫秒时间戳（savedAt / since 用）。
func nowMillis() -> Int64 {
    return Int64(Date().timeIntervalSince1970 * 1000)
}

/// yyyyMMdd-HHmmss（备份文件名用，m/f0 命名规则）。
func backupTimestamp(_ date: Date = Date()) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyyMMdd-HHmmss"
    return f.string(from: date)
}

/// yyyyMMdd-HHmm（导出存档文件名用）。
func exportTimestamp(_ date: Date = Date()) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyyMMdd-HHmm"
    return f.string(from: date)
}
