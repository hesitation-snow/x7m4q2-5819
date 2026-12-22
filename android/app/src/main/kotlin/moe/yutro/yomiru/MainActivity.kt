package moe.yutro.yomiru

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.view.KeyEvent
import androidx.core.view.WindowCompat
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID

class MainActivity : AudioServiceActivity() {
    private var readerChannel: MethodChannel? = null
    private var epubChannel: MethodChannel? = null
    private var lifecycleChannel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var volumePaging = false
    private var readerOwner = -1
    private val capturedKeys = mutableSetOf<Int>()

    private var pendingSaveResult: MethodChannel.Result? = null
    private var pendingSourceFilePath: String? = null
    private val REQUEST_CODE_SAVE_EPUB = 10091
    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingPickMaxBytes: Long = 50L * 1024L * 1024L
    private val REQUEST_CODE_PICK_FILE = 10092
    @Volatile
    private var engineActive = false

    override fun onCreate(savedInstanceState: Bundle?) {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
            window.isStatusBarContrastEnforced = false
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        engineActive = true
        super.configureFlutterEngine(flutterEngine)
        if (!flutterEngine.plugins.has(ReaderTtsPlugin::class.java)) {
            flutterEngine.plugins.add(ReaderTtsPlugin())
        }
        readerChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "moe.yutro.yomiru/reader_keys"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "setVolumePaging") {
                    val owner = call.argument<Int>("owner") ?: -1
                    val enabled = call.argument<Boolean>("enabled") == true
                    // 切章后的旧页面 dispose 不得关闭新页面的按键捕获。
                    if (enabled || owner == readerOwner) {
                        readerOwner = owner
                        volumePaging = enabled
                    }
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
        }

        epubChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "moe.yutro.yomiru/epub_export"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "saveDocument") {
                    if (pendingSaveResult != null) {
                        result.error("SAVE_IN_PROGRESS", "Another save operation is already in progress", null)
                        return@setMethodCallHandler
                    }
                    val filePath = call.argument<String>("filePath")
                    val fileName = call.argument<String>("fileName") ?: "book.epub"
                    if (filePath == null || !File(filePath).exists()) {
                        result.error("FILE_NOT_FOUND", "Source EPUB file does not exist", null)
                        return@setMethodCallHandler
                    }
                    pendingSaveResult = result
                    pendingSourceFilePath = filePath

                    val explicitMime = call.argument<String>("mimeType")
                    val mimeType = explicitMime ?: if (fileName.endsWith(".txt", ignoreCase = true)) {
                        "text/plain"
                    } else {
                        "application/epub+zip"
                    }

                    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = mimeType
                        putExtra(Intent.EXTRA_TITLE, fileName)
                    }
                    try {
                        startActivityForResult(intent, REQUEST_CODE_SAVE_EPUB)
                    } catch (e: Exception) {
                        pendingSaveResult = null
                        pendingSourceFilePath = null
                        result.error("ACTIVITY_NOT_FOUND", e.message, null)
                    }
                } else if (call.method == "pickFile") {
                    if (pendingPickResult != null) {
                        result.error("PICK_IN_PROGRESS", "Another file selection is already in progress", null)
                        return@setMethodCallHandler
                    }
                    val maxBytes = (call.argument<Number>("maxBytes"))?.toLong()
                        ?.coerceIn(1024L, 100L * 1024L * 1024L)
                        ?: (50L * 1024L * 1024L)
                    val mimeTypes = (call.argument<List<*>>("mimeTypes"))
                        ?.mapNotNull { it as? String }
                        ?.map { it.trim() }
                        ?.filter { it.isNotEmpty() }
                        ?: emptyList()
                    pendingPickResult = result
                    pendingPickMaxBytes = maxBytes

                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = "*/*"
                        if (mimeTypes.isNotEmpty()) {
                            putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes.toTypedArray())
                        }
                    }
                    try {
                        startActivityForResult(intent, REQUEST_CODE_PICK_FILE)
                    } catch (e: Exception) {
                        pendingPickResult = null
                        result.error("ACTIVITY_NOT_FOUND", e.message, null)
                    }
                } else {
                    result.notImplemented()
                }
            }
        }

        lifecycleChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "moe.yutro.yomiru/app_lifecycle"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "moveToBackground") {
                    result.success(moveTaskToBack(true))
                } else {
                    result.notImplemented()
                }
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_CODE_SAVE_EPUB) {
            val result = pendingSaveResult
            val sourcePath = pendingSourceFilePath
            pendingSaveResult = null
            pendingSourceFilePath = null

            val destUri = data?.data
            if (resultCode == Activity.RESULT_OK && destUri != null && sourcePath != null) {
                val resolver = contentResolver
                Thread {
                    try {
                        val out = resolver.openOutputStream(destUri)
                        if (out == null) {
                            try { DocumentsContract.deleteDocument(resolver, destUri) } catch (_: Exception) {}
                            if (engineActive) {
                                mainHandler.post {
                                    result?.error("SAVE_FAILED", "Could not open destination output stream", null)
                                }
                            }
                            return@Thread
                        }
                        out.use { stream ->
                            File(sourcePath).inputStream().use { input ->
                                input.copyTo(stream)
                            }
                        }
                        if (engineActive) {
                            mainHandler.post { result?.success(true) }
                        }
                    } catch (e: Exception) {
                        try { DocumentsContract.deleteDocument(resolver, destUri) } catch (_: Exception) {}
                        if (engineActive) {
                            mainHandler.post { result?.error("SAVE_FAILED", e.message, null) }
                        }
                    }
                }.start()
            } else {
                result?.success(false)
            }
        } else if (requestCode == REQUEST_CODE_PICK_FILE) {
            val result = pendingPickResult
            val maxBytes = pendingPickMaxBytes
            pendingPickResult = null

            val sourceUri = data?.data
            if (resultCode == Activity.RESULT_OK && sourceUri != null) {
                val resolver = contentResolver
                val pickDir = File(cacheDir, "picked_files")
                Thread {
                    var outFile: File? = null
                    try {
                        if (!pickDir.exists()) pickDir.mkdirs()
                        var displayName = "picked_file"
                        try {
                            resolver.query(sourceUri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                                if (cursor.moveToFirst()) {
                                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                                    if (idx >= 0) {
                                        val candidate = cursor.getString(idx)
                                        if (!candidate.isNullOrBlank()) {
                                            displayName = candidate
                                        }
                                    }
                                }
                            }
                        } catch (_: Exception) {}
                        val safeName = displayName.replace(Regex("[^A-Za-z0-9._-]"), "_").takeLast(64).ifEmpty { "file" }
                        outFile = File(pickDir, "${UUID.randomUUID()}_$safeName")
                        val input = resolver.openInputStream(sourceUri)
                        if (input == null) {
                            if (engineActive) {
                                mainHandler.post {
                                    result?.error("PICK_FAILED", "Could not open selected file", null)
                                }
                            }
                            return@Thread
                        }
                        var total = 0L
                        input.use { stream ->
                            outFile.outputStream().use { output ->
                                val buf = ByteArray(16384)
                                while (true) {
                                    val read = stream.read(buf)
                                    if (read < 0) break
                                    total += read
                                    if (total > maxBytes) {
                                        throw IllegalStateException("FILE_TOO_LARGE")
                                    }
                                    output.write(buf, 0, read)
                                }
                            }
                        }
                        val finalPath = outFile.path
                        if (engineActive) {
                            mainHandler.post {
                                result?.success(
                                    mapOf(
                                        "path" to finalPath,
                                        "name" to displayName,
                                        "size" to total
                                    )
                                )
                            }
                        }
                    } catch (e: Exception) {
                        try { outFile?.delete() } catch (_: Exception) {}
                        if (engineActive) {
                            mainHandler.post {
                                val code = if (e.message == "FILE_TOO_LARGE") "FILE_TOO_LARGE" else "PICK_FAILED"
                                result?.error(code, e.message, null)
                            }
                        }
                    }
                }.start()
            } else {
                result?.success(null)
            }
        }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val code = event.keyCode
        if (code == KeyEvent.KEYCODE_VOLUME_UP || code == KeyEvent.KEYCODE_VOLUME_DOWN) {
            val audioMode = (getSystemService(Context.AUDIO_SERVICE) as? AudioManager)?.mode
            if (audioMode == AudioManager.MODE_IN_CALL ||
                audioMode == AudioManager.MODE_IN_COMMUNICATION ||
                audioMode == AudioManager.MODE_RINGTONE
            ) {
                capturedKeys.clear()
                return super.dispatchKeyEvent(event)
            }
            if (event.action == KeyEvent.ACTION_UP && capturedKeys.remove(code)) return true
            if (event.action == KeyEvent.ACTION_DOWN && capturedKeys.contains(code)) return true
            if (event.action == KeyEvent.ACTION_DOWN && volumePaging && hasWindowFocus()) {
                capturedKeys.add(code)
                // 长按只翻一页；消费重复事件，避免连续跳章或同时改变音量。
                if (event.repeatCount == 0) {
                    readerChannel?.invokeMethod(
                        "volumeKey",
                        mapOf(
                            "owner" to readerOwner,
                            "direction" to if (code == KeyEvent.KEYCODE_VOLUME_DOWN) "next" else "previous"
                        )
                    )
                }
                return true
            }
        }
        return super.dispatchKeyEvent(event)
    }

    override fun onPause() {
        volumePaging = false
        capturedKeys.clear()
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        if (!hasFocus) {
            capturedKeys.clear()
        }
        super.onWindowFocusChanged(hasFocus)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        engineActive = false
        volumePaging = false
        capturedKeys.clear()
        readerChannel?.setMethodCallHandler(null)
        readerChannel = null
        epubChannel?.setMethodCallHandler(null)
        epubChannel = null
        lifecycleChannel?.setMethodCallHandler(null)
        lifecycleChannel = null
        pendingSaveResult?.error("ACTIVITY_DESTROYED", "Activity engine was cleaned up before save completed", null)
        pendingSaveResult = null
        pendingSourceFilePath = null
        pendingPickResult?.error("ACTIVITY_DESTROYED", "Activity engine was cleaned up before file selection completed", null)
        pendingPickResult = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
