package com.emerald.music

import android.content.ComponentName
import android.content.ContentValues
import android.content.Intent
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import androidx.core.content.ContextCompat
import androidx.core.content.pm.PackageInfoCompat
import android.view.WindowManager
import java.io.File
import java.io.FileOutputStream
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {

    private val channelName = "com.emerald.music/native"
    private val eventName = "com.emerald.music/events"

    @Volatile
    private var library: List<Track> = emptyList()
    private val io = Executors.newFixedThreadPool(3)
    private val main = Handler(Looper.getMainLooper())

    private var pendingPermission: MethodChannel.Result? = null
    /// This activity's own event sink; removed on cancel so a dead engine does
    /// not keep receiving events (Bridge holds all live engines' sinks).
    private var eventSink: EventChannel.EventSink? = null

    private fun ensureAudioPermission(result: MethodChannel.Result) {
        val storagePerm = if (Build.VERSION.SDK_INT >= 33) {
            android.Manifest.permission.READ_MEDIA_AUDIO
        } else {
            android.Manifest.permission.READ_EXTERNAL_STORAGE
        }
        val perms = if (Build.VERSION.SDK_INT >= 33) {
            arrayOf(storagePerm, android.Manifest.permission.POST_NOTIFICATIONS)
        } else {
            arrayOf(storagePerm)
        }
        val allGranted = perms.all {
            ContextCompat.checkSelfPermission(this, it) ==
                android.content.pm.PackageManager.PERMISSION_GRANTED
        }
        if (allGranted) {
            result.success(true)
            return
        }
        pendingPermission = result
        androidx.core.app.ActivityCompat.requestPermissions(this, perms, 1001)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1001) {
            // Storage permission gates scanning; notification permission is
            // optional and must not block library access when declined.
            val storagePerm = if (Build.VERSION.SDK_INT >= 33) {
                android.Manifest.permission.READ_MEDIA_AUDIO
            } else {
                android.Manifest.permission.READ_EXTERNAL_STORAGE
            }
            var granted = true
            for (i in permissions.indices) {
                if (permissions[i] == storagePerm) {
                    granted = grantResults.getOrNull(i) ==
                        android.content.pm.PackageManager.PERMISSION_GRANTED
                }
            }
            if (grantResults.isEmpty()) granted = false
            pendingPermission?.success(granted)
            pendingPermission = null
        }
    }

    private var pendingFolderPick: MethodChannel.Result? = null

    /** Opens the system folder picker (SAF) so the user can add a music folder. */
    private fun pickFolder(result: MethodChannel.Result) {
        pendingFolderPick?.let {
            it.error("busy", "另一个文件夹选择正在进行", null)
            return
        }
        pendingFolderPick = result
        try {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                )
            }
            startActivityForResult(intent, 2002)
        } catch (t: Throwable) {
            pendingFolderPick = null
            result.error("no_picker", "系统不支持文件夹选择：${t.message}", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != 2002) return
        val pending = pendingFolderPick ?: return
        pendingFolderPick = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) {
            pending.success(null)
            return
        }
        runCatching {
            contentResolver.takePersistableUriPermission(
                uri, Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
        }
        pending.success(treeUriToPath(uri))
    }

    /** content://.../tree/primary%3AMusic → /storage/emulated/0/Music */
    private fun treeUriToPath(uri: android.net.Uri): String {
        val segments = uri.pathSegments
        val docId = segments.firstOrNull { it.contains(":") } ?: return ""
        val volume = docId.substringBefore(":")
        val relative = docId.substringAfter(":").trim('/')
        val root = if (volume.equals("primary", true)) {
            "/storage/emulated/0"
        } else {
            "/storage/$volume"
        }
        return if (relative.isEmpty()) root else "$root/$relative"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, eventName)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    if (events == null) return
                    eventSink = events
                    Bridge.addSink(events)
                    Bridge.emit(mapOf("type" to "state", "state" to (Bridge.service?.stateMap() ?: mapOf("ready" to false))))
                }

                override fun onCancel(arguments: Any?) {
                    // Remove only THIS engine's sink; never clear the global
                    // list, or a newly started engine would go silent.
                    eventSink?.let { Bridge.removeSink(it) }
                    eventSink = null
                }
            })

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                try {
                    handle(call.method, call.arguments as? Map<*, *> ?: emptyMap<String, Any?>(), result)
                } catch (t: Throwable) {
                    result.error("native_error", t.message, null)
                }
            }

        startServiceIfNeeded()
    }

    /**
     * Starts the playback service as a foreground service.
     *
     * Media3's MediaSessionService posts its (system-standard MediaStyle)
     * notification and calls startForeground() by itself, but only when Android
     * has asked it to become a foreground service — i.e. only when we come in
     * through startForegroundService(). Combined with
     * SHOW_NOTIFICATION_FOR_IDLE_PLAYER_ALWAYS in the service, the notification
     * (and therefore the lock-screen / shade transport controls) exists from the
     * moment the session is created.
     */
    private fun startServiceIfNeeded() {
        if (Bridge.service != null) return
        val intent = Intent(this, MusicService::class.java)
        // Plain startService(): Media3 calls startForeground() itself the moment
        // it posts the media notification. Going in through
        // startForegroundService() instead makes Android require an immediate
        // startForeground() and crashes with ForegroundServiceDidNotStartInTime.
        runCatching { startService(intent) }
    }

    /** Runs [block] once the playback service is bound, retrying briefly. */
    private fun withService(result: MethodChannel.Result, block: (MusicService) -> Unit) =
        withServiceRetry(0, result, block)

    private fun withServiceRetry(
        attempt: Int,
        result: MethodChannel.Result,
        block: (MusicService) -> Unit,
    ) {
        val service = Bridge.service
        if (service != null) {
            block(service)
            return
        }
        if (attempt == 0) startServiceIfNeeded()
        if (attempt < 40) {
            main.postDelayed({ withServiceRetry(attempt + 1, result, block) }, 50)
        } else {
            result.error("service_unavailable", "播放服务未能启动", null)
        }
    }

    /**
     * Asks the window for a specific refresh rate.
     *
     * Android exposes this as [android.view.WindowManager.LayoutParams.preferredRefreshRate];
     * the display server is free to ignore it, but Xiaomi's refresh-rate governor
     * honours it for the foreground app — this is what lifts a 60 Hz cap.
     */
    private fun applyRefreshRate(hz: Float) {
        val attrs = window.attributes
        attrs.preferredRefreshRate = if (hz <= 0f) 0f else hz
        window.attributes = attrs
    }

    private fun handle(method: String, args: Map<*, *>, result: MethodChannel.Result) {
        val service = Bridge.service
        when (method) {
            "ensurePermission" -> {
                ensureAudioPermission(result)
            }
            "pickFolder" -> {
                pickFolder(result)
            }

            "scan" -> {
                val folders = (args["folders"] as? List<*>)?.filterIsInstance<String>() ?: emptyList()
                io.execute {
                    val tracks = try {
                        MediaStoreScanner.scan(this, folders)
                    } catch (t: Throwable) {
                        emptyList<Track>()
                    }
                    library = tracks
                    main.post { result.success(tracks.map { it.toMap() }) }
                }
            }

            "albumArt" -> {
                val albumId = args["albumId"] as? String ?: ""
                io.execute {
                    val bytes = MediaStoreScanner.albumArt(this, albumId)
                    main.post { result.success(bytes) }
                }
            }

            "folderTracks" -> {
                val folder = args["folder"] as? String ?: ""
                result.success(library.filter { it.folder == folder }.map { it.toMap() })
            }

            "play" -> {
                val tracks = (args["tracks"] as? List<*>).orEmpty()
                    .mapNotNull { Track.fromMap(it as? Map<*, *> ?: return@mapNotNull null) }
                val index = (args["index"] as? Number)?.toInt() ?: 0
                val autoPlay = args["autoPlay"] as? Boolean ?: true
                withService(result) { svc ->
                    svc.play(tracks, index, autoPlay)
                    result.success(true)
                }
            }

            "replaceCurrentUri" -> withService(result) {
                it.replaceCurrentUri((args["url"] as? String).orEmpty())
                result.success(true)
            }
            "playPause" -> withService(result) { it.playPause(); result.success(true) }
            "pause" -> withService(result) { it.pause(); result.success(true) }
            "next" -> withService(result) { it.next(); result.success(true) }
            "prev" -> withService(result) { it.prev(); result.success(true) }
            "seek" -> withService(result) {
                it.seek((args["position"] as? Number)?.toLong() ?: 0L)
                result.success(true)
            }
            "setVolume" -> withService(result) {
                it.setVolume((args["volume"] as? Number)?.toFloat() ?: 1f)
                result.success(true)
            }
            "setRepeatMode" -> withService(result) {
                it.setRepeatMode((args["mode"] as? Number)?.toInt() ?: 0)
                result.success(true)
            }
            "setShuffle" -> withService(result) {
                it.setShuffle(args["on"] as? Boolean ?: false)
                result.success(true)
            }
            "queueAdd" -> {
                val tracks = (args["tracks"] as? List<*>).orEmpty()
                    .mapNotNull { Track.fromMap(it as? Map<*, *> ?: return@mapNotNull null) }
                withService(result) {
                    it.queueAdd(tracks, args["playNext"] as? Boolean ?: false)
                    result.success(true)
                }
            }
            "queueMove" -> withService(result) {
                it.queueMove(
                    (args["from"] as? Number)?.toInt() ?: 0,
                    (args["to"] as? Number)?.toInt() ?: 0
                )
                result.success(true)
            }
            "queueRemove" -> withService(result) {
                it.queueRemove((args["index"] as? Number)?.toInt() ?: 0)
                result.success(true)
            }
            "queueClear" -> withService(result) { it.queueClear(); result.success(true) }
            "playAt" -> withService(result) {
                it.playAt((args["index"] as? Number)?.toInt() ?: 0)
                result.success(true)
            }
            "saveImage" -> {
                val bytes = args["bytes"] as? ByteArray
                val name = (args["name"] as? String ?: "lyric.png")
                    .replace(Regex("[^A-Za-z0-9._\\-()\u4e00-\u9fff]"), "_")
                if (bytes == null || bytes.isEmpty()) {
                    result.error("save_failed", "图片数据为空", null)
                    return@handle
                }
                io.execute {
                    try {
                        val saved: String
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            val values = ContentValues().apply {
                                put(MediaStore.Images.Media.DISPLAY_NAME, name)
                                put(MediaStore.Images.Media.MIME_TYPE, "image/png")
                                put(
                                    MediaStore.Images.Media.RELATIVE_PATH,
                                    "${Environment.DIRECTORY_PICTURES}/Music"
                                )
                                put(MediaStore.Images.Media.IS_PENDING, 1)
                            }
                            val uri = contentResolver.insert(
                                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                                values
                            ) ?: throw IllegalStateException("无法创建相册条目")
                            try {
                                contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
                                    ?: throw IllegalStateException("无法写入相册")
                            } catch (t: Throwable) {
                                contentResolver.delete(uri, null, null)
                                throw t
                            }
                            values.clear()
                            values.put(MediaStore.Images.Media.IS_PENDING, 0)
                            contentResolver.update(uri, values, null, null)
                            saved = uri.toString()
                        } else {
                            @Suppress("DEPRECATION")
                            val dir = File(
                                Environment.getExternalStoragePublicDirectory(
                                    Environment.DIRECTORY_PICTURES
                                ), "Music"
                            )
                            if (!dir.exists() && !dir.mkdirs()) {
                                throw IllegalStateException("无法创建图片目录")
                            }
                            val file = File(dir, name)
                            FileOutputStream(file).use { it.write(bytes) }
                            MediaScannerConnection.scanFile(
                                this, arrayOf(file.absolutePath), arrayOf("image/png"), null
                            )
                            saved = file.absolutePath
                        }
                        main.post { result.success(saved) }
                    } catch (t: Throwable) {
                        main.post { result.error("save_failed", t.message, null) }
                    }
                }
            }
            "state" -> result.success(service?.stateMap() ?: mapOf("ready" to false))
            "setCacheLimit" -> withService(result) {
                it.setCacheLimit((args["bytes"] as? Number)?.toLong() ?: 0L) {
                    result.success(true)
                }
            }
            "clearCache" -> withService(result) {
                it.clearCache { result.success(true) }
            }
            "cacheSize" -> withService(result) {
                it.cacheSizeAsync { size -> result.success(size) }
            }
            "diagnostics" -> result.success(
                mapOf(
                    "serviceBound" to (Bridge.service != null),
                    "libraryCount" to library.size,
                    "state" to (Bridge.service?.stateMap() ?: emptyMap<String, Any?>()),
                )
            )
            "audioDevices" -> {
                result.success(service?.audioDevices() ?: mapOf("devices" to emptyList<Any>(), "selectedId" to 0))
            }
            "selectAudioDevice" -> {
                withService(result) { svc ->
                    svc.selectAudioDevice((args["id"] as? Number)?.toInt() ?: 0)
                    result.success(true)
                }
            }
            "eqInfo" -> {
                startServiceIfNeeded()
                result.success(service?.eqInfo() ?: mapOf("available" to false))
            }
            "eqEnabled" -> withService(result) {
                it.eqSetEnabled(args["enabled"] as? Boolean ?: false)
                result.success(true)
            }
            "eqBand" -> withService(result) {
                it.eqSetBand(
                    (args["index"] as? Number)?.toInt() ?: 0,
                    (args["level"] as? Number)?.toInt() ?: 0
                )
                result.success(true)
            }
            "eqPreset" -> withService(result) {
                it.eqSetPreset((args["index"] as? Number)?.toInt() ?: 0)
                result.success(true)
            }
            "sleepTimer" -> withService(result) {
                it.sleepSet(
                    (args["minutes"] as? Number)?.toInt() ?: 0,
                    args["fade"] as? Boolean ?: true
                )
                result.success(true)
            }
            "setRefreshRate" -> {
                val hz = (args["hz"] as? Number)?.toFloat() ?: 60f
                main.post { applyRefreshRate(hz) }
                result.success(true)
            }
            "getRefreshRate" -> {
                val window = window
                val display = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    display
                } else {
                    @Suppress("DEPRECATION")
                    window.decorView.display
                }
                val current = display?.refreshRate ?: 0f
                val peak = display?.mode?.refreshRate ?: 0f
                val supported = display?.supportedModes
                    ?.map { it.refreshRate }
                    ?.distinct()
                    ?.sorted()
                    ?: emptyList()
                result.success(
                    mapOf(
                        "current" to current,
                        "peak" to peak,
                        "modes" to supported.map { it.toDouble() },
                    )
                )
            }
            "appInfo" -> {
                val pInfo = packageManager.getPackageInfo(packageName, 0)
                result.success(
                    mapOf(
                        "device" to (Build.MODEL ?: ""),
                        "brand" to (Build.BRAND ?: ""),
                        "sdk" to Build.VERSION.SDK_INT,
                        "release" to Build.VERSION.RELEASE,
                        "versionName" to (pInfo.versionName ?: ""),
                        "versionCode" to PackageInfoCompat.getLongVersionCode(pInfo),
                    )
                )
            }
            "setKeepAwake" -> {
                if (args["on"] as? Boolean == true) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
                result.success(true)
            }
            else -> result.notImplemented()
        }
        // New engine: publish the full state once so the UI is never stuck on
        // a stale "paused" while ExoPlayer keeps playing.
        Bridge.emit(mapOf("type" to "state", "state" to (Bridge.service?.stateMap() ?: mapOf("ready" to false))))
    }

    override fun onResume() {
        super.onResume()
        Bridge.emit(mapOf("type" to "state", "state" to (Bridge.service?.stateMap() ?: mapOf("ready" to false))))
    }

    override fun onDestroy() {
        eventSink?.let { Bridge.removeSink(it) }
        eventSink = null
        io.shutdownNow()
        super.onDestroy()
    }
}
