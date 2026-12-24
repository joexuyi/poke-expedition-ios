package com.joexuyi.pokeexpedition

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import android.webkit.JavascriptInterface
import org.json.JSONObject
import java.io.File
import java.security.MessageDigest

/**
 * JS 桥：window.PokeShell（契约 §1–§10，共 47 个方法）。
 * 行为与官方安卓原壳一致，唯三处按私服版要求改造：
 *  - appIdentity 的 base 写死家里私服；
 *  - apiRequest 只连家里私服（ApiClient）；
 *  - 对战 WS 白名单只放行私服，官方形状地址改写到私服（WsClient）。
 * signer 恒为 null（私服不验官方指纹，我们也不模仿官方签名）。
 * canPickFile 故意不实现（与原壳一致，游戏自己回退内嵌 UI）。
 */
class Bridge(
    private val activity: Activity,
    private val js: JsEval,
    private val saves: SaveStore,
    private val api: ApiClient,
    private val files: FileDownloads,
    private val bundles: BundleUpdater,
    private val ws: WsClient,
    private val lan: LanLink,
    private val ui: UiCallbacks
) {
    interface UiCallbacks {
        fun onShowMenu()
        fun onImportSave()
    }

    private val appContext: Context get() = activity.applicationContext

    // ---------- §1 身份 ----------

    @JavascriptInterface
    fun nativeApi(): Int = ServerConfig.NATIVE_API

    @JavascriptInterface
    fun appVersion(): String = "3.1.0"

    @JavascriptInterface
    fun appIdentity(): String {
        val o = JSONObject()
        o.put("platform", "android")
        o.put("env", "prod")
        o.put("base", ServerConfig.BASE)
        o.put("apk", 63)
        o.put("version", "3.1.0")
        o.put("signer", JSONObject.NULL)
        o.put("bundle", bundles.activeCodeOrBuiltin())
        o.put("bundleVersion", bundles.activeVersionOrBuiltin())
        o.put("nativeApi", ServerConfig.NATIVE_API)
        return o.toString()
    }

    @JavascriptInterface
    fun deviceLabel(): String = "安卓 3.1.0"

    @JavascriptInterface
    fun hwId(): String {
        val androidId = try {
            Settings.Secure.getString(appContext.contentResolver, Settings.Secure.ANDROID_ID) ?: ""
        } catch (e: Exception) {
            ""
        }
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(("poke-ex-hw-v1:$androidId").toByteArray(Charsets.UTF_8))
        return SaveStore.bytesToHex(digest).substring(0, 32)
    }

    @JavascriptInterface
    fun unsupported(name: String) {
        // 原壳：未实现的桥方法统一走这里（空实现）
    }

    @JavascriptInterface
    fun lifecycleDone(id: String) {
        // 原壳：空实现
    }

    // ---------- §2 存档 ----------

    @JavascriptInterface
    fun saveCheck(data: String): String = saves.saveCheck(data)

    @JavascriptInterface
    fun writeSave(data: String): String = saves.writeSave(data)

    @JavascriptInterface
    fun loadSave(): String = saves.loadSave()

    @JavascriptInterface
    fun newGame(): String = saves.newGame()

    @JavascriptInterface
    fun saveIntegrity(): String = saves.saveIntegrity()

    @JavascriptInterface
    fun forceWrite(data: String): String = saves.forceWrite(data)

    @JavascriptInterface
    fun restoreSnapshot(data: String): String = saves.restoreSnapshot(data)

    // ---------- §3 账号 API ----------

    @JavascriptInterface
    fun apiRequest(id: String, method: String, path: String, headersJson: String, bodyJson: String) {
        api.apiRequest(id, method, path, headersJson, bodyJson)
    }

    @JavascriptInterface
    fun apiHasToken(): String = api.apiHasToken()

    @JavascriptInterface
    fun apiLogout() = api.apiLogout()

    @JavascriptInterface
    fun prefGet(key: String): String = api.prefGet(key)

    @JavascriptInterface
    fun prefSet(key: String, value: String): String = api.prefSet(key, value)

    // ---------- §4 文件下载 ----------

    @JavascriptInterface
    fun beginFile(name: String, mime: String): String = files.beginFile(name, mime)

    @JavascriptInterface
    fun appendFile(id: String, base64: String) = files.appendFile(id, base64)

    @JavascriptInterface
    fun endFile(id: String) = files.endFile(id)

    @JavascriptInterface
    fun abortFile(id: String) = files.abortFile(id)

    // ---------- §5 热更新 ----------

    @JavascriptInterface
    fun bundleInfo(): String = bundles.bundleInfo()

    @JavascriptInterface
    fun bundleCheck() = bundles.bundleCheck()

    @JavascriptInterface
    fun bundleOk() = bundles.bundleOk()

    @JavascriptInterface
    fun bundleApply(): String = bundles.bundleApply()

    @JavascriptInterface
    fun checkUpdate() = bundles.checkUpdate()

    @JavascriptInterface
    fun restoreBuiltin() = bundles.restoreBuiltin()

    // ---------- §7.1 对战 WS ----------

    @JavascriptInterface
    fun netOpen(href: String, headersJson: String): String = ws.open(0, href, headersJson)

    @JavascriptInterface
    fun netOpenSlot(slot: Int, href: String, headersJson: String): String {
        if (slot != 0 && slot != 1) return "槽位不对"
        return ws.open(slot, href, headersJson)
    }

    @JavascriptInterface
    fun netSend(text: String) = ws.send(0, text)

    @JavascriptInterface
    fun netSendSlot(connId: Int, text: String) {
        // 原壳按 connId 找槽位；我们的 connId：<1048577 属槽位 0，其余属槽位 1
        ws.send(if (connId < 1048577) 0 else 1, text)
    }

    @JavascriptInterface
    fun netClose() = ws.closeSlot(0)

    @JavascriptInterface
    fun netCloseSlot(connId: Int) {
        ws.closeSlot(if (connId < 1048577) 0 else 1)
    }

    // ---------- §7.2 局域网 ----------

    @JavascriptInterface
    fun lanHost(): String = lan.lanHost()

    @JavascriptInterface
    fun lanJoin(ip: String) = lan.lanJoin(ip)

    @JavascriptInterface
    fun lanSend(text: String) = lan.lanSend(text)

    @JavascriptInterface
    fun lanClose() = lan.lanClose()

    // ---------- §10 杂项 ----------

    @JavascriptInterface
    fun copyText(text: String) {
        activity.runOnUiThread {
            val cm = appContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            cm.setPrimaryClip(ClipData.newPlainText("text", text))
        }
    }

    @JavascriptInterface
    fun showMenu() {
        activity.runOnUiThread { ui.onShowMenu() }
    }

    @JavascriptInterface
    fun importSave(): String {
        activity.runOnUiThread { ui.onImportSave() }
        return ""
    }

    @JavascriptInterface
    fun openQQGroup(key: String) {
        if (key.isEmpty() || !key.all { it.isDigit() }) return
        activity.runOnUiThread {
            try {
                val intent = Intent(
                    Intent.ACTION_VIEW,
                    Uri.parse("https://qm.qq.com/cgi-bin/qm/qr?k=$key&jump_from=webapi")
                )
                activity.startActivity(intent)
            } catch (e: Exception) { /* 打不开就算了 */ }
        }
    }

    @JavascriptInterface
    fun openUpdate(href: String) {
        if (!href.startsWith("https://")) return
        activity.runOnUiThread {
            try {
                activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(href)))
            } catch (e: Exception) { /* 打不开就算了 */ }
        }
    }

    @JavascriptInterface
    fun logError(text: String) {
        try {
            val dir = File(appContext.filesDir, "crash").apply { mkdirs() }
            val stamp = java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss", java.util.Locale.US)
                .format(java.util.Date())
            File(dir, "crash-log.txt").appendText(
                "[$stamp] ${text.take(2000)}\n", Charsets.UTF_8
            )
        } catch (e: Exception) { /* 日志写不了不阻塞游戏 */ }
    }

    @JavascriptInterface
    fun breadcrumb(text: String) {
        appContext.getSharedPreferences("crash-log", Context.MODE_PRIVATE)
            .edit().putString("crumb", text.take(80)).apply()
    }

    @JavascriptInterface
    fun crashLog(): String {
        return try {
            val f = File(appContext.filesDir, "crash-log.txt")
            if (f.isFile) f.readText(Charsets.UTF_8) else ""
        } catch (e: Exception) {
            ""
        }
    }

    @JavascriptInterface
    fun crashReport(): String {
        return try {
            val f = File(appContext.filesDir, "crash-pending.txt")
            if (!f.isFile) ""
            else {
                val text = f.readText(Charsets.UTF_8)
                f.delete()
                text
            }
        } catch (e: Exception) {
            ""
        }
    }
}
