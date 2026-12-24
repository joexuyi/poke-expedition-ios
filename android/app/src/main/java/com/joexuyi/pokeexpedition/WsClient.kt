package com.joexuyi.pokeexpedition

import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * 原生托管 WebSocket（契约 §7.1，手写 RFC6455 客户端 m/Z.java 的复刻）。
 *
 * 与原壳的差别（私服版硬要求）：地址白名单只认家里私服。
 * - 直连 ws://192.168.3.123:8000/api/battle/v1/ws 放行；
 * - 官方形状的 wss://poke-ex.lozumi.com/api/battle/v1/ws（游戏 www 热更新回官方版后
 *   REMOTE_WS / wsUrl() 会拼这个地址）只做**改写**：换成私服地址、保留查询串，绝不真连官方；
 * - 其余一律返回「不允许的地址」。
 *
 * 协议参数与原壳一致：握手只放行 X-Play-Id 头 + 有令牌时 Authorization；
 * 每 15 s 发 ping、45 s 无入站数据判死、连接超时 15 s；客户端发送单条上限 64 KiB
 * （超限关连接 1009）；服务器消息重组上限 1 MiB；服务器帧必须未掩码。
 * connId 计数：槽位 0 从 1 起，槽位 1 从 1048577 起（原壳规则）。
 */
class WsClient(private val js: JsEval, private val tokenProvider: () -> String?) {

    companion object {
        private const val MAX_SEND = 65536
        private const val MAX_MESSAGE = 1024 * 1024
        private const val CONNECT_TIMEOUT_MS = 15000
        private const val DEAD_MS = 45000L
        private const val PING_MS = 15000L
    }

    private class Conn(val slot: Int, val connId: Int) {
        @Volatile var socket: Socket? = null
        @Volatile var out: OutputStream? = null
        @Volatile var open = false
        @Volatile var closed = false
        @Volatile var lastInbound = System.currentTimeMillis()
        var stream: java.io.InputStream? = null
        @Volatile var errorSent = false
        val writeLock = Any()
        var scheduler: ScheduledExecutorService? = null
    }

    private val conns = arrayOfNulls<Conn>(2)
    private var counter0 = 0
    private var counter1 = 1048576

    /** 返回 "ok"（槽位 0）/ "ok:<connId>"（netOpenSlot）/ 错误串。 */
    fun open(slot: Int, href: String, headersJson: String): String {
        val target = resolveTarget(href) ?: return "不允许的地址"
        closeSlot(slot, silent = true)
        val connId = if (slot == 0) ++counter0 else ++counter1
        val conn = Conn(slot, connId)
        conns[slot] = conn
        // 握手在桥线程同步完成（原壳 netOpen 同步返回 ok/错误串）
        val error = try {
            handshake(conn, target, headersJson)
        } catch (e: Exception) {
            e.message ?: "连不上对战服务器"
        }
        if (error != null) {
            conn.closed = true
            // 握手失败：close 事件带 status（若有）
            val data = JSONObject()
            data.put("code", 1006)
            data.put("reason", error)
            handshakeStatus?.let { data.put("status", it) }
            js.pokeNet("close", data.toString(), connId)
            return error
        }
        conn.open = true
        js.pokeNet("open", "", connId)
        startReader(conn)
        startHeartbeat(conn)
        return if (slot == 0) "ok" else "ok:$connId"
    }

    @Volatile private var handshakeStatus: Int? = null

