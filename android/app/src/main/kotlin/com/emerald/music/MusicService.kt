package com.emerald.music

import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.SharedPreferences
import android.media.audiofx.Equalizer
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.CacheEvictor
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors

class MusicService : MediaSessionService() {

    companion object {
        // Share Media3's well-known media id/channel. Both our manual publish
        // and Media3's provider write the SAME id, so the shade shows exactly
        // one media row with the standard transport controls.
        private const val TAG = "MusicService"
        private const val NOTIFICATION_ID = 1001
        private const val CHANNEL_ID = "default_channel_id"
        const val PREF_CACHE_LIMIT = "audio_cache_limit_bytes"
        const val DEFAULT_CACHE_LIMIT = 0L // 0 = off
        private const val CACHE_DIR = "audio_cache"
    }

    private var player: ExoPlayer? = null
    private var session: MediaSession? = null
    private var audioCache: SimpleCache? = null
    private var cacheFactory: CacheDataSource.Factory? = null
    private var cacheLimitBytes = 0L
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()

    private fun buildCacheFactory(limitBytes: Long): CacheDataSource.Factory? {
        if (limitBytes <= 0L) return null
        // Cache setup must never take down the service: a locked/stale cache
        // directory or a bad limit would otherwise throw inside onCreate() and
        // leave MediaSessionService unusable. Degrade to plain network playback.
        return try {
            if (audioCache == null || cacheLimitBytes != limitBytes) {
                runCatching { audioCache?.release() }
                audioCache = null
                val evictor: CacheEvictor = LeastRecentlyUsedCacheEvictor(limitBytes)
                val dir = File(cacheDir, CACHE_DIR)
                audioCache = SimpleCache(dir, evictor)
                cacheLimitBytes = limitBytes
            }
            val cache = audioCache ?: return null
            CacheDataSource.Factory()
                .setCache(cache)
                .setUpstreamDataSourceFactory(DefaultDataSource.Factory(this))
                .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
        } catch (e: Exception) {
            android.util.Log.w(TAG, "buildCacheFactory failed; cache disabled", e)
            runCatching { audioCache?.release() }
            audioCache = null
            null
        }
    }

    /// Rebuilds the player so a new cache factory takes effect immediately.
    /// Captures the full playback snapshot first, swaps the underlying player
    /// and session, then restores queue/index/position and the play/pause state.
    /// Never releases a cache that the current player is still reading from.
    /// Snapshot used only while swapping the player for a cache-limit change.
    /// Distinct from the persistence PlaybackSnapshot defined below (which
    /// stores queue maps rather than MediaItems).
    private data class RebuildSnapshot(
        val items: List<MediaItem>,
        val index: Int,
        val position: Long,
        val playing: Boolean,
        val repeat: Int,
        val shuffle: Boolean,
    )

    /// Captures queue/index/position/play-state, then tears down session,
    /// player and cache. Returns the snapshot for restoreAfterRelease().
    private fun releaseForRebuild(): RebuildSnapshot? {
        val old = player
        val snap = if (old != null && old.mediaItemCount > 0) {
            RebuildSnapshot(
                items = (0 until old.mediaItemCount).map { old.getMediaItemAt(it) },
                index = old.currentMediaItemIndex.coerceAtLeast(0),
                position = old.currentPosition,
                playing = old.isPlaying,
                repeat = old.repeatMode,
                shuffle = old.shuffleModeEnabled,
            )
        } else null
        runCatching { stopForeground(Service.STOP_FOREGROUND_REMOVE) }
        session?.release(); session = null
        old?.release(); player = null
        // The equalizer is bound to the OLD player's audio session, which is
        // now dead. Release it and clear the reference so eqAvailable() cannot
        // report a stale "enabled" state. Keep eqLevels/eqEnabled — those are
        // the user's settings and must survive the rebuild.
        runCatching { equalizer?.release() }
        equalizer = null
        runCatching { audioCache?.release() }
        audioCache = null
        cacheFactory = null
        return snap
    }

    /// Builds a fresh player/session from [factory] and restores [snap].
    /// prepare() on a network source may auto-start the renderer, so pin the
    /// state back to paused when the user was paused before the rebuild.
    private fun restoreAfterRelease(snap: RebuildSnapshot?, factory: CacheDataSource.Factory?) {
        val p = buildPlayer(factory)
        player = p
        session = buildSession(p)
        Bridge.service = this
        if (snap != null && snap.items.isNotEmpty()) {
            p.setMediaItems(snap.items, snap.index.coerceIn(0, snap.items.size - 1), snap.position)
            p.repeatMode = snap.repeat
            p.shuffleModeEnabled = snap.shuffle
            p.prepare()
            if (snap.playing) p.play() else p.pause()
            // Audio session rebinding is driven by the listener's
            // onAudioSessionIdChanged callback, not a timing guess here. When
            // paused the session id is 0 and the renderer has no AudioTrack;
            // the callback fires later when playback actually starts.
            // Re-download artwork for the current item: the rebuilt MediaItems
            // are copied from the old ones and may lack inline artwork bytes.
            ensureCurrentArtwork()
        }
        pushState()
        main.post { updateNotification() }
    }

