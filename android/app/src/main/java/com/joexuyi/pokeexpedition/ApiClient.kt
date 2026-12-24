package com.joexuyi.pokeexpedition

import android.content.Context
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors
import java.util.zip.GZIPInputStream

/**
 * 账号 API（契约 §3）：apiRequest 家族。
 * 基址写死家里私服（ServerConfig.BASE）；路径/请求头校验、令牌摘存、
 * 不许重定向、4 MiB 上限等规则逐条照原壳 m/h.java + m/e.java。
 */
class ApiClient(private val context: Context, private val js: JsEval) {

    companion object {
        private val PATH_PREFIXES = listOf(
            "/api/account/v1/", "/api/cloud/v1/", "/api/account/v2/", "/api/cloud/v2/", "/api/battle/v1/"
        )
        private val PATH_CHARS = Regex("^[A-Za-z0-9/_.~?=&%-]+$")
        private val ADMIN_PATH = Regex("^/api/account/v2/admin(/|\\?|$)")
        private val TOKEN_PATH = Regex("^/api/account/v[12]/(login|register|reset)$")
        private val TOKEN_SHAPE = Regex("^[A-Za-z0-9._~+/=-]{16,512}$")
        private val ALLOWED_REQ_HEADERS = setOf("if-match", "if-none-match", "x-play-id")
        private const val MAX_BODY = 4 * 1024 * 1024
    }

    private val executor = Executors.newCachedThreadPool { r ->
        Thread(r, "poke-api").apply { isDaemon = true }
    }

    private val tokenPrefs get() = context.getSharedPreferences("account_session", Context.MODE_PRIVATE)

    fun storedToken(): String? = tokenPrefs.getString("token", null)?.takeIf { it.isNotEmpty() }

    fun apiHasToken(): String = if (storedToken() != null) "true" else "false"

    fun apiLogout() {
        tokenPrefs.edit().remove("token").commit()
    }

    fun apiRequest(id: String, method: String, path: String, headersJson: String, bodyJson: String) {
        if (method !in setOf("GET", "POST", "PUT", "DELETE")) {
            js.pokeApi(id, 0, "{}", "不支持的请求方法：$method")
            return
        }
        if (!pathAllowed(path)) {
            js.pokeApi(id, 0, "{}", "不允许的接口路径")
            return
        }
        val bodyBytes = if (bodyJson.isEmpty()) null else bodyJson.toByteArray(Charsets.UTF_8)
        if (bodyBytes != null && bodyBytes.size > MAX_BODY) {
            js.pokeApi(id, 0, "{}", "请求内容太大")
            return
        }
        val reqHeaders = parseAllowedHeaders(headersJson)
        val tokenUsed = storedToken()
        executor.execute {
            doRequest(id, method, path, reqHeaders, bodyBytes, tokenUsed)
        }
    }

    private fun pathAllowed(path: String): Boolean {
        if (path.length > 512) return false
        if (PATH_PREFIXES.none { path.startsWith(it) }) return false
        if (!PATH_CHARS.matches(path)) return false
        val lower = path.lowercase()
        if (path.contains("..") || path.contains("//")) return false
        if (lower.contains("%2e") || lower.contains("%2f") || lower.contains("%5c") || lower.contains("%00")) return false
        if (ADMIN_PATH.containsMatchIn(path)) return false
        return true
    }

