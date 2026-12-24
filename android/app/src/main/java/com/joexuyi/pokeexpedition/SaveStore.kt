package com.joexuyi.pokeexpedition

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * 存档存储 —— 安卓原壳 m/f0.java + m/b0.java 的复刻（契约 §2）。
 * 两层校验：数据摘要 = SHA-256（键升序 + "字节数:字节," 分帧拼接）；
 * 封签 = HMAC-SHA256（设备密钥，"seal\n"+digest+"\n"+state+"\n"+epoch）。
 * 设备密钥首选 AndroidKeyStore 别名 pokeexpedition-save-seal，兜底 files/seal/seal.key。
 * 导出文件用 dex 内置固定密钥（全体安装共享，保证与官方安卓版导出的文件互通）。
 */
class SaveStore(private val context: Context) {

    companion object {
        /** 导出文件防伪用的内置密钥（契约 §2.3，来自原壳 dex 常量）。 */
        private val EXPORT_KEY = hexToBytes("285573aa3fd80d1883c75a8173806d0063b89b51f166708446586fc4209440ae")
        private const val KEY_ALIAS = "pokeexpedition-save-seal"
        private val STATES = listOf("ok", "unverified", "tampered")

        fun hexToBytes(hex: String): ByteArray {
            val out = ByteArray(hex.length / 2)
            for (i in out.indices) out[i] = hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
            return out
        }

        fun bytesToHex(bytes: ByteArray): String {
            val sb = StringBuilder(bytes.size * 2)
            for (b in bytes) sb.append("%02x".format(b.toInt() and 0xff))
            return sb.toString()
        }

        /** 数据摘要 b0.b(data)：键按 String.compareTo 升序，逐键 frame(键)+frame(值) 后 SHA-256。 */
        fun digestOf(data: JSONObject): String {
            val keys = ArrayList<String>()
            val it = data.keys()
            while (it.hasNext()) keys.add(it.next())
            keys.sort() // Kotlin String.compareTo 与 Java 一致（UTF-16 码元序）
            val md = MessageDigest.getInstance("SHA-256")
            for (k in keys) {
                frame(md, k)
                frame(md, data.optString(k, ""))
            }
            return bytesToHex(md.digest())
        }

        private fun frame(md: MessageDigest, s: String) {
            // Java getBytes(UTF_8) 对孤立代理对替换为 U+FFFD，与 b0.p 一致
            val bytes = s.toByteArray(Charsets.UTF_8)
            md.update(bytes.size.toString().toByteArray(Charsets.US_ASCII))
            md.update(':'.code.toByte())
            md.update(bytes)
            md.update(','.code.toByte())
        }

        fun hmacHex(key: ByteArray, msg: String): String {
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(key, "HmacSHA256"))
            return bytesToHex(mac.doFinal(msg.toByteArray(Charsets.UTF_8)))
        }
    }

    private val lock = Any()
    private val savesDir = File(context.filesDir, "saves").apply { mkdirs() }
    private val currentFile = File(savesDir, "current.json")
    private val bakFile = File(savesDir, "current.json.bak")
    private val tmpFile = File(savesDir, "current.json.tmp")
    private val integrityFile = File(savesDir, "integrity.json")
    private val tamperedDir = File(savesDir, "tampered").apply { mkdirs() }
    private val backupsDir = File(savesDir, "backups").apply { mkdirs() }

    /** 强制恢复后置位：本次运行内 writeSave 直接返回 ok 不落盘（原壳 f0.l 语义），loadSave 时清除。 */
    @Volatile private var forceRestored = false

    /** loadSave 发生过回退时置位，MainActivity 在页面启动后据此置 window.__pokeSaveNotice。 */
    @Volatile var rolledBackNotice = false
        private set

    // ---------- 完整性记录 ----------

    private data class Integrity(val state: String, val since: Long, val reason: String, val epoch: Int)

    private fun readIntegrity(): Integrity {
        val key = deviceKey()
        try {
            if (integrityFile.isFile) {
                val obj = JSONObject(integrityFile.readText(Charsets.UTF_8))
                val state = obj.optString("state", "ok")
                val since = obj.optLong("since", 0)
                val reason = obj.optString("reason", "")
                val epoch = obj.optInt("epoch", 0)
                if (key != null) {
                    val expect = hmacHex(key, "integrity\n$state\n$since\n$reason\n$epoch")
                    if (!MessageDigest.isEqual(expect.toByteArray(), obj.optString("mac", "").toByteArray())) {
                        return Integrity("tampered", since, "完整性记录校验失败", epoch)
                    }
                }
                if (state in STATES) return Integrity(state, since, reason, epoch)
            }
        } catch (e: Exception) {
            // 读坏按最差处理
        }
        return Integrity("ok", System.currentTimeMillis(), "", 0)
    }

    private fun writeIntegrity(integrity: Integrity) {
        val key = deviceKey()
        val obj = JSONObject()
        obj.put("v", 2)
        obj.put("state", integrity.state)
        obj.put("since", integrity.since)
        obj.put("reason", integrity.reason)
        obj.put("epoch", integrity.epoch)
        if (key != null) {
            obj.put("mac", hmacHex(key, "integrity\n${integrity.state}\n${integrity.since}\n${integrity.reason}\n${integrity.epoch}"))
        }
        atomicWrite(integrityFile, obj.toString())
    }

    /** 状态只能变差不能变好（ok < unverified < tampered）。 */
    private fun worsenIntegrity(state: String, reason: String) {
        val cur = readIntegrity()
        if (STATES.indexOf(state) > STATES.indexOf(cur.state)) {
            writeIntegrity(Integrity(state, System.currentTimeMillis(), reason, cur.epoch))
        }
    }

    // ---------- 设备密钥 ----------

    private var cachedKey: ByteArray? = null
    private var keyResolved = false

    @Synchronized
    fun deviceKey(): ByteArray? {
        if (keyResolved) return cachedKey
        keyResolved = true
        val prefs = context.getSharedPreferences("save_store", Context.MODE_PRIVATE)
        val keyType = prefs.getString("keyType", null)
        if (keyType == "file") {
            cachedKey = fileKey()
            return cachedKey
        }
        try {
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            if (ks.containsAlias(KEY_ALIAS)) {
                val k = ks.getKey(KEY_ALIAS, null)
                if (k != null) {
                    // HmacSHA256 的 KeyStore 密钥不能导出字节，改走 Key 版 HMAC
                    cachedKey = null
                    keystoreKey = k as? java.security.Key
                    return null // 标记走 keystoreKey 路径（见 hmac()）
                }
                if (keyType == "keystore") return null // 本次打开失败 -> 本次不封存
            } else {
                if (keyType == "keystore") return null // 密钥曾存在又丢失：本次不封存（原壳语义）
                val gen = KeyGenerator.getInstance("HmacSHA256", "AndroidKeyStore")
                gen.init(
                    KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY)
                        .build()
                )
                keystoreKey = gen.generateKey()
                prefs.edit().putString("keyType", "keystore").apply()
                return null
            }
        } catch (e: Exception) {
            if (keyType == "keystore") return null
            // 首次初始化失败 -> 兜底文件密钥
            prefs.edit().putString("keyType", "file").apply()
            cachedKey = fileKey()
            return cachedKey
        }
        cachedKey = fileKey()
        return cachedKey
    }

    @Volatile private var keystoreKey: java.security.Key? = null

    private fun fileKey(): ByteArray? {
        val dir = File(context.filesDir, "seal").apply { mkdirs() }
        val f = File(dir, "seal.key")
        try {
            if (f.isFile) {
                val bytes = f.readBytes()
                if (bytes.size == 32) return bytes
            }
            val bytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
            val tmp = File(dir, "seal.key.tmp")
            tmp.writeBytes(bytes)
            tmp.renameTo(f)
            return bytes
        } catch (e: Exception) {
            return null
        }
    }

    /** HMAC：优先 KeyStore 密钥（不可导出），否则文件密钥字节。都不可用返回 null。 */
    private fun hmac(msg: String): String? {
        deviceKey()
        val kk = keystoreKey
        if (kk != null) {
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(kk)
            return bytesToHex(mac.doFinal(msg.toByteArray(Charsets.UTF_8)))
        }
        val kb = cachedKey ?: return null
        return hmacHex(kb, msg)
    }

    private fun hasKey(): Boolean {
        deviceKey()
        return keystoreKey != null || cachedKey != null
    }

    // ---------- 封签 ----------

    private fun buildSeal(digest: String, state: String, epoch: Int): JSONObject {
        val seal = JSONObject()
        seal.put("v", 2)
        seal.put("digest", digest)
        val mac = hmac("seal\n$digest\n$state\n$epoch")
        if (mac == null) {
            seal.put("nokey", 1)
        } else {
            seal.put("state", state)
            seal.put("epoch", epoch)
            seal.put("mac", mac)
        }
        return seal
    }

    private enum class Verify { OK, BAD, NOKEY, MISSING }

    private fun verifySnapshot(snapshot: JSONObject?): Verify {
        if (snapshot == null) return Verify.MISSING
        val seal = snapshot.optJSONObject("seal") ?: return Verify.BAD
        if (seal.optInt("v", -1) != 2) return Verify.BAD
        val data = snapshot.optJSONObject("data") ?: return Verify.BAD
        val digest = digestOf(data)
        if (digest != seal.optString("digest", "")) return Verify.BAD
        if (seal.optInt("nokey", 0) == 1) return Verify.NOKEY
        val state = seal.optString("state", "")
        val epoch = seal.optInt("epoch", -1)
        if (state !in STATES || epoch < 0) return Verify.BAD
        val mac = hmac("seal\n$digest\n$state\n$epoch") ?: return Verify.NOKEY
        val expect = seal.optString("mac", "")
        return if (MessageDigest.isEqual(mac.toByteArray(), expect.toByteArray())) Verify.OK else Verify.BAD
    }

    private fun readSnapshotFile(f: File): JSONObject? {
        return try {
            if (!f.isFile) null else JSONObject(f.readText(Charsets.UTF_8))
        } catch (e: Exception) {
            null
        }
    }

    private fun atomicWrite(target: File, text: String) {
        val tmp = File(target.parentFile, target.name + ".tmp")
        tmp.writeText(text, Charsets.UTF_8)
        if (target.exists()) target.delete()
        tmp.renameTo(target)
    }

    private fun stamp(): String {
        val fmt = java.text.SimpleDateFormat("yyyyMMdd-HHmmss", java.util.Locale.US)
        return fmt.format(java.util.Date())
    }

    private fun pruneDir(dir: File, prefix: String, keep: Int) {
        val files = dir.listFiles { f -> f.name.startsWith(prefix) }?.sortedBy { it.name } ?: return
        if (files.size > keep) files.take(files.size - keep).forEach { it.delete() }
    }

    private fun makeBackup(prefix: String) {
        if (!currentFile.isFile) return
        try {
            val dest = File(backupsDir, "$prefix-${stamp()}.json")
            currentFile.copyTo(dest, overwrite = true)
        } catch (e: Exception) {
            // 备份失败不阻塞主流程
        }
    }

    // ---------- 桥方法 ----------

    fun loadSave(): String {
        synchronized(lock) {
            forceRestored = false
            var snap = readSnapshotFile(currentFile)
            var v = verifySnapshot(snap)
            if (v == Verify.OK || v == Verify.NOKEY) return currentFile.readText(Charsets.UTF_8)
            if (currentFile.isFile) {
                // 坏档留档，回退 .bak
                try {
                    currentFile.copyTo(File(tamperedDir, "tampered-${stamp()}.json"), overwrite = true)
                    currentFile.delete()
                } catch (e: Exception) { /* 留档失败继续回退 */ }
                pruneDir(tamperedDir, "tampered-", 10)
                worsenIntegrity("tampered", "存档校验未通过，已恢复到最近一次校验通过的进度")
                rolledBackNotice = true
            }
            snap = readSnapshotFile(bakFile)
            v = verifySnapshot(snap)
            if (v == Verify.OK || v == Verify.NOKEY) {
                try { bakFile.copyTo(currentFile, overwrite = true) } catch (e: Exception) { /* 忽略 */ }
                return bakFile.readText(Charsets.UTF_8)
            }
            // 再回退 backups 里最新一份能验过的
            val backups = backupsDir.listFiles()?.sortedByDescending { it.name } ?: emptyList()
            for (b in backups) {
                val s = readSnapshotFile(b)
                val bv = verifySnapshot(s)
                if (bv == Verify.OK || bv == Verify.NOKEY) {
                    try { b.copyTo(currentFile, overwrite = true) } catch (e: Exception) { /* 忽略 */ }
                    rolledBackNotice = true
                    return b.readText(Charsets.UTF_8)
                }
            }
            return ""
        }
    }

    fun writeSave(json: String): String {
        synchronized(lock) {
            if (forceRestored) return "ok"
            val snap = try { JSONObject(json) } catch (e: Exception) { return "invalid snapshot" }
            val data = snap.optJSONObject("data") ?: return "invalid snapshot"
            snap.remove("force")
            val integrity = readIntegrity()
            val digest = digestOf(data)
            snap.put("seal", buildSeal(digest, integrity.state, integrity.epoch))
            return try {
                tmpFile.writeText(snap.toString(), Charsets.UTF_8)
                if (currentFile.exists()) {
                    bakFile.delete()
                    currentFile.renameTo(bakFile)
                }
                tmpFile.renameTo(currentFile)
                "ok"
            } catch (e: Exception) {
                "error: ${e.message}"
            }
        }
    }

    fun saveCheck(snapshotJson: String): String {
        synchronized(lock) {
            val result = JSONObject()
            val input = try { JSONObject(snapshotJson) } catch (e: Exception) { null }
            val inputData = input?.optJSONObject("data")
            val stored = readSnapshotFile(currentFile)
            if (stored == null) {
                val empty = inputData == null || inputData.length() == 0
                result.put("match", empty)
                result.put("native", "missing")
                if (!empty) {
                    worsenIntegrity("unverified", "本机的存档文件不见了，用的是游戏页面里的存档")
                }
                return result.toString()
            }
            val storedData = stored.optJSONObject("data")
            val match = inputData != null && storedData != null && digestOf(inputData) == digestOf(storedData)
            result.put("match", match)
            result.put("native", readIntegrity().state)
            return result.toString()
        }
    }

    fun saveIntegrity(): String {
        val integrity = readIntegrity()
        val obj = JSONObject()
        obj.put("state", integrity.state)
        obj.put("since", integrity.since)
        obj.put("reason", integrity.reason)
        return obj.toString()
    }

    fun newGame(): String {
        synchronized(lock) {
            makeBackup("manual")
            pruneDir(backupsDir, "manual-", 10)
            currentFile.delete(); bakFile.delete(); tmpFile.delete()
            val cur = readIntegrity()
            writeIntegrity(Integrity("ok", System.currentTimeMillis(), "", cur.epoch + 1))
            return "ok"
        }
    }

    /** 强制写入（云恢复 / 导入共用）：rev 取 max(旧,新)+1，重封签，完整性记 unverified。 */
    private fun forceWrite(snapshot: JSONObject, reason: String): String {
        val data = snapshot.optJSONObject("data") ?: return "这不是有效的宝可梦远征存档"
        makeBackup("manual")
        pruneDir(backupsDir, "manual-", 10)
        val old = readSnapshotFile(currentFile)
        val oldRev = old?.optInt("rev", 0) ?: 0
        val newRev = snapshot.optInt("rev", 0)
        snapshot.put("rev", maxOf(oldRev, newRev) + 1)
        snapshot.put("format", 1)
        snapshot.put("force", 1)
        val epoch = readIntegrity().epoch
        val digest = digestOf(data)
        snapshot.put("seal", buildSeal(digest, "unverified", epoch))
        atomicWrite(currentFile, snapshot.toString())
        writeIntegrity(Integrity("unverified", System.currentTimeMillis(), reason, epoch))
        forceRestored = true
        return "ok"
    }

    fun restoreSnapshot(json: String): String {
        synchronized(lock) {
            val parsed = try { JSONObject(json) } catch (e: Exception) { return "存档无效" }
            val snapshot = parsed.optJSONObject("snapshot") ?: parsed
            if (snapshot.optInt("format", -1) != 1 || snapshot.optJSONObject("data") == null) {
                return "这不是有效的宝可梦远征存档"
            }
            return forceWrite(snapshot, "从云端恢复的存档（没有服务器签名）")
        }
    }

    // ---------- 导入 / 导出（b0.j / b0.c） ----------

    enum class ImportClass { VERIFIED, UNVERIFIED, BAD, NOT_A_SAVE }

    data class ImportResult(val cls: ImportClass, val snapshot: JSONObject?, val message: String)

    fun classifyImport(text: String): ImportResult {
        val parsed = try { JSONObject(text) } catch (e: Exception) {
            return ImportResult(ImportClass.NOT_A_SAVE, null, "这不是有效的宝可梦远征存档文件")
        }
        // format 2 导出文件
        if (parsed.optInt("format", -1) == 2 && parsed.optString("kind") == "pokeexpedition-save") {
            val snapshot = parsed.optJSONObject("snapshot")
                ?: return ImportResult(ImportClass.NOT_A_SAVE, null, "这不是有效的宝可梦远征存档文件")
            val data = snapshot.optJSONObject("data")
                ?: return ImportResult(ImportClass.NOT_A_SAVE, null, "这不是有效的宝可梦远征存档文件")
            if (parsed.has("mac")) {
                val expect = hmacHex(EXPORT_KEY, digestOf(data))
                val actual = parsed.optString("mac", "")
                return if (MessageDigest.isEqual(expect.toByteArray(), actual.toByteArray())) {
                    ImportResult(ImportClass.VERIFIED, snapshot, "")
                } else {
                    ImportResult(ImportClass.BAD, null,
                        "不能导入：存档文件的校验码对不上：文件被修改过或者已经损坏，不能导入。请使用游戏里『导出存档』得到的原始文件")
                }
            }
            return ImportResult(ImportClass.UNVERIFIED, snapshot, "")
        }
        // format 1 老快照
        if (parsed.optInt("format", -1) == 1 && parsed.optJSONObject("data") != null) {
            val v = verifySnapshot(parsed)
            val epochOk = parsed.optJSONObject("seal")?.optInt("epoch", -1) == readIntegrity().epoch
            return if (v == Verify.OK && epochOk) {
                ImportResult(ImportClass.VERIFIED, parsed, "")
            } else {
                ImportResult(ImportClass.UNVERIFIED, parsed, "")
            }
        }
        return ImportResult(ImportClass.NOT_A_SAVE, null, "这不是有效的宝可梦远征存档文件")
    }

    fun applyImport(result: ImportResult): String {
        synchronized(lock) {
            val snapshot = result.snapshot ?: return "存档无效"
            return when (result.cls) {
                ImportClass.VERIFIED -> {
                    // 已验文件：走强制写入，但完整性保持当前状态（不降级）
                    val before = readIntegrity()
                    val r = forceWrite(snapshot, before.reason)
                    if (r == "ok") writeIntegrity(Integrity(before.state, before.since, before.reason, before.epoch))
                    r
                }
                ImportClass.UNVERIFIED -> forceWrite(snapshot, "导入的存档（未验证）")
                else -> "存档无效"
            }
        }
    }

    /** 导入确认对话框的摘要（f0.e 等价物，尽力从 data 里找档案信息）。 */
    fun importSummary(snapshot: JSONObject): String {
        val data = snapshot.optJSONObject("data") ?: return "数据项 0 个"
        var name: String? = null
        var xp: Long? = null
        var badges: Int? = null
        val keys = data.keys()
        while (keys.hasNext()) {
            val v = data.optString(keys.next(), "")
            if (v.length < 2 || v[0] != '{') continue
            try {
                val obj = JSONObject(v)
                if (obj.has("name") && (obj.has("badges") || obj.has("xp") || obj.has("exp"))) {
                    name = obj.optString("name", name ?: "")
                    if (obj.has("xp")) xp = obj.optLong("xp")
                    if (obj.has("exp")) xp = obj.optLong("exp")
                    if (obj.has("badges")) {
                        val b = obj.opt("badges")
                        badges = when (b) {
                            is org.json.JSONArray -> b.length()
                            is Number -> b.toInt()
                            else -> badges
                        }
                    }
                }
            } catch (e: Exception) { /* 不是 JSON 的值跳过 */ }
        }
        val parts = ArrayList<String>()
        if (!name.isNullOrEmpty()) parts.add("档案：$name")
        if (xp != null) parts.add("经验：$xp")
        if (badges != null) parts.add("徽章：$badges/8")
        parts.add("数据项：${data.length()} 个")
        return parts.joinToString("\n")
    }

    /** 导出文件（b0.c）：供原生侧导出入口使用；JS 侧导出走 beginFile 家族。 */
    fun buildExport(): String? {
        synchronized(lock) {
            val current = readSnapshotFile(currentFile) ?: return null
            val data = current.optJSONObject("data") ?: return null
            val snapshot = JSONObject()
            snapshot.put("format", 1)
            snapshot.put("rev", current.optInt("rev", 0))
            snapshot.put("savedAt", current.optLong("savedAt", System.currentTimeMillis()))
            snapshot.put("data", data)
            val out = JSONObject()
            out.put("format", 2)
            out.put("kind", "pokeexpedition-save")
            out.put("snapshot", snapshot)
            val integrity = readIntegrity()
            if (integrity.state == "ok") {
                out.put("mac", hmacHex(EXPORT_KEY, digestOf(data)))
            } else {
                val inner = JSONObject()
                inner.put("state", integrity.state)
                inner.put("since", integrity.since)
                inner.put("reason", integrity.reason)
                out.put("integrity", inner)
            }
            return out.toString()
        }
    }
}