    /// Cache setting now takes effect immediately instead of on next launch.
    /// Teardown/rebuild must stay on the main thread (Media3 player requires it);
    /// only the SharedPreferences disk write is offloaded to the IO thread.
    fun setCacheLimit(bytes: Long, done: (() -> Unit)? = null) {
        val snap = releaseForRebuild()
        io.execute {
            prefs.edit().putLong(PREF_CACHE_LIMIT, bytes).apply()
            main.post {
                restoreAfterRelease(snap, buildCacheFactory(bytes))
                done?.invoke()
            }
        }
    }

    /// Deletes only after the in-use cache is released, then rebuilds with a
    /// fresh SimpleCache on the (now empty) directory. The recursive delete is
    /// the expensive part — keep it off the main thread or "clear cache" freezes
    /// the UI when the cache has grown large.
    fun clearCache(done: (() -> Unit)? = null) {
        val limit = cacheLimitBytes
        val snap = releaseForRebuild()
        io.execute {
            try {
                File(cacheDir, CACHE_DIR).deleteRecursively()
            } catch (e: Exception) {
                android.util.Log.w(TAG, "clearCache delete failed", e)
            }
            main.post {
                restoreAfterRelease(snap, buildCacheFactory(limit))
                done?.invoke()
            }
        }
    }

    /// Synchronous size computation — call only from the IO thread.
    /// 用 Media3 官方的 getCacheSpace()：它直接返回缓存占用的磁盘总字节数。
    /// 旧实现遍历每个 span 再 getCachedLength(span.position, Long.MAX_VALUE)，
    /// 从每个 span 起点往后数到无穷，会把后续 span 重复累加，导致显示值
    /// 虚高（实测 5.6GB 显示成 16.9GB，约 N²/2 倍）。
    private fun cacheSizeBytesSync(): Long {
        val cache = audioCache ?: return 0L
        return runCatching { cache.getCacheSpace() }.getOrDefault(0L)
    }

    /// Walks every cached span; offloaded so a full cache cannot jank the UI.
    /// Callback always fires on the main thread (safe for MethodChannel.Result).
    fun cacheSizeAsync(callback: (Long) -> Unit) {
        io.execute {
            val size = runCatching { cacheSizeBytesSync() }.getOrDefault(0L)
            main.post { callback(size) }
        }
    }

    private var equalizer: Equalizer? = null
    private var eqEnabled = false
    private val eqLevels = HashMap<Int, Int>()

    private var selectedDeviceId = 0

    private var sleepDeadline = 0L
    private var sleepFade = false

    private val prefs: SharedPreferences by lazy {
        getSharedPreferences("music_playback_state", MODE_PRIVATE)
    }
    private var lastPersistMs = 0L
    private var lastPersistSig = ""

    private val ticker = object : Runnable {
        override fun run() {
            pushState()
            if (sleepDeadline > 0L) {
                val left = sleepDeadline - SystemClock.elapsedRealtime()
                if (left <= 0) {
                    stopForSleep()
                } else {
                    Bridge.emit(mapOf("type" to "sleep", "remainingMs" to left))
                }
            }
            main.postDelayed(this, if (player?.isPlaying == true) 500 else 1500)
        }
    }

    private val listener = object : Player.Listener {
        override fun onEvents(p: Player, events: Player.Events) {
            pushState()
        }

        override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
            pushState()
            ensureCurrentArtwork(player?.currentMediaItemIndex)
        }

        /// Rebind the equalizer whenever the audio session actually changes —
        /// this covers the paused→rebuild→resume path that a one-shot delayed
        /// poll missed. Session id 0 is only temporary (no AudioTrack while
        /// paused); leave the user's EQ toggle alone and wait for a real id.
        override fun onAudioSessionIdChanged(audioSessionId: Int) {
            if (audioSessionId != 0) rebindEqualizer()
        }

