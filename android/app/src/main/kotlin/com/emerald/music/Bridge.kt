package com.emerald.music

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.CopyOnWriteArrayList

object Bridge {
    @Volatile
    var service: MusicService? = null

    // Multiple FlutterEngines can coexist while an old UI is torn down and a
    // new one starts. A single nullable sink let the old engine's onCancel
    // null out the new engine's listener, so every event was dropped while
    // ExoPlayer kept playing — "shows paused but sound keeps coming".
    private val sinks = CopyOnWriteArrayList<EventChannel.EventSink>()

    private val main = Handler(Looper.getMainLooper())

    fun addSink(s: EventChannel.EventSink) {
        if (!sinks.contains(s)) sinks.add(s)
    }

    fun removeSink(s: EventChannel.EventSink) {
        sinks.remove(s)
    }

    fun emit(event: Map<String, Any?>) {
        main.post {
            val dead = mutableListOf<EventChannel.EventSink>()
            for (s in sinks) {
                try {
                    s.success(event)
                } catch (_: Throwable) {
                    dead.add(s)
                }
            }
            sinks.removeAll(dead)
        }
    }
}
