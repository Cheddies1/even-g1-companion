package com.eddie.evencompanion.t3

import android.util.Log
import java.io.BufferedReader
import java.io.IOException
import java.io.InputStreamReader
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder

/**
 * One long-lived connection to t3-relay: fetch the attention snapshot, then
 * follow the event stream from its cursor. On any drop it reconnects with
 * backoff and resumes from the last applied cursor; HTTP 410 (cursor too old)
 * falls back to a fresh snapshot.
 *
 * Runs on its own thread with no Flutter engine dependency, so it keeps
 * working after the app is swiped from recents.
 */
class T3RelayClient(
    private val baseUrl: () -> String,
    initialCursor: String?,
    private val listener: Listener,
) {
    interface Listener {
        fun onSnapshot(snapshot: AttentionSnapshot)
        /** Called after the event is applied; persist [cursor] here. */
        fun onEvent(event: RelayEvent, cursor: String?)
        fun onConnection(connected: Boolean, detail: String)
    }

    private class Gone : IOException("cursor expired (410)")

    @Volatile private var running = false
    @Volatile private var cursor: String? = initialCursor
    @Volatile private var active: HttpURLConnection? = null
    private var thread: Thread? = null
    private val lock = Object()

    fun start() {
        if (running) return
        running = true
        thread = Thread(::loop, "t3-relay").apply { isDaemon = true; start() }
    }

    fun stop() {
        running = false
        active?.disconnect()
        thread?.interrupt()
        thread = null
    }

    /** A new network came up: drop the (likely dead) socket and retry now. */
    fun reconnectNow() {
        active?.disconnect()
        synchronized(lock) { lock.notifyAll() }
    }

    fun resetCursor() {
        cursor = null
        reconnectNow()
    }

    private fun loop() {
        var backoffMs = INITIAL_BACKOFF_MS
        while (running) {
            try {
                if (cursor == null) snapshot()
                stream { backoffMs = INITIAL_BACKOFF_MS }
                listener.onConnection(false, "stream ended")
            } catch (e: Gone) {
                Log.i(TAG, "cursor $cursor expired; refetching snapshot")
                cursor = null
                continue
            } catch (e: Exception) {
                if (!running) break
                Log.w(TAG, "relay connection failed: ${e.javaClass.simpleName}: ${e.message}")
                listener.onConnection(false, e.message ?: e.javaClass.simpleName)
            }
            if (!running) break
            synchronized(lock) {
                try { lock.wait(backoffMs) } catch (_: InterruptedException) { }
            }
            backoffMs = (backoffMs * 2).coerceAtMost(MAX_BACKOFF_MS)
        }
        Log.i(TAG, "relay client stopped")
    }

    private fun open(path: String, accept: String, readTimeoutMs: Int): HttpURLConnection {
        val conn = URL(baseUrl().trimEnd('/') + path).openConnection() as HttpURLConnection
        conn.connectTimeout = CONNECT_TIMEOUT_MS
        conn.readTimeout = readTimeoutMs
        conn.setRequestProperty("Accept", accept)
        conn.useCaches = false
        active = conn
        val code = conn.responseCode
        if (code == 410) { conn.disconnect(); throw Gone() }
        if (code !in 200..299) { conn.disconnect(); throw IOException("HTTP $code on $path") }
        return conn
    }

    private fun snapshot() {
        val conn = open("/v1/attention", "application/json", SNAPSHOT_READ_TIMEOUT_MS)
        val body = try { conn.inputStream.bufferedReader().use { it.readText() } } finally { conn.disconnect() }
        val snap = RelayJson.parseSnapshot(body)
        cursor = snap.cursor
        listener.onSnapshot(snap)
        Log.i(TAG, "snapshot: ${snap.items.size} item(s), cursor ${snap.cursor}")
    }

    private fun stream(onFirstByte: () -> Unit) {
        val after = cursor?.let { "?after=" + URLEncoder.encode(it, "UTF-8") } ?: ""
        val conn = open("/v1/events$after", "text/event-stream", STREAM_READ_TIMEOUT_MS)
        listener.onConnection(true, "connected")
        onFirstByte()
        val parser = SseLineParser()
        try {
            BufferedReader(InputStreamReader(conn.inputStream, Charsets.UTF_8)).use { reader ->
                while (running) {
                    val line = reader.readLine() ?: break
                    val msg = parser.feed(line) ?: continue
                    val event = RelayJson.parseEvent(msg.data, msg.id)
                    if (event == null) {
                        Log.w(TAG, "unparseable event: ${msg.data.take(200)}")
                        continue
                    }
                    event.seq?.let { cursor = it }
                    listener.onEvent(event, cursor)
                }
            }
        } finally {
            conn.disconnect()
            if (active === conn) active = null
        }
    }

    companion object {
        private const val TAG = "G1T3"
        private const val CONNECT_TIMEOUT_MS = 15_000
        private const val SNAPSHOT_READ_TIMEOUT_MS = 20_000
        // The relay sends a heartbeat at least every 25 s; three missed ones means a dead socket.
        private const val STREAM_READ_TIMEOUT_MS = 75_000
        private const val INITIAL_BACKOFF_MS = 2_000L
        private const val MAX_BACKOFF_MS = 60_000L
    }
}
