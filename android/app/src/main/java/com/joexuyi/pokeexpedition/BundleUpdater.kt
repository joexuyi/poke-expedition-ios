package com.joexuyi.pokeexpedition

import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import java.util.Base64
import java.util.concurrent.Executors
import java.util.zip.ZipInputStream

/**
 * 资源热更新 —— 安卓原壳 m/w.java（BundleManager）的复刻（契约 §5）。
 * 通道指向官方 poke-ex.lozumi.com（Joe 2026-12-24 指令修正：资源包是公开下载，
 * 与 iOS 版现状一致）；账号/存档/对战流量不走这里，全部钉死家里私服。
 * URL 规则：频道里的 manifest 路径与 packs 路径相对**站点根**解析；
 * 增量包条目名 = <文件sha256><扩展名>；包里没有的文件走 objects/<sha><ext> 单文件通道。
 * 每个文件落盘前验 SHA-256，验不过整次更新作废。
 */
class BundleUpdater(private val context: android.content.Context, private val js: JsEval) {

    companion object {
        const val CHANNEL_URL = "https://poke-ex.lozumi.com/api/v1/channels/stable.json"
        const val SITE_ROOT = "https://poke-ex.lozumi.com/"
        const val LATEST_URL = "https://poke-ex.lozumi.com/api/v1/latest.json"
        const val CHANNEL_PUBKEY_B64 =
            "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEGdDVRXhKBodhOo5Nvd8cNLsEP+MQuKDk39zsD6KyhxvoS9fHlh4700c4PfkJocOI5Srpu+RHd11h31aOqd04WA=="
        const val HOTUPDATE_UA = "PokeExpedition (Android; hotupdate)"
        private val PACK_NAME = Regex("^packs/\\d+/from-\\d+\\.zip$")
    }

    private val rootDir = File(context.filesDir, "hotupdate").apply { mkdirs() }
    private val stateFile = File(rootDir, "state.json")
    private val lock = Any()
    private var state: JSONObject = loadState()
    private val queue = Executors.newSingleThreadExecutor { r ->
        Thread(r, "poke-bundle").apply { isDaemon = true }
    }

    private fun loadState(): JSONObject {
        val obj = try {
            if (stateFile.isFile) JSONObject(stateFile.readText(Charsets.UTF_8)) else JSONObject()
        } catch (e: Exception) {
            JSONObject()
        }
        if (!obj.has("uuid")) {
            obj.put("uuid", java.util.UUID.randomUUID().toString())
            writeState(obj)
        }
        return obj
    }

    private fun writeState(obj: JSONObject) {
        try {
            val tmp = File(rootDir, "state.json.tmp")
            tmp.writeText(obj.toString(), Charsets.UTF_8)
            if (stateFile.exists()) stateFile.delete()
            tmp.renameTo(stateFile)
        } catch (e: Exception) { /* 状态落盘失败不阻塞 */ }
    }

    private fun persistState() = writeState(state)

    private fun activeCode(): Int? =
        if (state.has("active") && !state.isNull("active")) state.optInt("active") else null

    private fun pending(): JSONObject? =
        if (state.has("pending") && !state.isNull("pending")) state.optJSONObject("pending") else null

    private fun bundleDir(code: Int) = File(rootDir, "bundles/$code")

    // ---------- manifest ----------

    fun builtinManifest(): JSONObject? {
        return try {
            val text = context.assets.open("www/bundle-manifest.json").bufferedReader(Charsets.UTF_8).readText()
            JSONObject(text)
        } catch (e: Exception) {
            null
        }
    }

    fun manifestFor(code: Int): JSONObject? {
        if (code == ServerConfig.BUILTIN_BUNDLE) return builtinManifest()
        return try {
            val f = File(bundleDir(code), "manifest.json")
            if (f.isFile) JSONObject(f.readText(Charsets.UTF_8)) else null
        } catch (e: Exception) {
            null
        }
    }

    fun activeCodeOrBuiltin(): Int = activeCode() ?: ServerConfig.BUILTIN_BUNDLE

    fun activeVersionOrBuiltin(): String = activeManifest()?.optString("version") ?: ServerConfig.BUNDLE_VERSION

    fun activeManifest(): JSONObject? {
        val code = activeCode()
        if (code != null) manifestFor(code)?.let { return it }
        return builtinManifest()
    }

    /** 资源两级查找：热更新生效目录优先，缺失回退内置 www（由调用方处理 assets）。 */
    fun resolveHotFile(rel: String): File? {
        val code = activeCode() ?: return null
        val base = File(bundleDir(code), "files")
        val candidate = File(base, rel)
        // 路径穿越校验（与原壳 canonical 校验等价）
        if (!candidate.canonicalPath.startsWith(base.canonicalPath)) return null
        return if (candidate.isFile) candidate else null
    }

