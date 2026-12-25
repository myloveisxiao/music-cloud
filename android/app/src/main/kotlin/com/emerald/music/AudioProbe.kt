package com.emerald.music

import java.io.InputStream
import kotlin.math.pow

/**
 * Light-weight audio header probe. Reads at most 64 KB per file and extracts
 * sample rate / bit depth / channels from the header without decoding audio.
 *
 * The header is copied into one byte array first so every parser works with
 * absolute file offsets. Parsing directly off a live InputStream caused the
 * WAV / AIFF / ID3-tagged MP3 branches to read from the wrong offset.
 */
object AudioProbe {

    data class Info(
        val sampleRate: Int,
        val bitDepth: Int,
        val channels: Int,
        val bitrate: Int,
        val codec: String,
    ) {
        val lossless: Boolean
            get() = codec == "FLAC" || codec == "ALAC" || codec == "WAV" ||
                codec == "AIFF" || codec == "DSD" || codec == "APE"

        val label: String
            get() {
                if (sampleRate <= 0) return ""
                val khz = String.format("%.1f", sampleRate / 1000.0)
                val base = if (bitDepth > 0) khz + "kHz/" + bitDepth + "bit" else khz + "kHz"
                return if (sampleRate > 48000 || bitDepth > 16) base + " Hi-Res" else base
            }
    }

    private const val HEADER_BYTES = 64 * 1024

    fun probe(ext: String, open: () -> InputStream?): Info {
        val e = ext.lowercase()
        return try {
            val input = open() ?: return unknown(e)
            input.use { stream ->
                val head = ByteArray(HEADER_BYTES)
                val n = readFully(stream, head, 0, head.size)
                if (n < 4) return unknown(e)
                val buf = head.copyOf(n)
                when {
                    buf.startsWith("fLaC") -> parseFlac(buf, e)
                    buf.startsWith("RIFF") -> parseWav(buf, e)
                    buf.startsWith("FORM") -> parseAiff(buf, e)
                    buf.startsWith("ID3") -> parseMp3(buf, stream, e)
                    hasFrameSync(buf, 0) -> parseMp3Frame(buf, 0, e)
                    buf.startsWith("OggS") -> Info(0, 0, 0, 0, "OGG")
                    buf.startsWith("MAC ") -> Info(0, 0, 0, 0, "APE")
                    else -> unknown(e)
                }
            }
        } catch (_: Throwable) {
            unknown(e)
        }
    }

    private fun unknown(e: String): Info = when (e) {
        "flac" -> Info(0, 0, 0, 0, "FLAC")
        "wav" -> Info(0, 0, 0, 0, "WAV")
        "aif", "aiff" -> Info(0, 0, 0, 0, "AIFF")
        "m4a", "alac" -> Info(0, 0, 0, 0, "ALAC")
        "mp3" -> Info(0, 0, 0, 0, "MP3")
        "dsf", "dff" -> Info(0, 0, 0, 0, "DSD")
        else -> Info(0, 0, 0, 0, e.uppercase())
    }

    private fun ByteArray.startsWith(s: String): Boolean {
        if (size < s.length) return false
        for (i in s.indices) if (this[i] != s[i].code.toByte()) return false
        return true
    }

    private fun readFully(input: InputStream, buf: ByteArray, off: Int, len: Int): Int {
        var total = 0
        while (total < len) {
            val n = input.read(buf, off + total, len - total)
            if (n <= 0) break
            total += n
        }
        return total
    }

    private fun le16(b: ByteArray, o: Int): Int =
        ((b[o].toInt() and 0xFF) or ((b[o + 1].toInt() and 0xFF) shl 8))

    private fun be16(b: ByteArray, o: Int): Int =
        (((b[o].toInt() and 0xFF) shl 8) or (b[o + 1].toInt() and 0xFF))

    private fun le32(b: ByteArray, o: Int): Long =
        (b[o].toLong() and 0xFF) or ((b[o + 1].toLong() and 0xFF) shl 8) or
            ((b[o + 2].toLong() and 0xFF) shl 16) or ((b[o + 3].toLong() and 0xFF) shl 24)

