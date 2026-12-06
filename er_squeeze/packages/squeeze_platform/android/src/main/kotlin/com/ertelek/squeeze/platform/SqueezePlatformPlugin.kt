package com.ertelek.squeeze.platform

import android.app.ActivityManager
import android.content.Context
import android.media.MediaScannerConnection
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.StatFs
import android.os.health.SystemHealthManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** Application-context channels usable by either Flutter engine. */
class SqueezePlatformPlugin : FlutterPlugin, ActivityAware {
    private var driveAuth: GoogleDriveAuthorization? = null
    private val channels = mutableListOf<MethodChannel>()
    private val main = Handler(Looper.getMainLooper())
    private var executor = Executors.newSingleThreadExecutor()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        if (executor.isShutdown) executor = Executors.newSingleThreadExecutor()
        val context = binding.applicationContext
        val messenger = binding.binaryMessenger
        driveAuth = GoogleDriveAuthorization(context, messenger)

        channels += MethodChannel(messenger, "er_squeeze/cloud_schedule").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "schedule", "state" -> {
                        val allowMobile = call.argument<Boolean>("allowMobileData") == true
                        executor.execute {
                            try {
                                val data = if (call.method == "schedule") {
                                    CloudWorkRuntime.schedule(context, allowMobile)
                                    null
                                } else CloudWorkRuntime.state(context)
                                main.post { result.success(data) }
                            } catch (_: Exception) {
                                main.post { result.error("schedule", "Cloud work unavailable", null) }
                            }
                        }
                    }
                    "stop" -> {
                        val channel = CloudWorkRuntime.channel
                        if (channel != null) {
                            channel.invokeMethod("pause", null)
                            result.success(null)
                        } else {
                            executor.execute {
                                try {
                                    CloudWorkRuntime.cancelPending(context)
                                    main.post { result.success(null) }
                                } catch (_: Exception) {
                                    main.post { result.error("schedule", "Could not stop cloud work", null) }
                                }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }

        channels += MethodChannel(messenger, "er_squeeze/cloud_network").apply {
            setMethodCallHandler { call, result ->
                val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                try {
                    when (call.method) {
                        "hasWifi", "bindWifi" -> {
                            val network = manager.activeNetwork
                            val caps = network?.let { manager.getNetworkCapabilities(it) }
                            val suitable = network != null && caps != null &&
                                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) &&
                                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                            // Retain a dead binding while waiting; new sockets must not
                            // silently fall back to mobile data.
                            result.success(suitable && (call.method == "hasWifi" ||
                                manager.bindProcessToNetwork(network)))
                        }
                        "releaseWifi" -> {
                            manager.bindProcessToNetwork(null)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) {
                    result.error("network", "Network unavailable", null)
                }
            }
        }

        channels += MethodChannel(messenger, "er_squeeze/device_resources").apply {
            setMethodCallHandler { call, result ->
                if (call.method != "sample") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                executor.execute {
                    try {
                        val data = sample(context)
                        main.post { result.success(data) }
                    } catch (e: Exception) {
                        main.post { result.error("ERR_RESOURCES", e.message, null) }
                    }
                }
            }
        }
        channels += MethodChannel(messenger, "er_squeeze/storage_space").apply {
            setMethodCallHandler { call, result ->
                if (call.method != "getFreeBytes") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    @Suppress("DEPRECATION")
                    val dir = Environment.getExternalStorageDirectory()
                    result.success(StatFs(dir.absolutePath).availableBytes)
                } catch (e: Exception) {
                    result.error("ERR_STORAGE", e.message, null)
                }
            }
        }
        channels += MethodChannel(messenger, "er_squeeze/media_scanner").apply {
            setMethodCallHandler { call, result ->
                if (call.method != "scanFile") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path")
                if (path.isNullOrBlank()) {
                    result.error("bad_args", "Missing path", null)
                } else {
                    try {
                        MediaScannerConnection.scanFile(context, arrayOf(path), null, null)
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("scan_failed", e.message, null)
                    }
                }
            }
        }
    }

    private fun sample(context: Context): Map<String, Any?> {
        val activity = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val memory = ActivityManager.MemoryInfo()
        activity.getMemoryInfo(memory)
        val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        val thermal = if (Build.VERSION.SDK_INT >= 29) power.currentThermalStatus else null
        val cpu = if (Build.VERSION.SDK_INT >= 36) {
            try {
                context.getSystemService(SystemHealthManager::class.java)
                    ?.getCpuHeadroom(null)
                    ?.takeIf { it.isFinite() && it >= 0f && it <= 100f }
                    ?.toDouble()
            } catch (_: Exception) {
                null
            }
        } else null
        return mapOf(
            "availableMemory" to memory.availMem,
            "memoryThreshold" to memory.threshold,
            "lowMemory" to memory.lowMemory,
            "thermalStatus" to thermal,
            "cpuHeadroom" to cpu,
            "availableStorage" to StatFs(context.filesDir.absolutePath).availableBytes
        )
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        driveAuth?.attach(binding)
    }

    override fun onDetachedFromActivityForConfigChanges() { driveAuth?.detach() }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        driveAuth?.attach(binding)
    }
    override fun onDetachedFromActivity() { driveAuth?.detach() }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        driveAuth?.close()
        driveAuth = null
        channels.forEach { it.setMethodCallHandler(null) }
        channels.clear()
        executor.shutdownNow()
    }
}
