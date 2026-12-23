import Foundation

/// beginFile/appendFile/endFile/abortFile —— 安卓 m/j0.java 文件家族的复刻（契约 §4）。
/// 临时文件放 Caches/dl-<id>；endFile 交付到固定文件夹 Documents/PokeExpeditionSaves/Downloads/。
final class FileDownloads {
    weak var bridge: Bridge?

    private struct Entry {
        var tempURL: URL
        var name: String
        var handle: FileHandle?
    }

    private var entries: [String: Entry] = [:]
    private var counter = 0
    private let queue = DispatchQueue(label = "pokeexpedition.files")

    /// 交付目录（Files 应用可见的固定文件夹，与存档导出/导入同根）
    static var downloadsDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("PokeExpeditionSaves/Downloads", isDirectory: true)
    }

    private var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    func beginFile(name: String, mime: String) -> String {
        return queue.sync {
            let sanitized = name.unicodeScalars.map { scalar -> Character in
                if "\\/:*?\"<>|".unicodeScalars.contains(scalar) { return "_" }
                return Character(scalar)
            }
            var clean = String(sanitized)
            if clean.isEmpty { clean = "download" }
            counter += 1
            let id = "f\(counter)"
            let temp = cacheDir.appendingPathComponent("dl-\(id)")
            FileManager.default.createFile(atPath: temp.path, contents: nil)
            entries[id] = Entry(tempURL: temp, name: clean,
                                handle: try? FileHandle(forWritingTo: temp))
            return id
        }
    }

    func appendFile(id: String, base64: String) {
        queue.sync {
            guard var entry = entries[id], let handle = entry.handle,
                  let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) else { return }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            entry.handle = handle
            entries[id] = entry
        }
    }

    func endFile(id: String) {
        queue.sync {
            guard let entry = entries.removeValue(forKey: id) else { return }
            try? entry.handle?.close()
            let fm = FileManager.default
            try? fm.createDirectory(at: FileDownloads.downloadsDir, withIntermediateDirectories: true)
            let dest = FileDownloads.downloadsDir.appendingPathComponent(entry.name)
            if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
            do {
                try fm.moveItem(at: entry.tempURL, to: dest)
                bridge?.showToast("已保存到 PokeExpeditionSaves/Downloads/\(entry.name)")
            } catch {
                bridge?.showToast("保存文件失败")
            }
        }
    }

    func abortFile(id: String) {
        queue.sync {
            guard let entry = entries.removeValue(forKey: id) else { return }
            try? entry.handle?.close()
            try? FileManager.default.removeItem(at: entry.tempURL)
        }
    }
}