    // ---------- 桥方法 ----------

    fun bundleInfo(): String {
        synchronized(lock) {
            val builtin = builtinManifest()
            val active = activeManifest()
            val info = JSONObject()
            info.put("builtin", ServerConfig.BUILTIN_BUNDLE)
            info.put("active", activeCode() ?: ServerConfig.BUILTIN_BUNDLE)
            info.put("nativeApi", ServerConfig.NATIVE_API)
            info.put("version", active?.optString("version") ?: "3.1.0")
            info.put("builtinVersion", builtin?.optString("version") ?: "3.1.0")
            val p = pending()
            if (p != null) {
                info.put("pending", p.optInt("code"))
                info.put("pendingVersion", if (p.has("version") && !p.isNull("version")) p.optString("version") else JSONObject.NULL)
                info.put("mandatory", p.optBoolean("mandatory", false))
            } else {
                info.put("pending", JSONObject.NULL)
                info.put("pendingVersion", JSONObject.NULL)
                info.put("mandatory", false)
            }
            return info.toString()
        }
    }

    fun bundleOk() {
        synchronized(lock) {
            val code = activeCode() ?: return
            val records = state.optJSONObject("records") ?: JSONObject()
            val rec = JSONObject()
            rec.put("tried", true)
            rec.put("fails", 0)
            records.put(code.toString(), rec)
            state.put("records", records)
            persistState()
        }
    }

    fun bundleApply(): String {
        synchronized(lock) {
            val p = pending() ?: return "没有下载好的资源更新"
            val code = p.optInt("code")
            val dir = bundleDir(code)
            val manifest = manifestFor(code) ?: return "下载的资源更新不完整"
            if (!verifyStaged(manifest, dir)) return "下载的资源更新不完整"
            state.put("active", code)
            state.remove("pending")
            val records = state.optJSONObject("records") ?: JSONObject()
            val rec = JSONObject()
            rec.put("tried", false)
            rec.put("fails", 0)
            records.put(code.toString(), rec)
            state.put("records", records)
            persistState()
            return "ok"
        }
    }

    fun restoreBuiltin() {
        synchronized(lock) {
            state.remove("active")
            persistState()
        }
    }

    private fun verifyStaged(manifest: JSONObject, dir: File): Boolean {
        val filesDir = File(dir, "files")
        if (!filesDir.isDirectory) return true // 没有增量文件（纯版本号推进）也算完整
        val files = manifest.optJSONObject("files") ?: return false
        var ok = true
        filesDir.walkTopDown().forEach { f ->
            if (!f.isFile) return@forEach
            val rel = f.relativeTo(filesDir).path.replace(File.separatorChar, '/')
            val meta = files.optJSONArray(rel)
            val expect = meta?.optString(0, "") ?: ""
            if (expect.isEmpty()) { ok = false; return@forEach }
            val actual = try {
                SaveStore.bytesToHex(MessageDigest.getInstance("SHA-256").digest(f.readBytes()))
            } catch (e: Exception) {
                ok = false; return@forEach
            }
            if (actual != expect) ok = false
        }
        return ok
    }

    // ---------- checkUpdate（APK 版本线 + 附带推送 pending 信息，对应 m/P.java case 1） ----------

    fun checkUpdate() {
        queue.execute {
            var json = "{}"
            try {
                val data = fetchData(LATEST_URL, 256 * 1024, ua = null)
                val text = String(data, Charsets.UTF_8)
                JSONObject(text) // 验一下是 JSON 才原文转发
                json = text
            } catch (e: Exception) { /* 拉不到就不推 check */ }
            js.pokeUpdate("check", json)
            val p = synchronized(lock) { pending() }
            if (p != null) {
                val info = JSONObject()
                info.put("code", p.optInt("code"))
                info.put("version", if (p.has("version") && !p.isNull("version")) p.optString("version") else JSONObject.NULL)
                info.put("mandatory", p.optBoolean("mandatory", false))
                info.put("notes", p.optString("notes", ""))
                js.pokeUpdate("bundle", info.toString())
            }
        }
    }

    // ---------- bundleCheck（w.b() 全流程） ----------

    fun bundleCheck() {
        queue.execute {
            try {
                runBundleCheck()
            } catch (e: CheckError) {
                js.pokeUpdate("error", JSONObject().put("reason", e.message ?: "检查更新失败").toString())
            } catch (e: Exception) {
                js.pokeUpdate("error", JSONObject().put("reason", e.message ?: "检查更新失败").toString())
            }
        }
    }

    private class CheckError(message: String) : Exception(message)