    /**
     * 白名单 + 改写：返回实际要连的 URI（永远是私服），不允许返回 null。
     */
    private fun resolveTarget(href: String): URI? {
        if (href.length > 512 || href.any { it.code < 0x20 || it.code > 0x7E }) return null
        val uri = try { URI(href) } catch (e: Exception) { return null }
        val path = uri.path ?: return null
        // (a) 私服直连
        if (uri.scheme == "ws" && uri.host == ServerConfig.HOST &&
            (uri.port == ServerConfig.PORT || uri.port == -1 && ServerConfig.PORT == 80) &&
            path == ServerConfig.WS_PATH
        ) {
            return URI("ws", null, ServerConfig.HOST, ServerConfig.PORT, ServerConfig.WS_PATH, uri.query, null)
        }
        // (b) 官方形状 -> 改写到私服（保留查询串）
        if (uri.scheme == "wss" && uri.host != null &&
            (uri.host == "poke-ex.lozumi.com" || uri.host.endsWith(".poke-ex.lozumi.com")) &&
            (path == ServerConfig.WS_PATH || path.endsWith(ServerConfig.WS_PATH))
        ) {
            return URI("ws", null, ServerConfig.HOST, ServerConfig.PORT, ServerConfig.WS_PATH, uri.query, null)
        }
        return null
    }