    private fun parseWav(b: ByteArray, e: String): Info {
        var o = 12
        var guard = 0
        while (o + 8 <= b.size && guard++ < 64) {
            val id = String(b, o, 4, Charsets.US_ASCII)
            val size = le32(b, o + 4).toInt()
            if (id == "fmt " && o + 24 <= b.size) {
                val channels = le16(b, o + 10)
                val rate = le32(b, o + 12).toInt()
                val bits = le16(b, o + 22)
                if (rate > 0 && channels > 0) return Info(rate, bits, channels, 0, "WAV")
            }
            val next = o + 8 + size + (size and 1)
            if (next <= o || next > b.size) break
            o = next
        }
        return unknown(e)
    }

    private fun parseAiff(b: ByteArray, e: String): Info {
        var o = 12
        var guard = 0
        while (o + 8 <= b.size && guard++ < 64) {
            val id = String(b, o, 4, Charsets.US_ASCII)
            val size = ((b[o + 4].toLong() and 0xFF) shl 24) or
                ((b[o + 5].toLong() and 0xFF) shl 16) or
                ((b[o + 6].toLong() and 0xFF) shl 8) or (b[o + 7].toLong() and 0xFF)
            if (id == "COMM" && o + 26 <= b.size) {
                val channels = be16(b, o + 8)
                val bits = be16(b, o + 14)
                // 80-bit extended float: 2-byte exponent + 8-byte mantissa.
                val exp = be16(b, o + 18)
                var mant = 0.0
                for (i in 0 until 8) mant = mant * 256.0 + (b[o + 20 + i].toInt() and 0xFF)
                val rate = (mant * 2.0.pow(exp - 16383 - 63)).toInt()
                if (rate > 0 && channels > 0) return Info(rate, bits, channels, 0, "AIFF")
            }
            val next = o + 8 + size.toInt() + (size.toInt() and 1)
            if (next <= o || next > b.size) break
            o = next
        }
        return unknown(e)
    }

    private fun parseFlac(b: ByteArray, e: String): Info {
        if (b.size < 8 + 14) return unknown(e)
        if ((b[4].toInt() and 0x7F) != 0) return unknown(e)
        val p = 8 // absolute offset of STREAMINFO payload
        val v1 = ((b[p + 10].toInt() and 0xFF) shl 16) or
            ((b[p + 11].toInt() and 0xFF) shl 8) or (b[p + 12].toInt() and 0xFF)
        val sampleRate = (v1 ushr 4) and 0xFFFFF
        val channels = (((v1 and 0x0F) ushr 1) + 1)
        val bits = ((((v1 and 0x01) shl 4) or ((b[p + 13].toInt() and 0xFF) ushr 4)) + 1)
        return if (sampleRate > 0) Info(sampleRate, bits, channels, 0, "FLAC") else unknown(e)
    }

    private fun hasFrameSync(b: ByteArray, i: Int): Boolean =
        i + 1 < b.size && b[i] == 0xFF.toByte() && (b[i + 1].toInt() and 0xE0) == 0xE0

    private fun parseMp3(head: ByteArray, stream: InputStream, e: String): Info {
        val tagSize = ((head[6].toInt() and 0x7F) shl 21) or
            ((head[7].toInt() and 0x7F) shl 14) or
            ((head[8].toInt() and 0x7F) shl 7) or (head[9].toInt() and 0x7F)
        var remaining = tagSize + 10 - head.size
        while (remaining > 0) {
            val n = stream.skip(remaining.toLong())
            if (n <= 0) break
            remaining -= n.toInt()
        }
        val frame = ByteArray(4096)
        val n = readFully(stream, frame, 0, frame.size)
        if (n < 4) return unknown(e)
        for (i in 0 until n - 1) {
            if (hasFrameSync(frame, i)) return parseMp3Frame(frame, i, e)
        }
        return unknown(e)
    }

    private fun parseMp3Frame(b: ByteArray, i: Int, e: String): Info {
        val h = ((b[i + 2].toInt() and 0xFF) shl 8) or (b[i + 3].toInt() and 0xFF)
        val version = (h ushr 11) and 0x03
        if (version == 1) return unknown(e)
        val rates = intArrayOf(44100, 48000, 32000)
        val idx = (h ushr 10) and 0x03
        var rate = if (idx < 3) rates[idx] else 44100
        if (version == 2) rate /= 2
        if (version == 0) rate /= 4
        return Info(rate, 16, 2, 0, "MP3")
    }
}
