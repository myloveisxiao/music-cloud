package com.emerald.music

import android.content.ContentUris
import android.content.Context
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentHashMap

object MediaStoreScanner {

    private val artCache = ConcurrentHashMap<String, ByteArray>()
    private val probeCache = ConcurrentHashMap<String, AudioProbe.Info>()
    private const val MAX_ART_BYTES = 2_000_000

    private val AUDIO_EXT = setOf(
        "mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "wma", "aiff", "aif",
        "alac", "dsf", "dff", "ape", "mka", "mp2", "amr", "mid", "midi",
    )

    /**
     * @param folders user-selected folders. Accepts absolute paths; on Android 10+
     * they are matched against MediaStore.RELATIVE_PATH, on older devices against
     * the DATA path. Empty means "everything MediaStore knows".
     */
    fun scan(context: Context, folders: List<String> = emptyList()): List<Track> {
        val results = ArrayList<Track>(512)
        val collection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL)
        } else {
            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        }
        val hasRelativePath = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
        val projection = mutableListOf(
            MediaStore.Audio.Media._ID,
            MediaStore.Audio.Media.TITLE,
            MediaStore.Audio.Media.ARTIST,
            MediaStore.Audio.Media.ALBUM,
            MediaStore.Audio.Media.ALBUM_ID,
            MediaStore.Audio.Media.ALBUM_ARTIST,
            MediaStore.Audio.Media.DURATION,
            MediaStore.Audio.Media.TRACK,
            MediaStore.Audio.Media.DISC_NUMBER,
            MediaStore.Audio.Media.YEAR,
            MediaStore.Audio.Media.DATA,
            MediaStore.Audio.Media.DISPLAY_NAME,
            MediaStore.Audio.Media.SIZE,
            MediaStore.Audio.Media.DATE_ADDED,
        )
        if (hasRelativePath) projection.add(MediaStore.Audio.Media.RELATIVE_PATH)

        val selection = MediaStore.Audio.Media.IS_MUSIC + " != 0 AND " +
            MediaStore.Audio.Media.DURATION + " > 5000"

        context.contentResolver.query(
            collection, projection.toTypedArray(), selection, null, null
        )?.use { c ->
            val idIdx = c.getColumnIndexOrThrow(MediaStore.Audio.Media._ID)
            val titleIdx = c.getColumnIndexOrThrow(MediaStore.Audio.Media.TITLE)
            val artistIdx = c.getColumnIndexOrThrow(MediaStore.Audio.Media.ARTIST)
            val albumIdx = c.getColumnIndexOrThrow(MediaStore.Audio.Media.ALBUM)
            val albumIdIdx = c.getColumnIndex(MediaStore.Audio.Media.ALBUM_ID)
            val albumArtistIdx = c.getColumnIndex(MediaStore.Audio.Media.ALBUM_ARTIST)
            val durIdx = c.getColumnIndex(MediaStore.Audio.Media.DURATION)
            val trackIdx = c.getColumnIndex(MediaStore.Audio.Media.TRACK)
            val discIdx = c.getColumnIndex(MediaStore.Audio.Media.DISC_NUMBER)
            val yearIdx = c.getColumnIndex(MediaStore.Audio.Media.YEAR)
            val dataIdx = c.getColumnIndex(MediaStore.Audio.Media.DATA)
            val nameIdx = c.getColumnIndexOrThrow(MediaStore.Audio.Media.DISPLAY_NAME)
            val sizeIdx = c.getColumnIndex(MediaStore.Audio.Media.SIZE)
            val addedIdx = c.getColumnIndex(MediaStore.Audio.Media.DATE_ADDED)
            val relativeIdx = if (hasRelativePath) {
                c.getColumnIndex(MediaStore.Audio.Media.RELATIVE_PATH)
            } else -1

            val normalizedFolders = folders.map(::normalizeFolder).filter { it.isNotEmpty() }

            while (c.moveToNext()) {
                val data = if (dataIdx >= 0) c.getString(dataIdx) ?: "" else ""
                val relative = if (relativeIdx >= 0) c.getString(relativeIdx) ?: "" else ""
                if (normalizedFolders.isNotEmpty() &&
                    !matchesFolder(relative, data, normalizedFolders)
                ) continue

                val displayName = c.getString(nameIdx) ?: data.substringAfterLast('/')
                val ext = displayName.substringAfterLast('.', "").lowercase()
                if (ext.isNotEmpty() && ext !in AUDIO_EXT) continue

                val id = c.getLong(idIdx)
                val mediaUri = ContentUris.withAppendedId(collection, id)
                val size = if (sizeIdx >= 0) c.getLong(sizeIdx) else 0L
                val albumId = if (albumIdIdx >= 0) c.getLong(albumIdIdx) else 0L
                val rawTrack = if (trackIdx >= 0) c.getInt(trackIdx) else 0
                val title = (c.getString(titleIdx) ?: "").let {
                    val t = it.trim()
                    if (t.isBlank() || t == "<unknown>" || t == "0") {
                        displayName.substringBeforeLast('.').trim().ifBlank { "未知歌曲" }
                    } else t
                }
                val artist = (c.getString(artistIdx) ?: "").let {
                    val a = it.trim()
                    if (a.isBlank() || a == "<unknown>" || a == "0") "未知艺术家" else a
                }
                val album = (c.getString(albumIdx) ?: "").let {
                    val a = it.trim()
                    if (a.isBlank() || a == "<unknown>" || a == "0") "未知专辑" else a
                }
                val albumArtist = if (albumArtistIdx >= 0) c.getString(albumArtistIdx) ?: "" else ""

                // Scoped storage: never open shared media via File(path). Always go
                // through the MediaStore content Uri we just queried.
                val probeKey = mediaUri.toString() + ":" + size
                val info = probeCache.getOrPut(probeKey) {
                    AudioProbe.probe(ext) {
                        runCatching { context.contentResolver.openInputStream(mediaUri) }.getOrNull()
                    }
                }

                results.add(
                    Track(
                        id = id.toString(),
                        uri = mediaUri.toString(),
                        title = title,
                        artist = artist,
                        album = album,
                        albumId = if (albumId > 0) albumId.toString() else "",
                        albumArtist = albumArtist.ifBlank { artist },
                        durationMs = if (durIdx >= 0) c.getLong(durIdx) else 0L,
                        trackNo = if (rawTrack > 1000) rawTrack % 1000 else rawTrack,
                        discNo = if (discIdx >= 0) c.getInt(discIdx) else 0,
                        year = if (yearIdx >= 0) c.getInt(yearIdx) else 0,
                        genre = "",
                        folder = data.substringBeforeLast('/', ""),
                        fileName = displayName,
                        size = size,
                        dateAdded = if (addedIdx >= 0) c.getLong(addedIdx) * 1000 else 0L,
                        sampleRate = info.sampleRate,
                        bitDepth = info.bitDepth,
                        bitrate = info.bitrate,
                        channels = info.channels,
                        codec = info.codec,
                    )
                )
            }
        }
        results.sortWith(compareBy({ it.album.lowercase() }, { it.discNo }, { it.trackNo }, { it.title.lowercase() }))
        return results
    }

    /** Bounded read: do not call readBytes() before checking the size limit. */
    fun albumArt(context: Context, albumId: String): ByteArray? {
        if (albumId.isEmpty()) return null
        artCache[albumId]?.let { return it }
        val id = albumId.toLongOrNull() ?: return null
        val uri: Uri = ContentUris.withAppendedId(
            Uri.parse("content://media/external/audio/albumart"), id
        )
        val bytes = runCatching {
            context.contentResolver.openInputStream(uri)?.use { input ->
                val out = ByteArrayOutputStream()
                val buffer = ByteArray(8 * 1024)
                var total = 0
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    if (total + n > MAX_ART_BYTES) return null
                    out.write(buffer, 0, n)
                    total += n
                }
                out.toByteArray()
            }
        }.getOrNull() ?: return null
        if (bytes.isEmpty()) return null
        artCache[albumId] = bytes
        return bytes
    }

    fun clearArtCache() = artCache.clear()

    private fun normalizeFolder(folder: String): String {
        var s = folder.trim().replace('\\', '/').trimEnd('/')
        for (prefix in arrayOf("/storage/emulated/0/", "/storage/emulated/0", "/storage/")) {
            if (s.startsWith(prefix, ignoreCase = true)) {
                s = s.substring(prefix.length)
                break
            }
        }
        return s.trim('/').lowercase()
    }

    private fun matchesFolder(relative: String, data: String, folders: List<String>): Boolean {
        if (folders.isEmpty()) return true
        val rel = relative.trim('/').lowercase()
        val dir = data.substringBeforeLast('/', "").lowercase()
        return folders.any { f ->
            rel.startsWith(f) || dir == f || dir.endsWith("/$f") || dir.contains("/$f/")
        }
    }
}
