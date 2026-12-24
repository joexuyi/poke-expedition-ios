package com.joexuyi.pokeexpedition

import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Toast
import androidx.core.view.WindowCompat
import androidx.webkit.WebViewAssetLoader
import androidx.webkit.WebViewClientCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONObject
import java.io.FileInputStream

/**
 * 主界面：全屏横屏 WebView 壳。
 * - 资源经 WebViewAssetLoader 以 https://appassets.androidplatform.net/ 提供，
 *   两级查找：热更新生效目录 -> 内置 assets/www（契约 §0/§6）。
 * - 实体按键经 PadInput + pad_shim.js 垫片喂给游戏的 Gamepad 轮询层。
 * - 软键盘弹出时把窗口内边距推给页面（__pokeNativeInsets / __applyNativeInsets）。
 */
class MainActivity : Activity(), Bridge.UiCallbacks {

    companion object {
        private const val GAME_URL = "https://appassets.androidplatform.net/index.html"
        private const val REQ_IMPORT = 2
    }

    private lateinit var webView: WebView
    private lateinit var js: JsEval
    private lateinit var saves: SaveStore
    private lateinit var pad: PadInput
    private var padShimJs: String = ""

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        enterImmersive()

        webView = WebView(this)
        setContentView(webView)
        js = JsEval(webView)
        saves = SaveStore(this)
        val api = ApiClient(this, js)
        val files = FileDownloads(this)
        val bundles = BundleUpdater(this, js)
        val ws = WsClient(js) { api.storedToken() }
        val lan = LanLink(js)
        pad = PadInput(js)
        padShimJs = assets.open("pad_shim.js").bufferedReader(Charsets.UTF_8).readText()

        val assetLoader = WebViewAssetLoader.Builder()
            .setDomain("appassets.androidplatform.net")
            .addPathHandler("/", object : WebViewAssetLoader.PathHandler {
                override fun handle(path: String): WebResourceResponse? = serve(path, bundles)
            })
            .build()

        webView.webViewClient = object : WebViewClientCompat() {
            override fun shouldInterceptRequest(
                view: WebView, request: WebResourceRequest
            ): WebResourceResponse? {
                return assetLoader.shouldInterceptRequest(request.url)
            }

            override fun onPageStarted(view: WebView, url: String?, favicon: android.graphics.Bitmap?) {
                super.onPageStarted(view, url, favicon)
                // document-start 不可用时的兜底注入（垫片自带防重复）
                view.evaluateJavascript(padShimJs, null)
                if (saves.rolledBackNotice) {
                    view.evaluateJavascript(
                        "window.__pokeSaveNotice = " +
                            JsEval.quote("存档校验未通过，已恢复到最近一次校验通过的进度"),
                        null
                    )
                }
            }
        }

        with(webView.settings) {
            javaScriptEnabled = true
            domStorageEnabled = true
            databaseEnabled = true
            mediaPlaybackRequiresUserGesture = false
            allowFileAccess = false
            allowContentAccess = false
            setSupportZoom(false)
            builtInZoomControls = false
            useWideViewPort = true
            loadWithOverviewMode = false
            textZoom = 100
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            cacheMode = WebSettings.LOAD_NO_CACHE
            setSupportMultipleWindows(false)
            javaScriptCanOpenWindowsAutomatically = false
        }
        if (WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
            WebViewCompat.addDocumentStartJavaScript(webView, padShimJs, setOf("*"))
        }
        webView.addJavascriptInterface(
            Bridge(this, js, saves, api, files, bundles, ws, lan, this), "PokeShell"
        )

