package com.eddie.evencompanion.service

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.eddie.evencompanion.bluetooth.BleChannelHelper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Debug-only adb bridge for end-to-end Office hub verification on device:
 *
 *   adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.OFFICE_ASK \
 *     --es cmd <whoami|voices|ask|ask_wav|speak|cancel|reset|set_url> \
 *     [--es text "..."] [--es mode voice|text] [--es wav /path/to.wav] \
 *     [--es target phone|chat|quickask] [--ez glasses true|false] \
 *     [--ez speak true|false] [--es url https://...]
 *
 * Logs under `adb logcat -s G1Office`. Never registered in release builds.
 */
object AssistantDebugBridge {
    const val TAG = "G1Office"
    const val METHOD_CHANNEL = "method.assistant_debug"
    private const val ACTION_DEBUG = "com.eddie.evencompanion.OFFICE_ASK"

    private val main = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var debugRegistered = false

    fun attach(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, METHOD_CHANNEL)
        main.post { channel = ch }
    }

    fun registerDebugReceiver(activity: Activity) {
        val debuggable = (activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        if (!debuggable || debugRegistered) return

        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                val cmd = intent.getStringExtra("cmd") ?: return
                val args = mutableMapOf<String, Any>(
                    "cmd" to cmd,
                )
                intent.getStringExtra("text")?.let { args["text"] = it }
                intent.getStringExtra("mode")?.let { args["mode"] = it }
                intent.getStringExtra("wav")?.let { args["wav"] = it }
                intent.getStringExtra("target")?.let { args["target"] = it }
                intent.getStringExtra("url")?.let { args["url"] = it }
                if (intent.hasExtra("glasses")) {
                    args["glasses"] = intent.getBooleanExtra("glasses", false)
                }
                if (intent.hasExtra("speak")) {
                    args["speak"] = intent.getBooleanExtra("speak", false)
                }
                Log.i(TAG, "dispatch cmd=$cmd target=${args["target"] ?: "phone"}")
                main.post {
                    val ch = channel
                    if (ch == null || !BleChannelHelper.engineAlive) {
                        Log.w(TAG, "dropped cmd=$cmd: flutter engine not active")
                        return@post
                    }
                    ch.invokeMethod("command", args, object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            Log.i(TAG, "result cmd=$cmd -> $result")
                        }

                        override fun error(code: String, message: String?, details: Any?) {
                            Log.w(TAG, "error cmd=$cmd -> $code: $message")
                        }

                        override fun notImplemented() {
                            Log.w(TAG, "notImplemented cmd=$cmd")
                        }
                    })
                }
            }
        }

        val filter = IntentFilter(ACTION_DEBUG)
        val ctx = activity.applicationContext
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ctx.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            ctx.registerReceiver(receiver, filter)
        }
        debugRegistered = true
        Log.i(TAG, "OFFICE_ASK debug receiver registered")
    }
}