    private fun handshake(conn: Conn, uri: URI, headersJson: String): String? {
        handshakeStatus = null
        val socket = Socket()
        conn.socket = socket
        socket.connect(InetSocketAddress(ServerConfig.HOST, ServerConfig.PORT), CONNECT_TIMEOUT_MS)
        socket.tcpNoDelay = true
        val out = socket.getOutputStream()
        conn.out = out
        val input = BufferedInputStream(socket.getInputStream())

        val keyBytes = ByteArray(16).also { SecureRandom().nextBytes(it) }
        val key = Base64.getEncoder().encodeToString(keyBytes)
        val pathWithQuery = buildString {
            append(uri.path)
            if (!uri.query.isNullOrEmpty()) append('?').append(uri.query)
        }
        val sb = StringBuilder()
        sb.append("GET $pathWithQuery HTTP/1.1\r\n")
        sb.append("Host: ${ServerConfig.HOST}:${ServerConfig.PORT}\r\n")
        sb.append("Upgrade: websocket\r\n")
        sb.append("Connection: Upgrade\r\n")
        sb.append("Sec-WebSocket-Key: $key\r\n")
        sb.append("Sec-WebSocket-Version: 13\r\n")
        sb.append("User-Agent: PokeExpedition/3.1.0 (Android)\r\n")
        // headersJson 只放行 X-Play-Id
        try {
            val obj = JSONObject(if (headersJson.isEmpty()) "{}" else headersJson)
            val v = obj.optString("X-Play-Id", "")
            if (v.length in 1..200 && v.all { it.code in 0x20..0x7E }) {
                sb.append("X-Play-Id: $v\r\n")
            }
        } catch (e: Exception) { /* 头不合法就当没有 */ }
        tokenProvider()?.let { sb.append("Authorization: Bearer $it\r\n") }
        sb.append("\r\n")
        out.write(sb.toString().toByteArray(Charsets.US_ASCII))
        out.flush()

        // 读响应头（限 16 KiB）
        val headerBuf = ByteArrayOutputStream()
        var matched = 0
        val endSeq = byteArrayOf(13, 10, 13, 10)
        socket.soTimeout = CONNECT_TIMEOUT_MS
        while (headerBuf.size() < 16 * 1024) {
            val b = input.read()
            if (b < 0) return "服务器断开"
            headerBuf.write(b)
            matched = if (b.toByte() == endSeq[matched]) matched + 1 else if (b.toByte() == endSeq[0]) 1 else 0
            if (matched == 4) break
        }
        val head = headerBuf.toString(Charsets.ISO_8859_1)
        val statusLine = head.lineSequence().firstOrNull() ?: return "服务器无响应"
        val status = Regex("HTTP/1\\.1 (\\d{3})").find(statusLine)?.groupValues?.get(1)?.toIntOrNull()
            ?: return "服务器响应异常"
        if (status != 101) {
            handshakeStatus = status
            return "服务器拒绝了连接（$status）"
        }
        val headers = HashMap<String, String>()
        head.lineSequence().drop(1).forEach { line ->
            val i = line.indexOf(':')
            if (i > 0) headers[line.substring(0, i).trim().lowercase()] = line.substring(i + 1).trim()
        }
        if (headers["upgrade"]?.lowercase() != "websocket") return "服务器拒绝了连接（$status）"
        val expectedAccept = Base64.getEncoder().encodeToString(
            MessageDigest.getInstance("SHA-1")
                .digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray(Charsets.US_ASCII))
        )
        if (headers["sec-websocket-accept"] != expectedAccept) return "Sec-WebSocket-Accept 不对"
        conn.stream = input
        return null
    }

    private fun startReader(conn: Conn) {
        val input = conn.stream
        conn.stream = null
        thread(name = "poke-ws-read", isDaemon = true) {
            var closeCode = 1006
            var closeReason = ""
            try {
                val fragments = ByteArrayOutputStream()
                var fragmentOpcode = -1
                while (!conn.closed) {
                    val frame = readFrame(input ?: break) ?: break
                    conn.lastInbound = System.currentTimeMillis()
                    when (frame.opcode) {
                        8 -> { // close
                            closeCode = frame.closeCode ?: 1000
                            closeReason = frame.closeReason ?: ""
                            sendFrame(conn, 8, frame.payload)
                            break
                        }
                        9 -> sendFrame(conn, 10, frame.payload) // ping -> pong
                        10 -> { /* pong */ }
                        0, 1, 2 -> {
                            if (frame.opcode != 0) {
                                fragments.reset()
                                fragmentOpcode = frame.opcode
                            }
                            if (fragmentOpcode == 1 || fragmentOpcode == 2) {
                                fragments.write(frame.payload)
                                if (fragments.size() > MAX_MESSAGE) {
                                    closeCode = 1009
                                    closeReason = "消息太大"
                                    sendClose(conn, 1009, closeReason)
                                    break
                                }
                            }
                            if (frame.fin) {
                                val msg = fragments.toByteArray()
                                fragments.reset()
                                if (fragmentOpcode == 1) {
                                    js.pokeNet("message", String(msg, Charsets.UTF_8), conn.connId)
                                }
                                fragmentOpcode = -1
                            }
                        }
                    }
                }
            } catch (e: Exception) {
                closeReason = e.message ?: ""
            } finally {
                val wasOpen = conn.open
                conn.open = false
                conn.closed = true
                conn.scheduler?.shutdownNow()
                try { conn.socket?.close() } catch (e: Exception) { /* 已关 */ }
                if (wasOpen) {
                    val data = JSONObject()
                    data.put("code", closeCode)
                    data.put("reason", closeReason)
                    js.pokeNet("close", data.toString(), conn.connId)
                }
            }
        }
    }

    private class Frame(val fin: Boolean, val opcode: Int, val payload: ByteArray) {
        val closeCode: Int?
            get() = if (opcode == 8 && payload.size >= 2)
                ((payload[0].toInt() and 0xff) shl 8) or (payload[1].toInt() and 0xff) else null
        val closeReason: String?
            get() = if (opcode == 8 && payload.size > 2)
                String(payload, 2, payload.size - 2, Charsets.UTF_8) else null
    }

    private fun readFrame(input: InputStream): Frame? {
        val b0 = input.read()
        if (b0 < 0) return null
        val b1 = input.read()
        if (b1 < 0) return null
        val fin = b0 and 0x80 != 0
        val opcode = b0 and 0x0f
        val masked = b1 and 0x80 != 0
        if (masked) throw IllegalStateException("服务器帧不该带掩码")
        var len = (b1 and 0x7f).toLong()
        if (len == 126L) {
            len = ((readByte(input) shl 8) or readByte(input)).toLong()
        } else if (len == 127L) {
            len = 0
            repeat(8) { len = (len shl 8) or readByte(input).toLong() }
        }
        if (opcode >= 8 && (len > 125 || !fin)) throw IllegalStateException("控制帧不合规")
        if (len > MAX_MESSAGE + 1024) throw IllegalStateException("消息太大")
        val payload = ByteArray(len.toInt())
        var read = 0
        while (read < payload.size) {
            val n = input.read(payload, read, payload.size - read)
            if (n < 0) throw IllegalStateException("连接断开")
            read += n
        }
        return Frame(fin, opcode, payload)
    }

    private fun readByte(input: InputStream): Int {
        val b = input.read()
        if (b < 0) throw IllegalStateException("连接断开")
        return b
    }

    private fun sendFrame(conn: Conn, opcode: Int, payload: ByteArray) {
        val out = conn.out ?: return
        val mask = ByteArray(4).also { SecureRandom().nextBytes(it) }
        synchronized(conn.writeLock) {
            val head = ByteArrayOutputStream()
            head.write(0x80 or opcode)
            when {
                payload.size < 126 -> head.write(0x80 or payload.size)
                payload.size <= 0xffff -> {
                    head.write(0x80 or 126)
                    head.write(payload.size ushr 8)
                    head.write(payload.size)
                }
                else -> {
                    head.write(0x80 or 127)
                    var v = payload.size.toLong()
                    val lb = ByteArray(8)
                    for (i in 7 downTo 0) { lb[i] = (v and 0xff).toByte(); v = v ushr 8 }
                    head.write(lb)
                }
            }
            head.write(mask)
            out.write(head.toByteArray())
            val masked = ByteArray(payload.size) { i -> (payload[i].toInt() xor mask[i % 4].toInt()).toByte() }
            out.write(masked)
            out.flush()
        }
    }

    private fun sendClose(conn: Conn, code: Int, reason: String) {
        val r = reason.toByteArray(Charsets.UTF_8)
        val payload = ByteArray(2 + r.size)
        payload[0] = (code ushr 8).toByte()
        payload[1] = code.toByte()
        r.copyInto(payload, 2)
        try { sendFrame(conn, 8, payload) } catch (e: Exception) { /* 关不上就算了 */ }
    }

    private fun startHeartbeat(conn: Conn) {
        val scheduler = Executors.newSingleThreadScheduledExecutor { r ->
            Thread(r, "poke-ws-ping").apply { isDaemon = true }
        }
        conn.scheduler = scheduler
        scheduler.scheduleAtFixedRate({
            try {
                if (conn.closed) return@scheduleAtFixedRate
                if (System.currentTimeMillis() - conn.lastInbound > DEAD_MS) {
                    try { conn.socket?.close() } catch (e: Exception) { /* 触发读线程收尾 */ }
                    return@scheduleAtFixedRate
                }
                sendFrame(conn, 9, ByteArray(0))
            } catch (e: Exception) { /* 心跳失败由读线程统一收尾 */ }
        }, PING_MS, PING_MS, TimeUnit.MILLISECONDS)
    }

    fun send(slot: Int, text: String) {
        val conn = conns.getOrNull(slot)
        if (conn == null || !conn.open || conn.closed) {
            // 连接未开时触发一次 error 事件（原壳 m/X.java 行为）
            if (conn != null && !conn.errorSent) {
                conn.errorSent = true
                val data = JSONObject()
                data.put("code", 1006)
                data.put("reason", "连接未打开")
                js.pokeNet("error", data.toString(), conn.connId)
            }
            return
        }
        val bytes = text.toByteArray(Charsets.UTF_8)
        if (bytes.size > MAX_SEND) {
            sendClose(conn, 1009, "消息太大（最多 64 KB）")
            try { conn.socket?.close() } catch (e: Exception) { /* 忽略 */ }
            return
        }
        try {
            sendFrame(conn, 1, bytes)
        } catch (e: Exception) {
            try { conn.socket?.close() } catch (e2: Exception) { /* 忽略 */ }
        }
    }

    fun closeSlot(slot: Int, silent: Boolean = false) {
        val conn = conns.getOrNull(slot) ?: return
        if (conn.closed) return
        conn.closed = true
        conn.open = false
        conn.scheduler?.shutdownNow()
        if (!silent) {
            try { sendClose(conn, 1000, "") } catch (e: Exception) { /* 忽略 */ }
        }
        try { conn.socket?.close() } catch (e: Exception) { /* 忽略 */ }
    }
}
