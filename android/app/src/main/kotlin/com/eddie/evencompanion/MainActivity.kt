package com.eddie.evencompanion

import android.os.Bundle
import android.util.Log
import com.eddie.evencompanion.bluetooth.BleChannelHelper
import com.eddie.evencompanion.bluetooth.BleManager
import com.eddie.evencompanion.bluetooth.BleMethodChannel
import com.eddie.evencompanion.bluetooth.BlePermissionUtil
import com.eddie.evencompanion.cpp.Cpp
import com.eddie.evencompanion.service.CompanionForegroundService
import com.eddie.evencompanion.service.GpsTraceService
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel

class MainActivity: FlutterActivity(), EventChannel.StreamHandler {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Cpp.init()
        BleManager.instance.initBluetooth(this)
        BlePermissionUtil.ensureNotificationPermission(this)
        GpsTraceService.registerDebugReceiver(this)
        com.eddie.evencompanion.service.NavBridge.registerDebugReceiver(this)
        com.eddie.evencompanion.service.RegionSync.registerDebugReceiver(this)
        com.eddie.evencompanion.watch.WatchBridge.registerDebugReceiver(this)
        com.eddie.evencompanion.service.AssistantDebugBridge.registerDebugReceiver(this)
        com.eddie.evencompanion.service.RegionSync.resumeAll(applicationContext)
        com.eddie.evencompanion.t3.T3NotifyService.registerDebugReceiver(this)
        com.eddie.evencompanion.t3.T3NotifyService.start(applicationContext)
        com.eddie.evencompanion.service.NavBridge.handleIntent(intent)
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        com.eddie.evencompanion.service.NavBridge.handleIntent(intent)
    }

    override fun onDestroy() {
        // Config changes recreate the activity and engine immediately — only a
        // real finish means the companion is actually gone.
        if (!isChangingConfigurations) {
            BleChannelHelper.engineStopped()
            BleManager.instance.releaseConnections()
            CompanionForegroundService.notifyEngineStopped(applicationContext)
        }
        BleManager.instance.deinit()
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        BleChannelHelper.initChannel(this, flutterEngine)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        val granted = grantResults.isNotEmpty() && grantResults.all { it == android.content.pm.PackageManager.PERMISSION_GRANTED }
        if (requestCode == BleMethodChannel.REQUEST_CODE_TELEPHONY) {
            BleChannelHelper.bleMC.onTelephonyPermissionResult(granted)
        }
        if (requestCode == BleMethodChannel.RECORD_AUDIO_REQUEST_CODE) {
            BleChannelHelper.bleMC.onRecordAudioPermissionResult(granted)
        }
    }

    /// Interface - EventChannel.StreamHandler
    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        Log.i(this::class.simpleName,"EventChannel.StreamHandler - OnListen: arguments = $arguments ,events = $events")
        BleChannelHelper.addEventSink(arguments as String?, events)
    }

    /// Interface - EventChannel.StreamHandler
    override fun onCancel(arguments: Any?) {
        Log.i(this::class.simpleName,"EventChannel.StreamHandler - OnCancel: arguments = $arguments")
        BleChannelHelper.removeEventSink(arguments as String?)
    }

}