    private fun parseAllowedHeaders(headersJson: String): List<Pair<String, String>> {
        val out = ArrayList<Pair<String, String>>()
        try {
            val obj = JSONObject(if (headersJson.isEmpty()) "{}" else headersJson)
            val keys = obj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                val v = obj.optString(k, "")
                if (k.lowercase() in ALLOWED_REQ_HEADERS && v.length in 1..200 &&
                    v.all { it.code in 0x20..0x7E }
                ) {
                    out.add(k to v)
                }
            }
        } catch (e: Exception) {
            // 头不合法就当没有
        }
        return out
    }

    private fun doRequest(
        id: String, method: String, path: String,
        reqHeaders: List<Pair<String, String>>, bodyBytes: ByteArray?, tokenUsed: String?
    ) {
        var conn: HttpURLConnection? = null
        try {
            conn = (URL(ServerConfig.BASE + path).openConnection() as HttpURLConnection).apply {
                requestMethod = method
                connectTimeout = 30_000
                readTimeout = 30_000
                instanceFollowRedirects = false
                setRequestProperty("Accept", "application/json")
                setRequestProperty("Accept-Encoding", "gzip")
                setRequestProperty("Content-Type", "application/json")
                if (tokenUsed != null) setRequestProperty("Authorization", "Bearer $tokenUsed")
                for ((k, v) in reqHeaders) setRequestProperty(k, v)
                if (bodyBytes != null) {
                    doOutput = true
                    outputStream.use { it.write(bodyBytes) }
                }
            }
            val status = conn.responseCode
            if (status in 300..399) {
                js.pokeApi(id, 0, "{}", "服务器要求跳转（$status），已拒绝")
                return
            }
            val respHeaders = JSONObject()
            conn.getHeaderField("ETag")?.let { respHeaders.put("ETag", it) }
            conn.getHeaderField("Retry-After")?.let { respHeaders.put("Retry-After", it) }
            val stream = if (status >= 400) conn.errorStream else conn.inputStream
            var raw = if (stream != null) readLimited(stream) else ByteArray(0)
            // gzip 最多解 2 层（我们声明了 gzip，HttpURLConnection 不会自动解压手动设置的编码）
            var layers = 0
            while (layers < 2 && raw.size >= 2 && raw[0] == 0x1f.toByte() && raw[1] == 0x8b.toByte()) {
                raw = GZIPInputStream(raw.inputStream()).use { readLimited(it) }
                layers++
            }
            var bodyText = String(raw, Charsets.UTF_8)
            if (status == 401 && tokenUsed != null && storedToken() == tokenUsed) {
                apiLogout()
            }
            // 登录类响应：摘走 token 存本地，回给 JS 的正文删掉该字段
            if (method == "POST" && TOKEN_PATH.containsMatchIn(path)) {
                bodyText = extractToken(bodyText)
            }
            js.pokeApi(id, status, respHeaders.toString(), bodyText)
        } catch (e: Exception) {
            js.pokeApi(id, 0, "{}", e.message ?: "网络错误")
        } finally {
            conn?.disconnect()
        }
    }

    private fun readLimited(stream: java.io.InputStream): ByteArray {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(32 * 1024)
        var total = 0
        stream.use {
            while (true) {
                val n = it.read(buf)
                if (n < 0) break
                total += n
                if (total > MAX_BODY) break
                out.write(buf, 0, n)
            }
        }
        return out.toByteArray()
    }

    private fun extractToken(bodyText: String): String {
        return try {
            val obj = JSONObject(bodyText)
            val token = obj.optString("token", "")
            if (token.isNotEmpty() && TOKEN_SHAPE.matches(token)) {
                tokenPrefs.edit().putString("token", token).commit()
                obj.remove("token")
                obj.toString()
            } else {
                bodyText
            }
        } catch (e: Exception) {
            bodyText
        }
    }

    // ---------- prefGet / prefSet（account_prefs，契约 §3） ----------

    fun prefGet(key: String): String {
        return context.getSharedPreferences("account_prefs", Context.MODE_PRIVATE)
            .getString(key, "") ?: ""
    }

    fun prefSet(key: String, value: String): String {
        if (!key.startsWith("account.") || key.length !in 9..128 ||
            key.any { it.code <= 0x20 || it.code == 0x7F }
        ) {
            return "键名必须以 account. 开头"
        }
        if (value.toByteArray(Charsets.UTF_8).size > 4096) return "值太长（最多 4096 字节）"
        val prefs = context.getSharedPreferences("account_prefs", Context.MODE_PRIVATE)
        if (value.isNotEmpty() && !prefs.contains(key) && prefs.all.size >= 256) {
            return "键太多（最多 256 个）"
        }
        val editor = prefs.edit()
        if (value.isEmpty()) editor.remove(key) else editor.putString(key, value)
        return if (editor.commit()) "ok" else "写入失败"
    }
}