        // 窗口内边距 -> 页面（软键盘/刘海）
        webView.setOnApplyWindowInsetsListener { _, insets ->
            pushInsets(insets)
            insets
        }
        webView.loadUrl(GAME_URL)
    }

    private fun serve(path: String, bundles: BundleUpdater): WebResourceResponse? {
        val rel = path.trimStart('/')
        if (rel.isEmpty() || rel.contains("..")) return null
        val mime = mimeFor(rel)
        val hot = bundles.resolveHotFile(rel)
        if (hot != null) {
            return WebResourceResponse(mime, encodingFor(mime), FileInputStream(hot)).apply {
                responseHeaders = mapOf("Cache-Control" to "no-store")
            }
        }
        return try {
            val stream = assets.open("www/$rel")
            WebResourceResponse(mime, encodingFor(mime), stream).apply {
                responseHeaders = mapOf("Cache-Control" to "no-store")
            }
        } catch (e: Exception) {
            null
        }
    }

    private fun mimeFor(path: String): String = when (path.substringAfterLast('.', "").lowercase()) {
        "html", "htm" -> "text/html"
        "js", "mjs" -> "text/javascript"
        "css" -> "text/css"
        "json", "map" -> "application/json"
        "png" -> "image/png"
        "jpg", "jpeg" -> "image/jpeg"
        "gif" -> "image/gif"
        "webp" -> "image/webp"
        "svg" -> "image/svg+xml"
        "ico" -> "image/x-icon"
        "mp3" -> "audio/mpeg"
        "wav" -> "audio/wav"
        "ogg" -> "audio/ogg"
        "m4a" -> "audio/mp4"
        "mp4" -> "video/mp4"
        "webm" -> "video/webm"
        "woff" -> "font/woff"
        "woff2" -> "font/woff2"
        "ttf" -> "font/ttf"
        "otf" -> "font/otf"
        "wasm" -> "application/wasm"
        "txt" -> "text/plain"
        "xml" -> "text/xml"
        else -> "application/octet-stream"
    }

    private fun encodingFor(mime: String): String? =
        if (mime.startsWith("text/") || mime == "application/json") "utf-8" else null

    private fun pushInsets(insets: WindowInsets) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.ime())
        val obj = JSONObject()
        obj.put("top", pxToDp(bars.top))
        obj.put("right", pxToDp(bars.right))
        obj.put("bottom", pxToDp(bars.bottom))
        obj.put("left", pxToDp(bars.left))
        val script = "window.__pokeNativeInsets = ${obj}; " +
            "if (window.__applyNativeInsets) window.__applyNativeInsets();"
        webView.post { webView.evaluateJavascript(script, null) }
    }

    private fun pxToDp(px: Int): Int =
        (px / resources.displayMetrics.density).toInt()

    private fun enterImmersive() {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.insetsController?.let {
                it.hide(WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars())
                it.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or
                    View.SYSTEM_UI_FLAG_FULLSCREEN or
                    View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                    View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN or
                    View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
                    View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                )
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) enterImmersive()
    }

    // ---------- 实体按键 ----------

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (event.keyCode == KeyEvent.KEYCODE_BACK) {
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) onBackKey()
            return true
        }
        // 掌机按键来源标记不一：只要是手柄键码就走垫片（软键盘不产生这些键码）
        if (::pad.isInitialized && pad.isGamepadKey(event.keyCode)) {
            if (pad.onKey(event.keyCode, event.action)) return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        if (::pad.isInitialized && pad.onMotion(event)) return true
        return super.dispatchGenericMotionEvent(event)
    }

    /** 返回键流程（原壳）：先问页面 __pokeShell.back()，未处理才弹壳菜单。 */
    private fun onBackKey() {
        webView.evaluateJavascript("window.__pokeShell && window.__pokeShell.back()") { result ->
            if (result != "true") {
                runOnUiThread { onShowMenu() }
            }
        }
    }

    override fun onBackPressed() {
        // 已由 dispatchKeyEvent 接管
    }

    // ---------- Bridge.UiCallbacks ----------

    override fun onShowMenu() {
        AlertDialog.Builder(this)
            .setTitle("宝可梦远征 · 家服")
            .setItems(arrayOf("继续游戏", "退出游戏")) { _, which ->
                if (which == 1) finish()
            }
            .setNegativeButton("取消", null)
            .show()
    }

    override fun onImportSave() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
        }
        startActivityForResult(intent, REQ_IMPORT)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_IMPORT || resultCode != RESULT_OK) return
        val uri: Uri = data?.data ?: return
        Thread {
            val bytes = try {
                contentResolver.openInputStream(uri)?.use { input ->
                    val out = java.io.ByteArrayOutputStream()
                    val buf = ByteArray(64 * 1024)
                    var total = 0
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > 8 * 1024 * 1024) {
                            runOnUiThread {
                                Toast.makeText(
                                    this, "这个文件太大（超过 8 MB），不是宝可梦远征的存档文件",
                                    Toast.LENGTH_LONG
                                ).show()
                            }
                            return@Thread
                        }
                        out.write(buf, 0, n)
                    }
                    out.toByteArray()
                }
            } catch (e: Exception) {
                null
            } ?: return@Thread
            val text = String(bytes, Charsets.UTF_8)
            handleImportedSave(text)
        }.start()
    }

    /** 导入存档分流（契约 §2.5）：先 classify，再按可信度确认/拒绝。 */
    private fun handleImportedSave(text: String) {
        when (val verdict = saves.classifyImport(text)) {
            is SaveStore.ImportVerdict.Bad -> runOnUiThread {
                AlertDialog.Builder(this)
                    .setTitle(verdict.title)
                    .setMessage(verdict.message)
                    .setPositiveButton("知道了", null)
                    .show()
            }
            SaveStore.ImportVerdict.NotASave -> runOnUiThread {
                Toast.makeText(this, "这不是有效的宝可梦远征存档文件", Toast.LENGTH_LONG).show()
            }
            is SaveStore.ImportVerdict.Ok -> runOnUiThread {
                val summary = saves.importSummary(verdict.snapshot)
                AlertDialog.Builder(this)
                    .setTitle("恢复这个存档？")
                    .setMessage(summary)
                    .setPositiveButton("恢复") { _, _ ->
                        if (saves.applyImport(verdict)) {
                            Toast.makeText(this, "存档已恢复", Toast.LENGTH_SHORT).show()
                            webView.loadUrl(GAME_URL)
                        } else {
                            Toast.makeText(this, "存档恢复失败", Toast.LENGTH_LONG).show()
                        }
                    }
                    .setNegativeButton("取消", null)
                    .show()
            }
        }
    }

    // ---------- 生命周期（契约 §8） ----------

    override fun onPause() {
        super.onPause()
        if (::js.isInitialized) {
            js.lifecyclePause()
            js.appPause(true)
        }
    }

    override fun onResume() {
        super.onResume()
        if (::js.isInitialized) js.appPause(false)
        enterImmersive()
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (::js.isInitialized) js.lowMemory(level)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
    }

    override fun onDestroy() {
        if (::webView.isInitialized) webView.destroy()
        super.onDestroy()
    }
}