    private fun fetchData(urlString: String, maxBytes: Int, ua: String? = HOTUPDATE_UA): ByteArray {
        val conn = URL(urlString).openConnection() as HttpURLConnection
        try {
            conn.connectTimeout = 15_000
            conn.readTimeout = 30_000
            conn.instanceFollowRedirects = true
            if (ua != null) conn.setRequestProperty("User-Agent", ua)
            val status = conn.responseCode
            if (status !in 200..299) throw CheckError("下载失败（HTTP $status）")
            val out = ByteArrayOutputStream()
            val buf = ByteArray(32 * 1024)
            var total = 0
            conn.inputStream.use { input ->
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    total += n
                    if (total > maxBytes) throw CheckError("下载内容异常")
                    out.write(buf, 0, n)
                }
            }
            return out.toByteArray()
        } finally {
            conn.disconnect()
        }
    }

    private fun sha256Hex(data: ByteArray): String =
        SaveStore.bytesToHex(MessageDigest.getInstance("SHA-256").digest(data))

    private fun none() = js.pokeUpdate("none", "{}")

    private fun runBundleCheck() {
        // 1) 频道 + 验签
        val channelData = fetchData(CHANNEL_URL, 64 * 1024)
        val sigData = fetchData("$CHANNEL_URL.sig", 16 * 1024)
        verifyChannelSignature(channelData, sigData)
        val channel = try {
            JSONObject(String(channelData, Charsets.UTF_8))
        } catch (e: Exception) {
            none(); return
        }
        val offer = channel.optJSONObject("bundle")
        val code = offer?.optInt("code", -1) ?: -1
        val manifestPath = offer?.optString("manifest", "") ?: ""
        val manifestSha = offer?.optString("sha256", "") ?: ""
        if (offer == null || code < 0 || manifestPath.isEmpty() || manifestSha.isEmpty()) {
            none(); return
        }
        // 2) 决策（m/p.java d()）
        val seq = channel.optInt("seq", 0)
        synchronized(lock) {
            if (seq < state.optInt("seq", 0)) { none(); return }
        }
        if (offer.has("minNative") && offer.optInt("minNative") > ServerConfig.NATIVE_API) { none(); return }
        val target = offer.optJSONObject("targetApk")
        if (target != null) {
            if (target.has("min") && ServerConfig.BUILTIN_BUNDLE >= 0 && 63 < target.optInt("min")) { none(); return }
            if (target.has("max") && 63 > target.optInt("max")) { none(); return }
        }
        if (offer.has("rollout")) {
            val rollout = offer.optDouble("rollout", 1.0)
            if (rollout < 1.0) {
                val uuid = synchronized(lock) { state.optString("uuid", "") }
                val bucketHex = sha256Hex(uuid.toByteArray(Charsets.UTF_8)).substring(0, 8)
                val bucket = bucketHex.toLong(16).toDouble() / 4294967295.0
                if (bucket > rollout) { none(); return }
            }
        }
        val isCurrent = synchronized(lock) {
            val cur = code == (activeCode() ?: ServerConfig.BUILTIN_BUNDLE) && pending() == null
            if (cur) {
                state.put("seq", seq)
                persistState()
            }
            cur
        }
        if (isCurrent) { none(); return }
        // 3) manifest（相对站点根）
        val manifestData = fetchData(SITE_ROOT + manifestPath, 4 * 1024 * 1024)
        if (sha256Hex(manifestData) != manifestSha) throw CheckError("资源清单校验失败")
        val manifest = try {
            JSONObject(String(manifestData, Charsets.UTF_8))
        } catch (e: Exception) {
            throw CheckError("资源清单校验失败")
        }
        if (manifest.optInt("bundle", -1) != code) throw CheckError("资源清单校验失败")
        val activeAssets = activeManifest()?.optString("assets", "") ?: ""
        if (manifest.optString("assets", "") != activeAssets) {
            // 资源代际不同 -> 需要先更新安装包
            none(); return
        }
        // 4) diff
        val newFiles = manifest.optJSONObject("files") ?: JSONObject()
        val oldFiles = activeManifest()?.optJSONObject("files") ?: JSONObject()
        data class Todo(val path: String, val sha: String, val size: Int)
        val todo = ArrayList<Todo>()
        var totalBytes = 0L
        val keys = newFiles.keys()
        while (keys.hasNext()) {
            val path = keys.next()
            val meta = newFiles.optJSONArray(path) ?: continue
            val sha = meta.optString(0, "")
            if (sha.isEmpty()) continue
            val size = if (meta.length() > 1) meta.optInt(1, 0) else 0
            val oldSha = oldFiles.optJSONArray(path)?.optString(0, "") ?: ""
            if (oldSha != sha) {
                todo.add(Todo(path, sha, size))
                totalBytes += size
            }
        }
        // 5) 下载：优先增量 zip 包，缺的文件走 objects/
        val staging = File(rootDir, "bundles/$code.tmp")
        val filesDir = File(staging, "files")
        staging.deleteRecursively()
        filesDir.mkdirs()
        val fromCode = synchronized(lock) { activeCode() } ?: ServerConfig.BUILTIN_BUNDLE
        var packEntries: Map<String, ByteArray> = emptyMap()
        val packs = manifest.optJSONArray("packs")
        if (packs != null) {
            for (i in 0 until packs.length()) {
                val pack = packs.optJSONObject(i) ?: continue
                val file = pack.optString("file", "")
                val packSha = pack.optString("sha256", "")
                val packSize = pack.optInt("size", 0)
                if (pack.optInt("from", -1) != fromCode || file.isEmpty() || packSha.isEmpty() ||
                    packSize <= 0 || !PACK_NAME.matches(file)
                ) continue
                try {
                    val zipData = fetchData(SITE_ROOT + file, 128 * 1024 * 1024)
                    if (zipData.size == packSize && sha256Hex(zipData) == packSha) {
                        unzipEntries(zipData)?.let { packEntries = it }
                    }
                } catch (e: Exception) { /* 包下不动就走单文件通道 */ }
                break
            }
        }
        var doneBytes = 0L
        val version = if (offer.has("version") && !offer.isNull("version")) offer.optString("version") else null
        for (item in todo) {
            val ext = item.path.substringAfterLast('.', "").let { if (it.isEmpty() || "/" in it) "" else ".$it" }
            val data = packEntries[item.sha + ext]
                ?: fetchData(SITE_ROOT + "objects/${item.sha}$ext", 64 * 1024 * 1024)
            if (sha256Hex(data) != item.sha) throw CheckError("${item.path} 的哈希不对")
            val dest = File(filesDir, item.path)
            dest.parentFile?.mkdirs()
            dest.writeBytes(data)
            doneBytes += item.size
            val progress = JSONObject()
            progress.put("code", code)
            progress.put("version", version ?: JSONObject.NULL)
            progress.put("done", doneBytes)
            progress.put("total", totalBytes)
            js.pokeUpdate("progress", progress.toString())
        }
        File(staging, "manifest.json").writeText(String(manifestData, Charsets.UTF_8), Charsets.UTF_8)
        // 6) 转正 + 状态落盘
        val finalDir = bundleDir(code)
        finalDir.deleteRecursively()
        finalDir.parentFile?.mkdirs()
        if (!staging.renameTo(finalDir)) {
            staging.copyRecursively(finalDir, overwrite = true)
            staging.deleteRecursively()
        }
        synchronized(lock) {
            state.put("seq", seq)
            val p = JSONObject()
            p.put("code", code)
            p.put("version", version ?: JSONObject.NULL)
            p.put("mandatory", offer.optBoolean("mandatory", false))
            p.put("notes", offer.optString("notes", ""))
            state.put("pending", p)
            persistState()
        }
        val ready = JSONObject()
        ready.put("code", code)
        ready.put("version", version ?: JSONObject.NULL)
        ready.put("mandatory", offer.optBoolean("mandatory", false))
        ready.put("notes", offer.optString("notes", ""))
        ready.put("bytes", totalBytes)
        ready.put("files", todo.size)
        js.pokeUpdate("ready", ready.toString())
    }

    /** ECDSA P-256 验签：.sig 是 base64 的 DER 签名，数据为频道 JSON 原文字节。 */
    private fun verifyChannelSignature(channelData: ByteArray, sigData: ByteArray) {
        try {
            val sigText = String(sigData, Charsets.UTF_8).trim()
            val sigBytes = Base64.getMimeDecoder().decode(sigText)
            val spki = Base64.getDecoder().decode(CHANNEL_PUBKEY_B64)
            val key = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(spki))
            val verifier = Signature.getInstance("SHA256withECDSA")
            verifier.initVerify(key)
            verifier.update(channelData)
            if (!verifier.verify(sigBytes)) throw CheckError("频道签名校验失败")
        } catch (e: CheckError) {
            throw e
        } catch (e: Exception) {
            throw CheckError("频道签名校验失败")
        }
    }

    private fun unzipEntries(zip: ByteArray): Map<String, ByteArray>? {
        val result = HashMap<String, ByteArray>()
        try {
            ZipInputStream(zip.inputStream()).use { zin ->
                var total = 0L
                while (true) {
                    val entry = zin.nextEntry ?: break
                    if (entry.isDirectory) continue
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = zin.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > 512L * 1024 * 1024) return null
                        out.write(buf, 0, n)
                    }
                    result[entry.name] = out.toByteArray()
                }
            }
        } catch (e: Exception) {
            return null
        }
        return result
    }
}
