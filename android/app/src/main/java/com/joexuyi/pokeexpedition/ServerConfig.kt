package com.joexuyi.pokeexpedition

/**
 * 连接目标写死为 Joe 家里的私人服务器（极空间 NAS，局域网）。
 * 本 App 没有任何切换到官方服务器的入口：原生 API 基址、对战 WS 白名单、
 * www 内的 SITE/REMOTE_WS（构建时由 prepare_www.sh 打补丁）都只指向这里。
 */
object ServerConfig {
    const val HOST = "192.168.3.123"
    const val PORT = 8000
    const val BASE = "http://192.168.3.123:8000"
    const val WS_PATH = "/api/battle/v1/ws"
    const val WS_URL = "ws://192.168.3.123:8000/api/battle/v1/ws"

    /** 内置 www 的 bundle 号（bundle-manifest.json：bundle 191 / version 3.1.0.2 / nativeApi 4）。 */
    const val BUILTIN_BUNDLE = 191
    const val BUNDLE_VERSION = "3.1.0.2"
    const val NATIVE_API = 4
}
