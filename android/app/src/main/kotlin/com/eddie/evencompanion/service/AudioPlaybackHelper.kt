package com.eddie.evencompanion.service

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaDataSource
import android.media.MediaPlayer
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * In-memory WAV / MP3 playback bridge for Office hub `/v1/voice/speak` audio.
 *
 * Uses Android's [MediaPlayer] with an in-memory [MediaDataSource] (minSdk 24),
 * so spoken audio bytes never touch disk. Supports immediate barge-in stop via
 * `stopAudio`, resolving any in-flight `playAudio` call with `false`.
 */
object AudioPlaybackHelper {
    private const val TAG = "G1Audio"
    private const val CHANNEL = "method.audio"

    private val main = Handler(Looper.getMainLooper())
    private val lock = Any()

    @Volatile
    private var appContext: Context? = null
    private var player: MediaPlayer? = null
    private var activeResult: MethodChannel.Result? = null
    private var activeRequestId: Int = 0
    private var focusRequest: AudioFocusRequest? = null

    fun attach(context: Context, messenger: BinaryMessenger) {
        appContext = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(::onMethodCall)
    }

    private fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "playAudio" -> {
                val bytes = call.argument<ByteArray>("bytes")
                val mimeType = call.argument<String>("mimeType") ?: "audio/wav"
                val requestId = call.argument<Int>("requestId") ?: 0
                if (bytes == null || bytes.isEmpty()) {
                    result.success(false)
                    return
                }
                playBytes(bytes, mimeType, requestId, result)
            }
            "stopAudio" -> {
                stopPlayback()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun playBytes(
        bytes: ByteArray,
        mimeType: String,
        requestId: Int,
        result: MethodChannel.Result,
    ) {
        stopPlayback()

        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ASSISTANT)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()

        requestAudioFocus(attrs)

        val dataSource = ByteArrayMediaDataSource(bytes)
        val mp = MediaPlayer()
        synchronized(lock) {
            player = mp
            activeResult = result
            activeRequestId = requestId
        }

        try {
            mp.setAudioAttributes(attrs)
            mp.setDataSource(dataSource)
            mp.setOnCompletionListener {
                Log.i(TAG, "playback complete id=$requestId bytes=${bytes.size} type=$mimeType")
                finishPlayback(requestId, completed = true)
            }
            mp.setOnErrorListener { _, what, extra ->
                Log.w(TAG, "playback error id=$requestId what=$what extra=$extra type=$mimeType")
                finishPlayback(requestId, completed = false)
                true
            }
            mp.setOnPreparedListener { prepared ->
                val stillActive = synchronized(lock) { player === prepared && activeRequestId == requestId }
                if (!stillActive) {
                    runCatching { prepared.release() }
                    return@setOnPreparedListener
                }
                Log.i(TAG, "playback started id=$requestId bytes=${bytes.size} durationMs=${prepared.duration} type=$mimeType")
                prepared.start()
            }
            mp.prepareAsync()
        } catch (e: Exception) {
            Log.w(TAG, "playback setup failed id=$requestId type=$mimeType: ${e.message}")
            finishPlayback(requestId, completed = false)
        }
    }

    fun stopPlayback() {
        val toRelease: MediaPlayer?
        val pendingResult: MethodChannel.Result?
        synchronized(lock) {
            toRelease = player
            player = null
            pendingResult = activeResult
            activeResult = null
            activeRequestId = 0
        }
        releasePlayer(toRelease)
        abandonAudioFocus()
        if (pendingResult != null) {
            main.post { runCatching { pendingResult.success(false) } }
        }
    }

    private fun finishPlayback(requestId: Int, completed: Boolean) {
        val toRelease: MediaPlayer?
        val pendingResult: MethodChannel.Result?
        synchronized(lock) {
            if (activeRequestId != requestId) {
                return
            }
            toRelease = player
            player = null
            pendingResult = activeResult
            activeResult = null
            activeRequestId = 0
        }
        releasePlayer(toRelease)
        abandonAudioFocus()
        if (pendingResult != null) {
            main.post { runCatching { pendingResult.success(completed) } }
        }
    }

    private fun releasePlayer(mp: MediaPlayer?) {
        if (mp == null) return
        runCatching {
            if (mp.isPlaying) mp.stop()
        }
        runCatching { mp.reset() }
        runCatching { mp.release() }
    }

    private fun requestAudioFocus(attrs: AudioAttributes) {
        val ctx = appContext ?: return
        val audioManager = ctx.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                .setAudioAttributes(attrs)
                .build()
            focusRequest = req
            runCatching { audioManager.requestAudioFocus(req) }
        }
    }

    private fun abandonAudioFocus() {
        val ctx = appContext ?: return
        val audioManager = ctx.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val req = focusRequest ?: return
            focusRequest = null
            runCatching { audioManager.abandonAudioFocusRequest(req) }
        }
    }

    private class ByteArrayMediaDataSource(private val data: ByteArray) : MediaDataSource() {
        override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
            if (position >= data.size) return -1
            val remaining = data.size - position.toInt()
            val count = minOf(size, remaining)
            System.arraycopy(data, position.toInt(), buffer, offset, count)
            return count
        }

        override fun getSize(): Long = data.size.toLong()

        override fun close() {}
    }
}
