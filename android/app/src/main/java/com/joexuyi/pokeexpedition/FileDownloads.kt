package com.joexuyi.pokeexpedition

import android.content.ContentValues
import android.content.Context
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.widget.Toast
import java.io.File
import java.util.Base64
import java.util.concurrent.atomic.AtomicInteger

/**
 * 文件下载（契约 §4）：beginFile/appendFile/endFile/abortFile。
 * 临时文件在 cacheDir，完成交付到公共下载区 Downloads/ApexArena（MediaStore），
 * 完成后 Toast 提示（原壳行为）。
 */
class FileDownloads(private val context: Context) {

    private val counter = AtomicInteger(0)
    private val pending = HashMap<String, File>()
    private val lock = Any()

    fun beginFile(name: String, mime: String): String {
        val clean = name.replace(Regex("[\\\\/:*?\"<>|]"), "_").ifEmpty { "download" }
        val id = "f" + counter.incrementAndGet()
        val tmp = File(context.cacheDir, "dl-$id")
        synchronized(lock) {
            pending[id] = tmp
            pending["$id:name"] = File(clean) // 借 File 容器存目标文件名
        }
        return id
    }

    fun appendFile(id: String, base64: String) {
        val tmp = synchronized(lock) { pending[id] } ?: return
        try {
            val bytes = Base64.getMimeDecoder().decode(base64)
            synchronized(lock) { tmp.appendBytes(bytes) }
        } catch (e: Exception) { /* 分片坏了就丢这一片，与原壳一致不中断 */ }
    }

    fun endFile(id: String) {
        val tmp: File?
        val nameHolder: File?
        synchronized(lock) {
            tmp = pending.remove(id)
            nameHolder = pending.remove("$id:name")
        }
        if (tmp == null || !tmp.exists()) return
        val fileName = nameHolder?.name ?: "download"
        Thread {
            val where = deliver(tmp, fileName)
            tmp.delete()
            if (where != null) {
                android.os.Handler(android.os.Looper.getMainLooper()).post {
                    Toast.makeText(context, "已保存到 $where", Toast.LENGTH_SHORT).show()
                }
            }
        }.start()
    }

    fun abortFile(id: String) {
        synchronized(lock) {
            pending.remove(id)?.delete()
            pending.remove("$id:name")
        }
    }

    /** 返回展示用路径（如「下载/ApexArena/xxx」），失败返回 null。 */
    private fun deliver(tmp: File, fileName: String): String? {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply {
                    put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                    put(MediaStore.Downloads.RELATIVE_PATH, "Download/ApexArena")
                    put(MediaStore.Downloads.IS_PENDING, 1)
                }
                val resolver = context.contentResolver
                val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    ?: return null
                resolver.openOutputStream(uri)?.use { out ->
                    tmp.inputStream().use { it.copyTo(out) }
                }
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
                "下载/ApexArena/$fileName"
            } else {
                @Suppress("DEPRECATION")
                val dir = File(
                    Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                    "ApexArena"
                )
                dir.mkdirs()
                val dest = File(dir, fileName)
                tmp.copyTo(dest, overwrite = true)
                "下载/ApexArena/$fileName"
            }
        } catch (e: Exception) {
            // 公共目录写不了时退到应用专属下载目录，至少文件不丢
            try {
                val dir = File(context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), "ApexArena")
                dir.mkdirs()
                tmp.copyTo(File(dir, fileName), overwrite = true)
                "ApexArena/$fileName"
            } catch (e2: Exception) {
                null
            }
        }
    }
}
