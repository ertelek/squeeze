package com.ertelek.squeeze

import android.app.ActivityManager
import android.content.Context
import android.media.MediaScannerConnection
import android.os.PowerManager
import android.os.health.SystemHealthManager
import android.os.Build
import android.os.Environment
import android.os.StatFs
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private val CHANNEL_STORAGE_SPACE = "er_squeeze/storage_space"
    private val CHANNEL_MEDIA_SCANNER = "er_squeeze/media_scanner"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "er_squeeze/device_resources"
        ).setMethodCallHandler { call, result ->
            if (call.method != "sample") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            // CPU headroom can involve a synchronous system service call.
            Thread {
                try {
                    val activity = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
                    val memory = ActivityManager.MemoryInfo()
                    activity.getMemoryInfo(memory)
                    val power = getSystemService(Context.POWER_SERVICE) as PowerManager
                    val thermal = if (Build.VERSION.SDK_INT >= 29) power.currentThermalStatus else null
                    val cpu = if (Build.VERSION.SDK_INT >= 36) {
                        try {
                            getSystemService(SystemHealthManager::class.java)
                                ?.getCpuHeadroom(null)
                                ?.takeIf { it.isFinite() && it >= 0f && it <= 100f }
                                ?.toDouble()
                        } catch (_: Exception) {
                            null
                        }
                    } else null
                    val data = mapOf(
                        "availableMemory" to memory.availMem,
                        "memoryThreshold" to memory.threshold,
                        "lowMemory" to memory.lowMemory,
                        "thermalStatus" to thermal,
                        "cpuHeadroom" to cpu,
                        "availableStorage" to StatFs(filesDir.absolutePath).availableBytes
                    )
                    runOnUiThread { result.success(data) }
                } catch (e: Exception) {
                    runOnUiThread { result.error("ERR_RESOURCES", e.message, null) }
                }
            }.start()
        }

        // Existing: free storage bytes
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_STORAGE_SPACE)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getFreeBytes" -> {
                        try {
                            val freeBytes = getAvailableBytes()
                            result.success(freeBytes)
                        } catch (e: Exception) {
                            result.error("ERR_STORAGE", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        // NEW: media scanner (so Gallery indexes newly written files)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_MEDIA_SCANNER)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "scanFile" -> {
                        val path = call.argument<String>("path")
                        if (path.isNullOrBlank()) {
                            result.error("bad_args", "Missing 'path'", null)
                            return@setMethodCallHandler
                        }

                        try {
                            MediaScannerConnection.scanFile(
                                this,
                                arrayOf(path),
                                null
                            ) { _, _ ->
                                // Best-effort; no async result needed.
                            }
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("scan_failed", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * Returns available bytes on the primary external storage volume
     * (same physical storage where DCIM/Pictures live).
     */
    private fun getAvailableBytes(): Long {
        val storageDir = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            // On scoped storage devices, still points to the primary shared storage.
            Environment.getExternalStorageDirectory()
        } else {
            Environment.getExternalStorageDirectory()
        }

        val stat = StatFs(storageDir.absolutePath)
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.JELLY_BEAN_MR2) {
            stat.availableBytes
        } else {
            @Suppress("DEPRECATION")
            stat.availableBlocks.toLong() * stat.blockSize.toLong()
        }
    }
}
