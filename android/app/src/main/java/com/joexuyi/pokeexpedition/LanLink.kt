package com.joexuyi.pokeexpedition

import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import kotlin.concurrent.thread

/**
 * 局域网直连对战（契约 §7.2）：裸 TCP、固定端口 47615、换行分帧、UTF-8。
 * 房主 accept 一个连接后关监听（side=0）；加入方 connect 超时 5 s（side=1）。
 * 事件经 window.__lanNative(type, data)：open 的 data 为 "0"/"1"。
 * lanClose 以代际号作废旧回调。
 */
class LanLink(private val js: JsEval) {

    companion object {
        const val PORT = 47615
    }

    @Volatile private var generation = 0
    @Volatile private var serverSocket: ServerSocket? = null
    @Volatile private var socket: Socket? = null
    @Volatile private var writer: OutputStreamWriter? = null
    private val writeLock = Any()

    private fun localIp(): String? {
        try {
            val ifaces = NetworkInterface.getNetworkInterfaces()
            while (ifaces.hasMoreElements()) {
                val ni = ifaces.nextElement()
                if (!ni.isUp || ni.isLoopback || ni.isVirtual) continue
                val addrs = ni.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && addr.isSiteLocalAddress) return addr.hostAddress
                }
            }
        } catch (e: Exception) { /* 取不到地址返回空 */ }
        return null
    }

    /** 同步返回 {"ip":..., "port":47615}；取不到地址时 ip 为 ""。 */
    fun lanHost(): String {
        val gen = ++generation
        closeInternal()
        val ip = localIp() ?: ""
        thread(name = "poke-lan-host", isDaemon = true) {
            try {
                val server = ServerSocket()
                server.reuseAddress = true
                server.bind(InetSocketAddress(PORT))
                serverSocket = server
                val accepted = server.accept()
                try { server.close() } catch (e: Exception) { /* 已关 */ }
                if (gen != generation) {
                    try { accepted.close() } catch (e: Exception) { /* 旧代际 */ }
                    return@thread
                }
                attach(accepted, gen, side = 0)
            } catch (e: Exception) {
                if (gen == generation) js.lanNative("error", e.message ?: "监听失败")
            }
        }
        val obj = JSONObject()
        obj.put("ip", ip)
        obj.put("port", PORT)
        return obj.toString()
    }

    fun lanJoin(ip: String) {
        val gen = ++generation
        closeInternal()
        thread(name = "poke-lan-join", isDaemon = true) {
            try {
                val s = Socket()
                s.connect(InetSocketAddress(ip, PORT), 5000)
                if (gen != generation) {
                    try { s.close() } catch (e: Exception) { /* 旧代际 */ }
                    return@thread
                }
                attach(s, gen, side = 1)
            } catch (e: Exception) {
                if (gen == generation) js.lanNative("error", e.message ?: "连接失败")
            }
        }
    }

    private fun attach(s: Socket, gen: Int, side: Int) {
        socket = s
        s.tcpNoDelay = true
        writer = OutputStreamWriter(s.getOutputStream(), Charsets.UTF_8)
        js.lanNative("open", side.toString())
        thread(name = "poke-lan-read", isDaemon = true) {
            try {
                val reader = BufferedReader(InputStreamReader(s.getInputStream(), Charsets.UTF_8))
                while (gen == generation) {
                    val line = reader.readLine() ?: break
                    if (gen == generation) js.lanNative("msg", line)
                }
            } catch (e: Exception) {
                // 读异常按 close 处理（下方统一发 close）
            } finally {
                if (gen == generation) js.lanNative("close", "")
            }
        }
    }

    fun lanSend(text: String) {
        val w = writer ?: return
        synchronized(writeLock) {
            try {
                w.write(text.replace('\n', ' ') + "\n")
                w.flush()
            } catch (e: Exception) { /* 发送失败由读线程的 close 收尾 */ }
        }
    }

    fun lanClose() {
        generation++
        closeInternal()
    }

    private fun closeInternal() {
        try { serverSocket?.close() } catch (e: Exception) { /* 忽略 */ }
        try { socket?.close() } catch (e: Exception) { /* 忽略 */ }
        serverSocket = null
        socket = null
        writer = null
    }
}