        /// Source failures come in two flavours: a transient netease:// placeholder
        /// (Dart swaps it immediately — no user-visible error), and an expired
        /// https direct link (403/404 — ask Dart to re-resolve silently). Only
        /// genuine playback failures reach the SnackBar.
        override fun onPlayerError(error: PlaybackException) {
            val uri = player?.currentMediaItem?.localConfiguration?.uri?.toString().orEmpty()
            val mediaId = player?.currentMediaItem?.mediaId.orEmpty()
            if (uri.startsWith("netease://")) {
                pushState()
                return
            }
            val code = error.errorCode
            val stale = code == PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS ||
                (error.message?.contains("403") == true) ||
                (error.message?.contains("404") == true)
            if (uri.startsWith("https://") && stale && mediaId.isNotEmpty()) {
                Bridge.emit(mapOf("type" to "stale", "id" to mediaId))
                pushState()
                return
            }
            val msg = error.message?.takeIf { it.isNotBlank() }
                ?: error.errorCodeName.replace('_', ' ').lowercase()
            Bridge.emit(mapOf("type" to "error", "message" to "播放失败：$msg"))
            pushState()
        }
    }

    /// A queued track is built without inline artwork; load it now and replace
    /// just this item's metadata so the island/notification keeps the cover.
    private fun ensureCurrentArtwork(atIndex: Int? = null) {
        val p = player ?: return
        val i = atIndex ?: p.currentMediaItemIndex
        val item = runCatching { p.getMediaItemAt(i) }.getOrNull() ?: return
        if (item.mediaMetadata.artworkData != null) return
        val src = item.mediaMetadata.extras
        val map = HashMap<String, Any?>()
        src?.keySet()?.forEach { k -> map[k] = src.get(k) }
        val track = Track.fromMap(map) ?: return
        io.execute {
            val bytes = artworkBytes(track) ?: return@execute
            main.post {
                if (player?.currentMediaItemIndex == i) {
                    val cur = runCatching { player?.getMediaItemAt(i) }.getOrNull() ?: return@post
                    val meta = cur.mediaMetadata.buildUpon()
                        .setArtworkData(bytes, MediaMetadata.PICTURE_TYPE_FRONT_COVER)
                        .build()
                    player?.replaceMediaItem(i, cur.buildUpon().setMediaMetadata(meta).build())
                    clearNotificationArtCache()
                }
            }
        }
    }

    private fun buildPlayer(factory: CacheDataSource.Factory?): ExoPlayer {
        val renderers = DefaultRenderersFactory(this)
            .setEnableDecoderFallback(true)
            .setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_PREFER)
        val dataSourceFactory: DataSource.Factory = factory ?: DefaultDataSource.Factory(this)
        return ExoPlayer.Builder(this, renderers)
            .setMediaSourceFactory(DefaultMediaSourceFactory(dataSourceFactory, DefaultExtractorsFactory()))
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                    .setUsage(C.USAGE_MEDIA)
                    .build(),
                true
            )
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(C.WAKE_MODE_NETWORK)
            .build()
            .also { it.addListener(listener) }
    }

    private fun buildSession(p: ExoPlayer): MediaSession {
        val intent = Intent(this, MainActivity::class.java).apply {
            // Reuse the single app task instead of spawning a second icon in
            // the recents list when the notification/session is tapped.
            addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        val pending = PendingIntent.getActivity(
            this, 0, intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        setShowNotificationForIdlePlayer(MediaSessionService.SHOW_NOTIFICATION_FOR_IDLE_PLAYER_NEVER)
        return MediaSession.Builder(this, p)
            .setSessionActivity(pending)
            .build()
    }

    override fun onCreate() {
        super.onCreate()
        cacheFactory = buildCacheFactory(prefs.getLong(PREF_CACHE_LIMIT, DEFAULT_CACHE_LIMIT))
        val p = buildPlayer(cacheFactory)
        player = p
        session = buildSession(p)
        Bridge.service = this
        restoreState()
        // Only post a foreground notification once there is actually a current
        // item to show; an empty queue would publish a bogus "Music" row.
        main.postDelayed({
            if (player?.mediaItemCount == 0 || player?.currentMediaItem == null) return@postDelayed
            updateNotification()
        }, 300)
        main.postDelayed(ticker, 700)
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaSession? = session

    // ---------- MediaStyle notification (notification shade + lock screen) ----------

    /** Publishes the system MediaStyle notification with transport controls. */
    private fun updateNotification() {
        val s = session ?: return
        val p = player ?: return
        // Never call startForeground without a real current item: MIUI rejects
        // empty media notifications and an idle service must not sit in FGS.
        if (p.mediaItemCount == 0 || p.currentMediaItem == null) return
        runCatching {
            val nm = getSystemService(android.content.Context.NOTIFICATION_SERVICE)
                as android.app.NotificationManager
            createChannel(nm)
            val content = buildNotification(s)
            nm.notify(NOTIFICATION_ID, content)
            // startForeground must accompany the notification so the service
            // stays alive; doing it here also satisfies MIUI's FGS rule.
            startForeground(NOTIFICATION_ID, content)
        }
    }

    private fun buildNotification(s: MediaSession): android.app.Notification {
        val p = player
        val meta = p?.currentMediaItem?.mediaMetadata
        val title = meta?.title?.toString() ?: "Music"
        val artist = meta?.artist?.toString() ?: ""

        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        return androidx.core.app.NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setLargeIcon(currentArtworkThumb())
            .setContentTitle(title)
            .setContentText(artist)
            .setSubText(meta?.albumTitle?.toString() ?: "")
            .setContentIntent(open)
            .setVisibility(androidx.core.app.NotificationCompat.VISIBILITY_PUBLIC)
            .setOngoing(p?.isPlaying == true)
            .setWhen(0)
            .setShowWhen(false)
            .setOnlyAlertOnce(true)
            .setCategory(androidx.core.app.NotificationCompat.CATEGORY_TRANSPORT)
            .setDeleteIntent(keyPending(android.view.KeyEvent.KEYCODE_MEDIA_STOP, 14))
            .addAction(prevAction())
            .addAction(toggleAction(p?.isPlaying == true))
            .addAction(nextAction())
            .setStyle(
                androidx.media3.session.MediaStyleNotificationHelper.MediaStyle(s)
                    .setShowActionsInCompactView(0, 1, 2)
            )
            .build()
    }

    private fun createChannel(nm: android.app.NotificationManager) {
        if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.O) return
        if (nm.getNotificationChannel(CHANNEL_ID) != null) return
        nm.createNotificationChannel(
            android.app.NotificationChannel(
                CHANNEL_ID, "播放控制",
                android.app.NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "音乐播放控制"
                setShowBadge(false)
                lockscreenVisibility = android.app.Notification.VISIBILITY_PUBLIC
            }
        )
    }

    private fun keyPending(keyCode: Int, requestCode: Int): PendingIntent {
        val intent = Intent(Intent.ACTION_MEDIA_BUTTON).apply {
            setClass(this@MusicService, androidx.media3.session.MediaButtonReceiver::class.java)
            putExtra(Intent.EXTRA_KEY_EVENT, android.view.KeyEvent(
                android.view.KeyEvent.ACTION_DOWN, keyCode
            ))
        }
        return PendingIntent.getBroadcast(
            this, requestCode, intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
    }

    private fun prevAction() = androidx.core.app.NotificationCompat.Action(
        android.R.drawable.ic_media_previous, "上一首",
        keyPending(android.view.KeyEvent.KEYCODE_MEDIA_PREVIOUS, 11)
    )

    private fun nextAction() = androidx.core.app.NotificationCompat.Action(
        android.R.drawable.ic_media_next, "下一首",
        keyPending(android.view.KeyEvent.KEYCODE_MEDIA_NEXT, 12)
    )

    private fun toggleAction(playing: Boolean) = androidx.core.app.NotificationCompat.Action(
        if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
        if (playing) "暂停" else "播放",
        keyPending(
            if (playing) android.view.KeyEvent.KEYCODE_MEDIA_PAUSE
            else android.view.KeyEvent.KEYCODE_MEDIA_PLAY,
            13
        )
    )

    // Artwork thumbnails are cached per MediaItem so we don't re-download on
    // every state push (which happens on the main thread).
    private val thumbCache = java.util.LinkedHashMap<String, android.graphics.Bitmap>(8)

    /** Returns the cached thumbnail, or kicks off a one-time async load. */
    private fun currentArtworkThumb(): android.graphics.Bitmap? {
        val uri = player?.currentMediaItem?.mediaMetadata?.artworkUri ?: return null
        val key = uri.toString()
        val cached = synchronized(thumbCache) { thumbCache[key] }
        if (cached != null || !artworkLoading.add(key)) return cached
        io.execute {
            val bmp = loadArtwork(uri)
            if (bmp != null) synchronized(thumbCache) { thumbCache[key] = bmp }
            artworkLoading.remove(key)
            main.post { updateNotification() }
        }
        return null
    }

    private val artworkLoading = java.util.Collections.synchronizedSet(hashSetOf<String>())

    private fun loadArtwork(uri: android.net.Uri): android.graphics.Bitmap? = runCatching {
        val inputStream = when (uri.scheme) {
            "http", "https" ->
                java.net.URL(uri.toString()).openConnection().apply {
                    connectTimeout = 5000
                    readTimeout = 5000
                }.getInputStream()
            else -> contentResolver.openInputStream(uri)
        } ?: return@runCatching null
        inputStream.use { input ->
            val bytes = input.readBytes()
            val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
            android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
            val target = 128
            var sample = 1
            val max = maxOf(bounds.outWidth, bounds.outHeight)
            while (max / (sample * 2) >= target) sample *= 2
            android.graphics.BitmapFactory.decodeByteArray(
                bytes, 0, bytes.size,
                android.graphics.BitmapFactory.Options().apply { inSampleSize = sample }
            )
        }
    }.getOrNull()

    override fun onTaskRemoved(rootIntent: Intent?) {
        val p = player
        if (p == null || !p.isPlaying) {
            stopSelf()
        }
    }

    override fun onDestroy() {
        main.removeCallbacks(ticker)
        player?.let { persistNow(it) }
        runCatching { stopForeground(Service.STOP_FOREGROUND_REMOVE) }
        equalizer?.release()
        equalizer = null
        session?.release()
        session = null
        player?.release()
        player = null
        // SimpleCache holds an exclusive lock on its directory. Not releasing
        // it here made the next onCreate() crash with "cache dir in use".
        runCatching { audioCache?.release() }
        audioCache = null
        cacheFactory = null
        Bridge.service = null
        io.shutdown()
        super.onDestroy()
    }

    // ---------- state ----------

    fun stateMap(): Map<String, Any?> {
        val p = player ?: return mapOf("ready" to false)
        val queue = ArrayList<Map<String, Any?>>(p.mediaItemCount)
        for (i in 0 until p.mediaItemCount) {
            val item = p.getMediaItemAt(i)
            val meta = item.mediaMetadata
            val extras = meta.extras
            val base = if (extras != null) bundleToMap(extras) else emptyMap()
            val track = Track.fromMap(base)
            if (track != null) {
                queue.add(track.toMap())
            } else {
                // Fallback: rebuild a minimal track from MediaMetadata so the
                // UI never loses the queue when extras are stripped.
                queue.add(
                    mapOf(
                        "id" to item.mediaId,
                        "uri" to (item.localConfiguration?.uri?.toString() ?: ""),
                        "title" to (meta.title?.toString() ?: "未知歌曲"),
                        "artist" to (meta.artist?.toString() ?: "未知艺术家"),
                        "album" to (meta.albumTitle?.toString() ?: "未知专辑"),
                        "duration" to p.duration.coerceAtLeast(0),
                        "trackNo" to 0, "discNo" to 0, "year" to 0, "genre" to "",
                        "albumId" to "", "albumArtist" to "", "folder" to "",
                        "fileName" to "", "size" to 0L, "dateAdded" to 0L,
                        "sampleRate" to 0, "bitDepth" to 0, "bitrate" to 0,
                        "channels" to 0, "codec" to "",
                    )
                )
            }
        }
        return mapOf(
            "ready" to true,
            "playing" to p.isPlaying,
            "buffering" to (p.playbackState == Player.STATE_BUFFERING),
            "position" to p.currentPosition,
            "duration" to p.duration.coerceAtLeast(0),
            "index" to p.currentMediaItemIndex,
            "queue" to queue,
            "repeat" to p.repeatMode,
            "shuffle" to p.shuffleModeEnabled,
            "volume" to p.volume,
            "eqActive" to eqEnabled,
            "sleepRemaining" to if (sleepDeadline > 0) (sleepDeadline - SystemClock.elapsedRealtime()).coerceAtLeast(0) else 0,
            "decoder" to decoderInfo(),
        )
    }

    private fun decoderInfo(): String {
        val p = player ?: return ""
        return try {
            val name = p.audioFormat?.sampleMimeType ?: ""
            name
        } catch (_: Throwable) {
            ""
        }
    }

    private fun bundleToMap(b: android.os.Bundle): Map<String, Any?> {
        val out = HashMap<String, Any?>()
        for (k in b.keySet()) {
            @Suppress("DEPRECATION")
            out[k] = b.get(k)
        }
        return out
    }

    private var lastNotifSignature = ""

    private fun pushState() {
        Bridge.emit(mapOf("type" to "state", "state" to stateMap()))
        player?.let { schedulePersist(it) }
        // Refresh the notification only when something visible changes.
        val p = player ?: return
        val sig = "${p.currentMediaItemIndex}|${p.isPlaying}|${p.currentMediaItem?.mediaMetadata?.title}"
        if (sig != lastNotifSignature) {
            lastNotifSignature = sig
            updateNotification()
        }
    }

    // ---------- persistence ----------

    private data class PlaybackSnapshot(
        val queue: List<Map<String, Any?>>,
        val index: Int,
        val position: Long,
        val repeat: Int,
        val shuffle: Boolean,
    )

    private fun stateSnapshot(p: ExoPlayer): PlaybackSnapshot {
        @Suppress("UNCHECKED_CAST")
        val queue = (stateMap()["queue"] as? List<*>)?.mapNotNull { it as? Map<String, Any?> }
            ?: emptyList()
        return PlaybackSnapshot(
            queue,
            p.currentMediaItemIndex,
            p.currentPosition,
            p.repeatMode,
            p.shuffleModeEnabled,
        )
    }

    private fun schedulePersist(p: ExoPlayer) {
        val sig = "${p.mediaItemCount}|${p.currentMediaItemIndex}|${p.repeatMode}|${p.shuffleModeEnabled}"
        val now = SystemClock.elapsedRealtime()
        if (sig == lastPersistSig && now - lastPersistMs < 10_000L) return
        lastPersistSig = sig
        lastPersistMs = now
        val snapshot = stateSnapshot(p)
        io.execute { runCatching { writePersisted(snapshot) } }
    }

    private fun persistNow(p: ExoPlayer) = runCatching { writePersisted(stateSnapshot(p)) }

    private fun writePersisted(s: PlaybackSnapshot) {
        val arr = JSONArray()
        for (m in s.queue) {
            val o = JSONObject()
            for ((k, v) in m) o.put(k, v ?: JSONObject.NULL)
            arr.put(o)
        }
        prefs.edit()
            .putString("queue", arr.toString())
            .putInt("index", s.index)
            .putLong("position", s.position)
            .putInt("repeat", s.repeat)
            .putBoolean("shuffle", s.shuffle)
            .apply()
    }

    private fun restoreState() {
        val p = player ?: return
        val raw = prefs.getString("queue", null) ?: return
        val arr = runCatching { JSONArray(raw) }.getOrNull() ?: return
        val tracks = ArrayList<Track>()
        for (i in 0 until arr.length()) {
            val o = arr.optJSONObject(i) ?: continue
            val m = HashMap<String, Any?>()
            val keys = o.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                val v = o.opt(k)
                m[k] = if (v == JSONObject.NULL) null else v
            }
            Track.fromMap(m)?.let { tracks.add(it) }
        }
        if (tracks.isEmpty()) return
        val index = prefs.getInt("index", 0).coerceIn(0, tracks.size - 1)
        val position = prefs.getLong("position", 0L).coerceAtLeast(0L)
        // A persisted cloud Track carries an http(s) direct URL that expires
        // within minutes. Preparing it after a cold start fails silently — the
        // queue looks restored but nothing plays. Convert such entries back to
        // a netease:// placeholder and let Dart re-resolve before preparing.
        val restored = tracks.map { t ->
            if (t.source == "netease" && (t.uri.startsWith("http://") || t.uri.startsWith("https://"))) {
                t.copy(uri = "netease://${t.id}")
            } else t
        }
        val hasPlaceholder = restored.any { it.uri.startsWith("netease://") }
        val items = restored.mapIndexed { i, t -> toMediaItem(t, downloadArt = !hasPlaceholder && i == index) }
        p.setMediaItems(items, index, if (hasPlaceholder) 0L else position)
        p.repeatMode = prefs.getInt("repeat", Player.REPEAT_MODE_OFF)
        p.shuffleModeEnabled = prefs.getBoolean("shuffle", false)
        // Do NOT prepare when any entry is an unresolved placeholder: ExoPlayer
        // would try to open "netease://" and poison the player. Dart calls
        // playTracks() again with fresh URLs before the user needs sound.
        if (!hasPlaceholder) p.prepare()
    }

    // ---------- queue / playback ----------

    /// [autoPlay]=false prepares the queue without starting the renderer —
    /// used by cold-start restore so it never blasts a note before the user
    /// explicitly presses play.
    fun play(tracks: List<Track>, startIndex: Int, autoPlay: Boolean = true) {
        val p = player ?: return
        // From here on media3 keeps us in the foreground while audio plays.
        val start = startIndex.coerceIn(0, (tracks.size - 1).coerceAtLeast(0))
        // Inline-download artwork ONLY for the starting track so the media
        // session / MiUI island gets a real bitmap instead of a music note.
        val items = tracks.mapIndexed { i, t -> toMediaItem(t, downloadArt = i == start) }
        p.setMediaItems(items, start, 0L)
        p.prepare()
        if (autoPlay) p.play() else p.pause()
        pushState()
    }

    /// Hot-swaps the current item's uri to a freshly resolved URL without
    /// resetting the queue or position. Used for on-demand / expired cloud
    /// links so playback can start from a placeholder entry.
    fun replaceCurrentUri(url: String) {
        val p = player ?: return
        val i = p.currentMediaItemIndex
        val cur = runCatching { p.getMediaItemAt(i) }.getOrNull() ?: return
        val src = cur.mediaMetadata.extras
        val map = HashMap<String, Any?>()
        src?.keySet()?.forEach { k -> map[k] = src.get(k) }
        val track = Track.fromMap(map) ?: return
        val rebuilt = toMediaItem(track.copy(uri = url), downloadArt = false)
        val pos = p.currentPosition
        // After a source error isPlaying is false but playWhenReady stays true;
        // use both so a recovered URL actually resumes playback.
        val wasPlaying = p.playWhenReady || p.isPlaying
        val hadError = p.playerError != null || p.playbackState == Player.STATE_IDLE
        p.replaceMediaItem(i, rebuilt)
        // Re-prepare after an error, otherwise the player sits at IDLE+error
        // and play() produces no sound.
        if (hadError) p.prepare()
        p.seekTo(pos)
        if (wasPlaying) p.play()
        pushState()
        main.post { ensureCurrentArtwork(i) }
    }

    fun toMediaItem(t: Track, downloadArt: Boolean = false): MediaItem {
        val extras = android.os.Bundle()
        t.toMap().forEach { (k, v) -> putToBundle(extras, k, v) }
        // Only the current track downloads artwork inline; doing this for the
        // whole 200-song queue would block the main thread for seconds.
        val artBytes = if (downloadArt) artworkBytes(t) else null
        val metaBuilder = MediaMetadata.Builder()
            .setTitle(t.title)
            .setArtist(t.artist)
            .setAlbumTitle(t.album)
            .setAlbumArtist(t.albumArtist)
            .setTrackNumber(t.trackNo)
            .setExtras(extras)
        if (artBytes != null) {
            metaBuilder.setArtworkData(artBytes, MediaMetadata.PICTURE_TYPE_FRONT_COVER)
        }
        if (t.coverUrl.isNotBlank()) {
            metaBuilder.setArtworkUri(android.net.Uri.parse(t.coverUrl))
        } else if (t.albumId.isNotBlank()) {
            metaBuilder.setArtworkUri(
                android.content.ContentUris.withAppendedId(
                    android.net.Uri.parse("content://media/external/audio/albumart"),
                    t.albumId.toLongOrNull() ?: -1L
                )
            )
        }
        val meta = metaBuilder.build()
        return MediaItem.Builder()
            .setMediaId(t.id)
            .setUri(t.uri)
            .setMediaMetadata(meta)
            .build()
    }

    /** Raw artwork bytes, cached so repeated builds are free. */
    private fun artworkBytes(t: Track): ByteArray? {
        val key = t.coverUrl.ifBlank { "local:${t.albumId}" }
        if (key.isBlank()) return null
        synchronized(thumbBytesCache) { thumbBytesCache[key] }?.let { return it }
        val bytes = runCatching {
            when {
                t.coverUrl.startsWith("http") ->
                    java.net.URL(t.coverUrl).openConnection().apply {
                        connectTimeout = 3000; readTimeout = 3000
                    }.getInputStream().use { it.readBytes() }
                t.coverUrl.isNotBlank() -> null
                t.albumId.isNotBlank() -> contentResolver.openInputStream(
                    android.content.ContentUris.withAppendedId(
                        android.net.Uri.parse("content://media/external/audio/albumart"),
                        t.albumId.toLongOrNull() ?: -1L
                    )
                )?.use { it.readBytes() }
                else -> null
            }
        }.getOrNull()
        if (bytes != null) synchronized(thumbBytesCache) { thumbBytesCache[key] = bytes }
        return bytes
    }

    private val thumbBytesCache = java.util.LinkedHashMap<String, ByteArray>(16)

    private fun clearNotificationArtCache() {
        synchronized(thumbCache) { thumbCache.clear() }
        synchronized(artworkLoading) { artworkLoading.clear() }
        updateNotification()
    }

    private fun putToBundle(b: android.os.Bundle, k: String, v: Any?) {
        when (v) {
            null -> b.putString(k, null)
            is String -> b.putString(k, v)
            is Int -> b.putInt(k, v)
            is Long -> b.putLong(k, v)
            is Double -> b.putDouble(k, v)
            is Boolean -> b.putBoolean(k, v)
            else -> b.putString(k, v.toString())
        }
    }

    fun playPause() {
        val p = player ?: return
        if (p.isPlaying) p.pause() else {
            if (p.playbackState == Player.STATE_IDLE) p.prepare()
            p.play()
        }
        pushState()
    }

    fun pause() {
        player?.pause()
        pushState()
    }

    fun next() {
        player?.seekToNextMediaItem()
        pushState()
    }

    fun prev() {
        val p = player ?: return
        if (p.currentPosition > 3000) p.seekTo(0) else p.seekToPreviousMediaItem()
        pushState()
    }

    fun seek(ms: Long) {
        player?.seekTo(ms.coerceAtLeast(0))
        pushState()
    }

    fun setVolume(v: Float) {
        player?.volume = v.coerceIn(0f, 1f)
    }

    fun setRepeatMode(mode: Int) {
        player?.repeatMode = when (mode) {
            0 -> Player.REPEAT_MODE_OFF
            1 -> Player.REPEAT_MODE_ONE
            else -> Player.REPEAT_MODE_ALL
        }
    }

    fun setShuffle(on: Boolean) {
        player?.shuffleModeEnabled = on
    }

    fun queueAdd(tracks: List<Track>, playNext: Boolean) {
        val p = player ?: return
        val items = tracks.map { toMediaItem(it) }
        val at = if (playNext) p.currentMediaItemIndex + 1 else p.mediaItemCount
        p.addMediaItems(at, items)
        pushState()
    }

    fun queueMove(from: Int, to: Int) {
        player?.moveMediaItem(from, to)
        pushState()
    }

    fun queueRemove(index: Int) {
        player?.removeMediaItem(index)
        pushState()
    }

    fun queueClear() {
        player?.clearMediaItems()
        pushState()
    }

    fun playAt(index: Int) {
        val p = player ?: return
        p.seekToDefaultPosition(index)
        p.prepare()
        p.play()
        pushState()
    }

    // ---------- audio output routing ----------

    private val audioManager: android.media.AudioManager
        get() = getSystemService(android.content.Context.AUDIO_SERVICE) as android.media.AudioManager

    fun audioDevices(): Map<String, Any?> {
        val am = audioManager
        val out = ArrayList<Map<String, Any?>>()
        val current = am.getDevices(android.media.AudioManager.GET_DEVICES_OUTPUTS).toList()
        for (d in current) {
            val type = when (d.type) {
                android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER,
                android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE -> "speaker"
                android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "earpiece"
                android.media.AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET -> "wired"
                android.media.AudioDeviceInfo.TYPE_USB_HEADSET,
                android.media.AudioDeviceInfo.TYPE_USB_DEVICE,
                android.media.AudioDeviceInfo.TYPE_USB_ACCESSORY -> "usb"
                android.media.AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
                android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                android.media.AudioDeviceInfo.TYPE_BLE_HEADSET,
                android.media.AudioDeviceInfo.TYPE_BLE_SPEAKER -> "bluetooth"
                android.media.AudioDeviceInfo.TYPE_HEARING_AID,
                android.media.AudioDeviceInfo.TYPE_BLE_HEARING_AID -> "hearing_aid"
                android.media.AudioDeviceInfo.TYPE_AUX_LINE -> "aux"
                android.media.AudioDeviceInfo.TYPE_HDMI,
                android.media.AudioDeviceInfo.TYPE_HDMI_ARC,
                android.media.AudioDeviceInfo.TYPE_HDMI_EARC -> "hdmi"
                else -> "other"
            }
            // Duplicate entries (same type + product) only confuse the picker.
            val name = (d.productName?.toString() ?: "").trim()
            if (out.any { it["type"] == type && it["name"] == name }) continue
            out.add(mapOf("id" to d.id, "type" to type, "name" to name))
        }
        // Most specific first: external outputs above the built-in ones.
        val rank = mapOf(
            "bluetooth" to 0, "usb" to 1, "wired" to 2, "hdmi" to 3,
            "hearing_aid" to 4, "aux" to 5, "other" to 6, "speaker" to 7, "earpiece" to 8,
        )
        out.sortBy { rank[it["type"]] ?: 9 }
        return mapOf(
            "devices" to out,
            "selectedId" to selectedDeviceId,
            "sessionId" to (player?.audioSessionId ?: -1),
        )
    }

    fun selectAudioDevice(deviceId: Int) {
        val p = player ?: return
        val target: android.media.AudioDeviceInfo? =
            if (deviceId <= 0) {
                null
            } else {
                audioManager.getDevices(android.media.AudioManager.GET_DEVICES_OUTPUTS)
                    .firstOrNull { it.id == deviceId }
            }
        if (target == null && deviceId > 0) return // device vanished; keep current route

        val wasPlaying = p.isPlaying
        val position = p.currentPosition
        val volume = p.volume

        // Re-routing tears down the AudioTrack; pausing first avoids the renderer
        // getting stuck in a "playing but silent" state on some devices.
        if (wasPlaying) p.pause()

        selectedDeviceId = if (deviceId <= 0) 0 else target!!.id
        runCatching { p.setPreferredAudioDevice(target) }

        main.postDelayed({
            val pl = player ?: return@postDelayed
            // EQ rebinding on a new AudioTrack/session is handled by the
            // listener's onAudioSessionIdChanged callback.
            pl.volume = volume
            pl.seekTo(position)
            if (wasPlaying) pl.play()
            pushState()
            // Self-heal: if playback claims to run but the clock never moves,
            // force a full re-prepare on the new route.
            main.postDelayed({
                val p2 = player ?: return@postDelayed
                if (wasPlaying && p2.isPlaying && p2.currentPosition == position) {
                    p2.prepare()
                    p2.seekTo(position)
                    p2.play()
                }
            }, 900)
        }, 220)
    }

    private fun rebindEqualizer() {
        val wasEnabled = eqEnabled
        val saved = HashMap(eqLevels)
        runCatching { equalizer?.release() }
        equalizer = null
        eqLevels.clear()
        if (!eqAvailable()) {
            // No usable audio session/effect: don't leave the UI claiming EQ
            // is on when it cannot actually process audio.
            if (eqEnabled) {
                eqEnabled = false
                pushState()
            }
            return
        }
        val eq = equalizer ?: return
        eqLevels.putAll(saved)
        for ((band, level) in saved) {
            runCatching { eq.setBandLevel(band.toShort(), level.toShort()) }
        }
        eq.enabled = wasEnabled
    }

    // ---------- equalizer ----------

    fun eqAvailable(): Boolean {
        if (equalizer != null) return true
        val p = player ?: return false
        return try {
            val eq = Equalizer(0, p.audioSessionId)
            equalizer = eq
            true
        } catch (t: Throwable) {
            false
        }
    }

    fun eqInfo(): Map<String, Any?> {
        if (!eqAvailable()) return mapOf("available" to false)
        val eq = equalizer ?: return mapOf("available" to false)
        val numBands = eq.numberOfBands.toInt()
        val range = eq.bandLevelRange
        val bands = ArrayList<Map<String, Any?>>(numBands)
        for (i in 0 until numBands) {
            bands.add(
                mapOf(
                    "index" to i,
                    "center" to eq.getCenterFreq(i.toShort()),
                    "level" to (eqLevels[i] ?: 0),
                    "min" to range[0].toInt(),
                    "max" to range[1].toInt(),
                )
            )
        }
        val presets = ArrayList<Map<String, Any?>>()
        for (i in 0 until eq.numberOfPresets) {
            presets.add(mapOf("name" to eq.getPresetName(i.toShort()), "index" to i))
        }
        return mapOf(
            "available" to true,
            "enabled" to eqEnabled,
            "bands" to bands,
            "presets" to presets,
            "currentPreset" to eq.currentPreset.toInt(),
        )
    }

    fun eqSetEnabled(enabled: Boolean) {
        if (!eqAvailable()) return
        eqEnabled = enabled
        runCatching { equalizer?.enabled = enabled }
        pushState()
    }

    fun eqSetBand(index: Int, level: Int) {
        if (!eqAvailable()) return
        val eq = equalizer ?: return
        val range = eq.bandLevelRange
        val clamped = level.coerceIn(range[0].toInt(), range[1].toInt())
        eqLevels[index] = clamped
        runCatching { eq.setBandLevel(index.toShort(), clamped.toShort()) }
    }

    fun eqSetPreset(index: Int) {
        if (!eqAvailable()) return
        val eq = equalizer ?: return
        runCatching { eq.usePreset(index.toShort()) }
        for (i in 0 until eq.numberOfBands.toInt()) {
            eqLevels[i] = eq.getBandLevel(i.toShort()).toInt()
        }
    }

    // ---------- sleep timer ----------

    fun sleepSet(minutes: Int, fade: Boolean) {
        sleepDeadline = if (minutes <= 0) 0L else SystemClock.elapsedRealtime() + minutes * 60_000L
        sleepFade = fade
        pushState()
    }

    private fun stopForSleep() {
        sleepDeadline = 0L
        val p = player ?: return
        if (sleepFade) {
            fadeOut(p, 15)
        } else {
            p.pause()
        }
        pushState()
    }

    private fun fadeOut(p: ExoPlayer, steps: Int) {
        val start = p.volume
        var i = 0
        val run = object : Runnable {
            override fun run() {
                i++
                p.volume = (start * (1f - i / steps.toFloat())).coerceIn(0f, 1f)
                if (i < steps) {
                    main.postDelayed(this, 250)
                } else {
                    p.pause()
                    p.volume = start
                }
            }
        }
        main.post(run)
    }
}
