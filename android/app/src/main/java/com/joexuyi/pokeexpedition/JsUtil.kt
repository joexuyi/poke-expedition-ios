package com.joexuyi.pokeexpedition

import android.webkit.WebView
import org.json.JSONObject

/**
 * 原生 → JS 回调的统一出口：拼 evaluateJavascript 调用串。
 * 字符串引用规则照安卓原壳 m/h.java e()：JSONObject.quote 式引用 + U+2028/U+2029 转义。
 */
class JsEval(private val webView: WebView) {

    fun quote(s: String): String {
        var q = JSONObject.quote(s)
        q = q.replace(" ", "\\u2028").replace(" ", "\\u2029")
        return q
    }

    fun eval(script: String) {
        webView.post { webView.evaluateJavascript(script, null) }
    }

    /** window.__pokeApi(id, status, headersJson, bodyText) */
    fun pokeApi(id: String, status: Int, headersJson: String, body: String) {
        eval("window.__pokeApi && window.__pokeApi(${quote(id)}, $status, ${quote(headersJson)}, ${quote(body)})")
    }

    /** window.__pokeNet(type, data, connId) */
    fun pokeNet(type: String, data: String, connId: Int) {
        eval("window.__pokeNet && window.__pokeNet(${quote(type)}, ${quote(data)}, $connId)")
    }

    /** window.__lanNative(type, data) */
    fun lanNative(type: String, data: String) {
        eval("window.__lanNative && window.__lanNative(${quote(type)}, ${quote(data)})")
    }

    /** window.__pokeUpdate(type, dataJson) —— dataJson 是 JSON 字符串参数 */
    fun pokeUpdate(type: String, dataJson: String) {
        eval("window.__pokeUpdate && window.__pokeUpdate(${quote(type)}, ${quote(dataJson)})")
    }

    fun appPause(paused: Boolean) {
        eval("window.__pokeAppPause && window.__pokeAppPause($paused)")
    }

    fun lifecyclePause() {
        eval("window.__pokeLifecycle && window.__pokeLifecycle('pause')")
    }

    fun lowMemory(level: Int) {
        eval("window.__pokeLowMemory && window.__pokeLowMemory($level)")
    }

    fun shellFlush() {
        eval("window.__pokeShell && window.__pokeShell.flush && window.__pokeShell.flush()")
    }
}
