package com.ertelek.squeeze.platform

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.ForegroundInfo
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

internal object CloudWorkRuntime {
    const val name = "squeeze_cloud_compression"
    @Volatile var running = false
    @Volatile var channel: MethodChannel? = null
    @Volatile var status: Map<String, Any?> = emptyMap()

    fun wifiAvailable(context: Context): Boolean {
        val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val network = manager.activeNetwork ?: return false
        val caps = manager.getNetworkCapabilities(network) ?: return false
        return caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
    }

    // Called off the main thread.
    fun schedule(context: Context, allowMobileData: Boolean) {
        val request = OneTimeWorkRequestBuilder<CloudCompressionWork>()
            .setInputData(workDataOf("allowMobileData" to allowMobileData))
            .setConstraints(Constraints.Builder().setRequiredNetworkType(
                if (allowMobileData) NetworkType.CONNECTED else NetworkType.UNMETERED
            ).build())
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
            .build()
        WorkManager.getInstance(context)
            .enqueueUniqueWork(name, ExistingWorkPolicy.KEEP, request)
            .result.get(15, TimeUnit.SECONDS)
    }

    fun state(context: Context): Map<String, Any?> {
        val works = WorkManager.getInstance(context).getWorkInfosForUniqueWork(name)
            .get(15, TimeUnit.SECONDS)
        val active = running || works.any { !it.state.isFinished }
        return status + mapOf("active" to active, "running" to running)
    }

    // If Dart already owns the queue, signal it rather than cancelling
    // mid-checkpoint. Pending work has no Dart writer and can be cancelled.
    fun cancelPending(context: Context) {
        WorkManager.getInstance(context).cancelUniqueWork(name)
            .result.get(15, TimeUnit.SECONDS)
    }
}

class CloudCompressionWork(context: Context, parameters: WorkerParameters) :
    CoroutineWorker(context, parameters) {

    private val notificationId = 8241
    private val notificationChannel = "cloud_compression"

    private fun notification(title: String, text: String): Notification {
        val manager = applicationContext.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(
                notificationChannel, "Cloud compression", NotificationManager.IMPORTANCE_LOW
            ))
        }
        val builder = NotificationCompat.Builder(applicationContext, notificationChannel)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle(title)
            .setContentText(text)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
        val launch = applicationContext.packageManager
            .getLaunchIntentForPackage(applicationContext.packageName)
        if (launch != null) {
            builder.setContentIntent(PendingIntent.getActivity(applicationContext,
                8241, launch, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        }
        return builder.build()
    }

    private fun foregroundInfo(): ForegroundInfo {
        val notice = notification("Squeeze", "Getting your videos ready")
        if (Build.VERSION.SDK_INT >= 29) {
            var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            if (Build.VERSION.SDK_INT >= 35) {
                types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING
            }
            return ForegroundInfo(notificationId, notice, types)
        }
        return ForegroundInfo(notificationId, notice)
    }

    override suspend fun doWork(): Result {
        if (!inputData.getBoolean("allowMobileData", false) &&
            !CloudWorkRuntime.wifiAvailable(applicationContext)) {
            return Result.retry()
        }
        var engine: FlutterEngine? = null
        var channel: MethodChannel? = null
        var finished = false
        CloudWorkRuntime.running = true
        CloudWorkRuntime.status = mapOf("waitingReason" to "Getting ready")
        try {
            // WorkManager owns the foreground lifetime and restarts the work
            // when its network constraints become true again.
            setForeground(foregroundInfo())
            if (isStopped) return Result.retry()
            val completion = CompletableDeferred<Boolean>()
            withContext(Dispatchers.Main) {
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(applicationContext)
                loader.ensureInitializationComplete(applicationContext, null)
                val flutterEngine = FlutterEngine(applicationContext)
                engine = flutterEngine
                val workerChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
                    "er_squeeze/cloud_worker")
                channel = workerChannel
                CloudWorkRuntime.channel = workerChannel
                workerChannel.setMethodCallHandler { call, result ->
                    when (call.method) {
                        "report" -> {
                            val data = call.arguments as? Map<*, *>
                            CloudWorkRuntime.status = data?.entries
                                ?.filter { it.key is String }
                                ?.associate { it.key as String to it.value } ?: emptyMap()
                            result.success(null)
                        }
                        "notify" -> {
                            try {
                                val title = call.argument<String>("title") ?: "Squeeze"
                                val text = call.argument<String>("text") ?: ""
                                applicationContext.getSystemService(NotificationManager::class.java)
                                    .notify(notificationId, notification(title, text))
                            } catch (_: Exception) {}
                            result.success(null)
                        }
                        "complete" -> {
                            result.success(null)
                            completion.complete(call.arguments == true)
                        }
                        else -> result.notImplemented()
                    }
                }
                flutterEngine.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "startScheduledCloudCompression")
                )
            }
            val success = completion.await()
            finished = true
            return if (success) Result.success() else Result.retry()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return Result.retry()
        } finally {
            withContext(NonCancellable + Dispatchers.Main) {
                val workerChannel = channel
                if (!finished && workerChannel != null) {
                    // Ask Dart to close sockets and cancel FFmpeg before
                    // destroying the isolate. Never let a stopped worker keep
                    // writing the shared journal.
                    withTimeoutOrNull(8000L) {
                        suspendCancellableCoroutine<Unit> { continuation ->
                            workerChannel.invokeMethod("destroy", null, object : MethodChannel.Result {
                                override fun success(result: Any?) {
                                    if (continuation.isActive) continuation.resume(Unit)
                                }
                                override fun error(code: String, message: String?, details: Any?) {
                                    if (continuation.isActive) continuation.resume(Unit)
                                }
                                override fun notImplemented() {
                                    if (continuation.isActive) continuation.resume(Unit)
                                }
                            })
                        }
                    }
                }
                CloudWorkRuntime.channel = null
                workerChannel?.setMethodCallHandler(null)
                try {
                    engine?.destroy()
                } finally {
                    try {
                        val cm = applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                        cm.bindProcessToNetwork(null)
                    } catch (_: Exception) {}
                    CloudWorkRuntime.status = emptyMap()
                    CloudWorkRuntime.running = false
                }
            }
        }
    }
}
